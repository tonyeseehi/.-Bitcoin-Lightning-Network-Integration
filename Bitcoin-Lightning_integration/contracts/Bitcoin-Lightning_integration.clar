;; Bitcoin Lightning Network Integration Contract
;; This contract provides functionality for Lightning Network channel management
;; and payment processing on the Stacks blockchain

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_UNAUTHORIZED (err u100))
(define-constant ERR_INVALID_AMOUNT (err u101))
(define-constant ERR_CHANNEL_NOT_FOUND (err u102))
(define-constant ERR_INSUFFICIENT_BALANCE (err u103))
(define-constant ERR_CHANNEL_ALREADY_EXISTS (err u104))
(define-constant ERR_INVALID_CHANNEL_STATE (err u105))
(define-constant ERR_PAYMENT_FAILED (err u106))
(define-constant MIN_CHANNEL_AMOUNT u1000000) ;; 0.01 BTC in satoshis

;; Data Variables
(define-data-var total-channels uint u0)
(define-data-var total-volume uint u0)
(define-data-var contract-fee-rate uint u100) ;; 0.1% in basis points
(define-data-var current-timestamp uint u0) ;; Custom timestamp counter

;; Channel States
(define-constant CHANNEL_PENDING u0)
(define-constant CHANNEL_OPEN u1)
(define-constant CHANNEL_CLOSING u2)
(define-constant CHANNEL_CLOSED u3)

;; Data Maps
(define-map lightning-channels
  { channel-id: (buff 32) }
  {
    node-a: principal,
    node-b: principal,
    capacity: uint,
    balance-a: uint,
    balance-b: uint,
    state: uint,
    created-at: uint,
    last-update: uint,
    fee-rate: uint
  }
)

(define-map user-channels
  principal
  (list 50 (buff 32))
)

(define-map channel-payments
  { channel-id: (buff 32), payment-hash: (buff 32) }
  {
    amount: uint,
    sender: principal,
    receiver: principal,
    timestamp: uint,
    status: uint
  }
)

(define-map node-info
  principal
  {
    public-key: (buff 33),
    alias: (string-ascii 32),
    is-active: bool,
    total-capacity: uint,
    channel-count: uint
  }
)

;; Payment status constants
(define-constant PAYMENT_PENDING u0)
(define-constant PAYMENT_SUCCESS u1)
(define-constant PAYMENT_FAILED u2)

;; Public Functions

;; Register a Lightning Network node
(define-public (register-node (public-key (buff 33)) (alias (string-ascii 32)))
  (begin
    (asserts! (is-none (map-get? node-info tx-sender)) ERR_UNAUTHORIZED)
    (ok (map-set node-info tx-sender {
      public-key: public-key,
      alias: alias,
      is-active: true,
      total-capacity: u0,
      channel-count: u0
    }))
  )
)

;; Open a Lightning Network channel
(define-public (open-channel 
  (channel-id (buff 32))
  (counterparty principal)
  (capacity uint)
  (initial-balance uint))
  (let (
    (sender-info (unwrap! (map-get? node-info tx-sender) ERR_UNAUTHORIZED))
    (counterparty-info (unwrap! (map-get? node-info counterparty) ERR_UNAUTHORIZED))
    (timestamp (get-current-timestamp))
  )
    (asserts! (>= capacity MIN_CHANNEL_AMOUNT) ERR_INVALID_AMOUNT)
    (asserts! (<= initial-balance capacity) ERR_INVALID_AMOUNT)
    (asserts! (is-none (map-get? lightning-channels {channel-id: channel-id})) ERR_CHANNEL_ALREADY_EXISTS)
    
    ;; Create the channel
    (map-set lightning-channels {channel-id: channel-id} {
      node-a: tx-sender,
      node-b: counterparty,
      capacity: capacity,
      balance-a: initial-balance,
      balance-b: (- capacity initial-balance),
      state: CHANNEL_PENDING,
      created-at: timestamp,
      last-update: timestamp,
      fee-rate: u1000 ;; Default 1% fee rate
    })
    
    ;; Update user channels list
    (try! (add-channel-to-user tx-sender channel-id))
    (try! (add-channel-to-user counterparty channel-id))
    
    ;; Update statistics
    (var-set total-channels (+ (var-get total-channels) u1))
    
    ;; Update node info
    (try! (update-node-stats tx-sender capacity))
    (try! (update-node-stats counterparty u0))
    
    (ok channel-id)
  )
)

;; Confirm channel opening (called by counterparty)
(define-public (confirm-channel (channel-id (buff 32)))
  (let (
    (channel (unwrap! (map-get? lightning-channels {channel-id: channel-id}) ERR_CHANNEL_NOT_FOUND))
  )
    (asserts! (is-eq (get node-b channel) tx-sender) ERR_UNAUTHORIZED)
    (asserts! (is-eq (get state channel) CHANNEL_PENDING) ERR_INVALID_CHANNEL_STATE)
    
    (ok (map-set lightning-channels {channel-id: channel-id}
      (merge channel { state: CHANNEL_OPEN, last-update: (get-current-timestamp) })
    ))
  )
)

;; Make a Lightning Network payment
(define-public (make-payment 
  (channel-id (buff 32))
  (payment-hash (buff 32))
  (amount uint)
  (receiver principal))
  (let (
    (channel (unwrap! (map-get? lightning-channels {channel-id: channel-id}) ERR_CHANNEL_NOT_FOUND))
    (sender-balance (if (is-eq tx-sender (get node-a channel))
                      (get balance-a channel)
                      (get balance-b channel)))
    (fee-amount (/ (* amount (get fee-rate channel)) u100000))
    (total-amount (+ amount fee-amount))
    (timestamp (get-current-timestamp))
  )
    (asserts! (is-eq (get state channel) CHANNEL_OPEN) ERR_INVALID_CHANNEL_STATE)
    (asserts! (>= sender-balance total-amount) ERR_INSUFFICIENT_BALANCE)
    (asserts! (or (is-eq tx-sender (get node-a channel))
                  (is-eq tx-sender (get node-b channel))) ERR_UNAUTHORIZED)
    
    ;; Update channel balances
    (let (
      (new-channel (if (is-eq tx-sender (get node-a channel))
        (merge channel {
          balance-a: (- (get balance-a channel) total-amount),
          balance-b: (+ (get balance-b channel) amount),
          last-update: timestamp
        })
        (merge channel {
          balance-a: (+ (get balance-a channel) amount),
          balance-b: (- (get balance-b channel) total-amount),
          last-update: timestamp
        })
      ))
    )
      ;; Update channel state
      (map-set lightning-channels {channel-id: channel-id} new-channel)
      
      ;; Record payment
      (map-set channel-payments 
        {channel-id: channel-id, payment-hash: payment-hash}
        {
          amount: amount,
          sender: tx-sender,
          receiver: receiver,
          timestamp: timestamp,
          status: PAYMENT_SUCCESS
        }
      )
      
      ;; Update total volume
      (var-set total-volume (+ (var-get total-volume) amount))
      
      (ok payment-hash)
    )
  )
)

;; Close a Lightning Network channel
(define-public (close-channel (channel-id (buff 32)))
  (let (
    (channel (unwrap! (map-get? lightning-channels {channel-id: channel-id}) ERR_CHANNEL_NOT_FOUND))
  )
    (asserts! (or (is-eq tx-sender (get node-a channel))
                  (is-eq tx-sender (get node-b channel))) ERR_UNAUTHORIZED)
    (asserts! (is-eq (get state channel) CHANNEL_OPEN) ERR_INVALID_CHANNEL_STATE)
    
    (ok (map-set lightning-channels {channel-id: channel-id}
      (merge channel { 
        state: CHANNEL_CLOSING, 
        last-update: (get-current-timestamp)
      })
    ))
  )
)

;; Finalize channel closure (after dispute period)
(define-public (finalize-closure (channel-id (buff 32)))
  (let (
    (channel (unwrap! (map-get? lightning-channels {channel-id: channel-id}) ERR_CHANNEL_NOT_FOUND))
  )
    (asserts! (or (is-eq tx-sender (get node-a channel))
                  (is-eq tx-sender (get node-b channel))) ERR_UNAUTHORIZED)
    (asserts! (is-eq (get state channel) CHANNEL_CLOSING) ERR_INVALID_CHANNEL_STATE)
    (asserts! (>= (get-current-timestamp) (+ (get last-update channel) u144)) ERR_INVALID_CHANNEL_STATE) ;; ~24 hour dispute period
    
    ;; Update node statistics
    (try! (update-node-stats (get node-a channel) (- u0 (get capacity channel))))
    (try! (update-node-stats (get node-b channel) u0))
    
    (ok (map-set lightning-channels {channel-id: channel-id}
      (merge channel { state: CHANNEL_CLOSED })
    ))
  )
)

;; Update contract fee rate (admin only)
(define-public (update-fee-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_UNAUTHORIZED)
    (asserts! (<= new-rate u10000) ERR_INVALID_AMOUNT) ;; Max 10%
    (ok (var-set contract-fee-rate new-rate))
  )
)

;; Private Functions

;; Get current timestamp (increments on each call)
(define-private (get-current-timestamp)
  (let (
    (current (var-get current-timestamp))
    (new-timestamp (+ current u1))
  )
    (var-set current-timestamp new-timestamp)
    new-timestamp
  )
)

;; Add channel to user's channel list
(define-private (add-channel-to-user (user principal) (channel-id (buff 32)))
  (let (
    (current-channels (default-to (list) (map-get? user-channels user)))
    (new-channels (unwrap! (as-max-len? (append current-channels channel-id) u50) ERR_INVALID_AMOUNT))
  )
    (map-set user-channels user new-channels)
    (ok true)
  )
)

;; Update node statistics
(define-private (update-node-stats (node principal) (capacity-change uint))
  (let (
    (node-data (unwrap! (map-get? node-info node) ERR_UNAUTHORIZED))
    (new-capacity (if (> capacity-change u0)
                    (+ (get total-capacity node-data) capacity-change)
                    (- (get total-capacity node-data) capacity-change)))
    (new-count (if (> capacity-change u0)
                 (+ (get channel-count node-data) u1)
                 (- (get channel-count node-data) u1)))
  )
    (map-set node-info node 
      (merge node-data {
        total-capacity: new-capacity,
        channel-count: new-count
      }))
    (ok true)
  )
)

;; Read-only Functions

;; Get channel information
(define-read-only (get-channel (channel-id (buff 32)))
  (map-get? lightning-channels {channel-id: channel-id})
)

;; Get user's channels
(define-read-only (get-user-channels (user principal))
  (default-to (list) (map-get? user-channels user))
)

;; Get node information
(define-read-only (get-node-info (node principal))
  (map-get? node-info node)
)

;; Get payment information
(define-read-only (get-payment (channel-id (buff 32)) (payment-hash (buff 32)))
  (map-get? channel-payments {channel-id: channel-id, payment-hash: payment-hash})
)

;; Get contract statistics
(define-read-only (get-stats)
  {
    total-channels: (var-get total-channels),
    total-volume: (var-get total-volume),
    fee-rate: (var-get contract-fee-rate)
  }
)

;; Check if channel is operational
(define-read-only (is-channel-operational (channel-id (buff 32)))
  (match (map-get? lightning-channels {channel-id: channel-id})
    channel (is-eq (get state channel) CHANNEL_OPEN)
    false
  )
)

;; Get channel balance for a specific node
(define-read-only (get-node-balance (channel-id (buff 32)) (node principal))
  (match (map-get? lightning-channels {channel-id: channel-id})
    channel (if (is-eq node (get node-a channel))
              (some (get balance-a channel))
              (if (is-eq node (get node-b channel))
                (some (get balance-b channel))
                none))
    none
  )
)