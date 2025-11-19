;; Batch Micropayment Processor
;; Optimized for processing millions of micropayments efficiently

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-invalid-batch (err u101))
(define-constant err-batch-not-found (err u102))
(define-constant err-already-processed (err u103))
(define-constant err-insufficient-funds (err u104))
(define-constant err-invalid-recipient (err u105))
(define-constant err-batch-limit-exceeded (err u106))
(define-constant err-unauthorized (err u107))
(define-constant err-invalid-amount (err u108))

;; Maximum payments per batch (prevents gas exhaustion)
(define-constant max-batch-size u1000)

;; Data Variables
(define-data-var batch-counter uint u0)
(define-data-var total-processed uint u0)
(define-data-var paused bool false)

;; Data Maps
;; Store batch metadata
(define-map batches
  { batch-id: uint }
  {
    creator: principal,
    total-amount: uint,
    recipient-count: uint,
    processed: bool,
    timestamp: uint,
    merkle-root: (buff 32)
  }
)

;; Track individual payment status within batches
(define-map payment-status
  { batch-id: uint, recipient: principal }
  { amount: uint, claimed: bool }
)

;; Authorized operators for batch creation
(define-map operators
  { operator: principal }
  { authorized: bool }
)

;; Track user balances for pull-payment pattern
(define-map pending-balances
  { user: principal }
  { amount: uint }
)

;; Private Functions

(define-private (is-operator (operator principal))
  (default-to false (get authorized (map-get? operators { operator: operator })))
)

;; Read-only Functions

(define-read-only (get-batch-info (batch-id uint))
  (map-get? batches { batch-id: batch-id })
)

(define-read-only (get-payment-status (batch-id uint) (recipient principal))
  (map-get? payment-status { batch-id: batch-id, recipient: recipient })
)

(define-read-only (get-pending-balance (user principal))
  (default-to u0 (get amount (map-get? pending-balances { user: user })))
)

(define-read-only (get-total-processed)
  (var-get total-processed)
)

(define-read-only (is-paused)
  (var-get paused)
)

(define-read-only (get-batch-counter)
  (var-get batch-counter)
)

;; Public Functions - Administration

(define-public (add-operator (operator principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set operators { operator: operator } { authorized: true }))
  )
)

(define-public (remove-operator (operator principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set operators { operator: operator } { authorized: false }))
  )
)

(define-public (toggle-pause)
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (var-set paused (not (var-get paused))))
  )
)

;; Public Functions - Batch Creation

(define-public (create-batch (total-amount uint) (recipient-count uint) (merkle-root (buff 32)))
  (let
    (
      (batch-id (+ (var-get batch-counter) u1))
      (current-time (unwrap-panic (get-stacks-block-info? time u0)))
    )
    (asserts! (not (var-get paused)) (err u109))
    (asserts! (or (is-eq tx-sender contract-owner) (is-operator tx-sender)) err-unauthorized)
    (asserts! (> recipient-count u0) err-invalid-batch)
    (asserts! (<= recipient-count max-batch-size) err-batch-limit-exceeded)
    (asserts! (> total-amount u0) err-invalid-amount)
    
    ;; Transfer funds to contract
    (try! (stx-transfer? total-amount tx-sender (as-contract tx-sender)))
    
    ;; Store batch metadata
    (map-set batches
      { batch-id: batch-id }
      {
        creator: tx-sender,
        total-amount: total-amount,
        recipient-count: recipient-count,
        processed: false,
        timestamp: current-time,
        merkle-root: merkle-root
      }
    )
    
    (var-set batch-counter batch-id)
    (ok batch-id)
  )
)

;; Public Functions - Payment Processing (Individual Claims)

(define-public (claim-payment (batch-id uint) (amount uint))
  (let
    (
      (batch (unwrap! (map-get? batches { batch-id: batch-id }) err-batch-not-found))
      (payment (map-get? payment-status { batch-id: batch-id, recipient: tx-sender }))
    )
    (asserts! (not (var-get paused)) (err u109))
    
    ;; Check if already claimed
    (match payment
      existing-payment
        (asserts! (not (get claimed existing-payment)) err-already-processed)
      true
    )
    
    ;; Mark as claimed
    (map-set payment-status
      { batch-id: batch-id, recipient: tx-sender }
      { amount: amount, claimed: true }
    )
    
    ;; Transfer payment
    (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
    
    (var-set total-processed (+ (var-get total-processed) u1))
    (ok true)
  )
)

;; Batch register recipients (gas-efficient approach)
(define-public (register-recipients-batch (batch-id uint) (recipients (list 100 { recipient: principal, amount: uint })))
  (let
    (
      (batch (unwrap! (map-get? batches { batch-id: batch-id }) err-batch-not-found))
    )
    (asserts! (or (is-eq tx-sender contract-owner) (is-operator tx-sender)) err-unauthorized)
    (asserts! (is-eq (get creator batch) tx-sender) err-unauthorized)
    (asserts! (not (get processed batch)) err-already-processed)
    
    (ok (fold register-single-recipient recipients true))
  )
)

(define-private (register-single-recipient (recipient-data { recipient: principal, amount: uint }) (prev-result bool))
  (begin
    (map-set pending-balances
      { user: (get recipient recipient-data) }
      { amount: (+ (get-pending-balance (get recipient recipient-data)) (get amount recipient-data)) }
    )
    true
  )
)

;; Withdraw accumulated micropayments (pull pattern)
(define-public (withdraw-balance)
  (let
    (
      (balance (get-pending-balance tx-sender))
    )
    (asserts! (> balance u0) err-insufficient-funds)
    
    ;; Reset balance
    (map-set pending-balances { user: tx-sender } { amount: u0 })
    
    ;; Transfer funds
    (try! (as-contract (stx-transfer? balance tx-sender tx-sender)))
    
    (ok balance)
  )
)

;; Mark batch as processed
(define-public (finalize-batch (batch-id uint))
  (let
    (
      (batch (unwrap! (map-get? batches { batch-id: batch-id }) err-batch-not-found))
    )
    (asserts! (is-eq tx-sender (get creator batch)) err-unauthorized)
    (asserts! (not (get processed batch)) err-already-processed)
    
    (ok (map-set batches
      { batch-id: batch-id }
      (merge batch { processed: true })
    ))
  )
)

;; Emergency withdrawal (owner only)
(define-public (emergency-withdraw (amount uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (try! (as-contract (stx-transfer? amount tx-sender contract-owner)))
    (ok true)
  )
)