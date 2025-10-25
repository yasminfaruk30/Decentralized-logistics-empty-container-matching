;; Container Repositioning Optimizer
;; Tracks empty container locations, matches supply with demand, coordinates pickup and delivery, and settles movement costs

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-invalid-status (err u103))
(define-constant err-unauthorized (err u104))
(define-constant err-insufficient-funds (err u105))
(define-constant err-invalid-match (err u106))
(define-constant err-expired (err u107))
(define-constant err-invalid-price (err u108))

;; Container status codes
(define-constant status-available u1)
(define-constant status-matched u2)
(define-constant status-in-transit u3)
(define-constant status-delivered u4)
(define-constant status-cancelled u5)

;; Data Variables
(define-data-var container-id-nonce uint u0)
(define-data-var match-id-nonce uint u0)
(define-data-var total-containers-tracked uint u0)
(define-data-var total-matches-completed uint u0)
(define-data-var platform-fee-percentage uint u200) ;; 2% in basis points

;; Data Maps

;; Container registry - tracks empty containers
(define-map containers
  { container-id: uint }
  {
    owner: principal,
    container-number: (string-ascii 20),
    container-type: (string-ascii 10),
    current-location: (string-ascii 50),
    status: uint,
    repositioning-price: uint,
    created-at: uint,
    last-updated: uint
  }
)

;; Demand registry - tracks container demand
(define-map demand-requests
  { demand-id: uint }
  {
    requester: principal,
    required-location: (string-ascii 50),
    container-type: (string-ascii 10),
    max-price: uint,
    quantity: uint,
    status: uint,
    created-at: uint,
    expires-at: uint
  }
)

;; Match registry - tracks matched containers
(define-map matches
  { match-id: uint }
  {
    container-id: uint,
    demand-id: uint,
    supplier: principal,
    requester: principal,
    pickup-location: (string-ascii 50),
    delivery-location: (string-ascii 50),
    agreed-price: uint,
    status: uint,
    matched-at: uint,
    delivered-at: uint,
    escrow-amount: uint
  }
)

;; Escrow - holds funds until delivery confirmation
(define-map escrow-balances
  { match-id: uint }
  { amount: uint, deposited: bool }
)

;; User statistics
(define-map user-stats
  { user: principal }
  {
    containers-supplied: uint,
    containers-requested: uint,
    successful-matches: uint,
    total-earned: uint,
    total-spent: uint,
    reputation-score: uint
  }
)

;; Container owner tracking
(define-map container-ownership
  { owner: principal, index: uint }
  { container-id: uint }
)

(define-map owner-container-count
  { owner: principal }
  { count: uint }
)

;; Private Functions

(define-private (get-next-container-id)
  (let ((current-id (var-get container-id-nonce)))
    (var-set container-id-nonce (+ current-id u1))
    current-id
  )
)

(define-private (get-next-match-id)
  (let ((current-id (var-get match-id-nonce)))
    (var-set match-id-nonce (+ current-id u1))
    current-id
  )
)

(define-private (calculate-platform-fee (amount uint))
  (/ (* amount (var-get platform-fee-percentage)) u10000)
)

(define-private (update-user-stats-supply (user principal))
  (let (
    (stats (default-to 
      { containers-supplied: u0, containers-requested: u0, successful-matches: u0, 
        total-earned: u0, total-spent: u0, reputation-score: u100 }
      (map-get? user-stats { user: user })
    ))
  )
    (map-set user-stats
      { user: user }
      (merge stats { containers-supplied: (+ (get containers-supplied stats) u1) })
    )
  )
)

(define-private (update-user-stats-demand (user principal))
  (let (
    (stats (default-to 
      { containers-supplied: u0, containers-requested: u0, successful-matches: u0, 
        total-earned: u0, total-spent: u0, reputation-score: u100 }
      (map-get? user-stats { user: user })
    ))
  )
    (map-set user-stats
      { user: user }
      (merge stats { containers-requested: (+ (get containers-requested stats) u1) })
    )
  )
)

;; Public Functions

;; Register an empty container for repositioning
(define-public (register-container 
  (container-number (string-ascii 20))
  (container-type (string-ascii 10))
  (current-location (string-ascii 50))
  (repositioning-price uint)
)
  (let (
    (container-id (get-next-container-id))
    (owner-count (default-to { count: u0 } (map-get? owner-container-count { owner: tx-sender })))
  )
    (asserts! (> repositioning-price u0) err-invalid-price)
    (map-set containers
      { container-id: container-id }
      {
        owner: tx-sender,
        container-number: container-number,
        container-type: container-type,
        current-location: current-location,
        status: status-available,
        repositioning-price: repositioning-price,
        created-at: stacks-block-height,
        last-updated: stacks-block-height
      }
    )
    (map-set container-ownership
      { owner: tx-sender, index: (get count owner-count) }
      { container-id: container-id }
    )
    (map-set owner-container-count
      { owner: tx-sender }
      { count: (+ (get count owner-count) u1) }
    )
    (update-user-stats-supply tx-sender)
    (var-set total-containers-tracked (+ (var-get total-containers-tracked) u1))
    (ok container-id)
  )
)

;; Create a demand request for containers
(define-public (create-demand-request
  (required-location (string-ascii 50))
  (container-type (string-ascii 10))
  (max-price uint)
  (quantity uint)
  (duration-blocks uint)
)
  (let (
    (demand-id (var-get container-id-nonce))
  )
    (asserts! (> max-price u0) err-invalid-price)
    (asserts! (> quantity u0) err-invalid-price)
    (var-set container-id-nonce (+ demand-id u1))
    (map-set demand-requests
      { demand-id: demand-id }
      {
        requester: tx-sender,
        required-location: required-location,
        container-type: container-type,
        max-price: max-price,
        quantity: quantity,
        status: status-available,
        created-at: stacks-block-height,
        expires-at: (+ stacks-block-height duration-blocks)
      }
    )
    (update-user-stats-demand tx-sender)
    (ok demand-id)
  )
)

;; Match a container with a demand request
(define-public (create-match
  (container-id uint)
  (demand-id uint)
)
  (let (
    (container (unwrap! (map-get? containers { container-id: container-id }) err-not-found))
    (demand (unwrap! (map-get? demand-requests { demand-id: demand-id }) err-not-found))
    (match-id (get-next-match-id))
    (agreed-price (get repositioning-price container))
  )
    ;; Validations
    (asserts! (is-eq (get status container) status-available) err-invalid-status)
    (asserts! (is-eq (get status demand) status-available) err-invalid-status)
    (asserts! (<= agreed-price (get max-price demand)) err-invalid-match)
    (asserts! (< stacks-block-height (get expires-at demand)) err-expired)
    (asserts! (is-eq tx-sender (get requester demand)) err-unauthorized)
    
    ;; Create match
    (map-set matches
      { match-id: match-id }
      {
        container-id: container-id,
        demand-id: demand-id,
        supplier: (get owner container),
        requester: (get requester demand),
        pickup-location: (get current-location container),
        delivery-location: (get required-location demand),
        agreed-price: agreed-price,
        status: status-matched,
        matched-at: stacks-block-height,
        delivered-at: u0,
        escrow-amount: agreed-price
      }
    )
    
    ;; Update container status
    (map-set containers
      { container-id: container-id }
      (merge container { status: status-matched, last-updated: stacks-block-height })
    )
    
    ;; Update demand status
    (map-set demand-requests
      { demand-id: demand-id }
      (merge demand { status: status-matched, quantity: (- (get quantity demand) u1) })
    )
    
    (ok match-id)
  )
)

;; Deposit funds into escrow for a match
(define-public (deposit-escrow (match-id uint))
  (let (
    (match-data (unwrap! (map-get? matches { match-id: match-id }) err-not-found))
    (escrow-amount (get escrow-amount match-data))
  )
    (asserts! (is-eq tx-sender (get requester match-data)) err-unauthorized)
    (asserts! (is-eq (get status match-data) status-matched) err-invalid-status)
    
    ;; Transfer funds to contract
    (try! (stx-transfer? escrow-amount tx-sender (as-contract tx-sender)))
    
    ;; Record escrow deposit
    (map-set escrow-balances
      { match-id: match-id }
      { amount: escrow-amount, deposited: true }
    )
    
    ;; Update match status to in-transit
    (map-set matches
      { match-id: match-id }
      (merge match-data { status: status-in-transit })
    )
    
    (ok true)
  )
)

;; Confirm delivery and release escrow
(define-public (confirm-delivery (match-id uint))
  (let (
    (match-data (unwrap! (map-get? matches { match-id: match-id }) err-not-found))
    (escrow (unwrap! (map-get? escrow-balances { match-id: match-id }) err-not-found))
    (escrow-amount (get amount escrow))
    (platform-fee (calculate-platform-fee escrow-amount))
    (supplier-payment (- escrow-amount platform-fee))
  )
    (asserts! (is-eq tx-sender (get requester match-data)) err-unauthorized)
    (asserts! (is-eq (get status match-data) status-in-transit) err-invalid-status)
    (asserts! (get deposited escrow) err-insufficient-funds)
    
    ;; Release payment to supplier
    (try! (as-contract (stx-transfer? supplier-payment tx-sender (get supplier match-data))))
    
    ;; Platform fee stays in contract
    
    ;; Update match status
    (map-set matches
      { match-id: match-id }
      (merge match-data { 
        status: status-delivered, 
        delivered-at: stacks-block-height 
      })
    )
    
    ;; Update escrow
    (map-set escrow-balances
      { match-id: match-id }
      { amount: u0, deposited: false }
    )
    
    ;; Update statistics
    (var-set total-matches-completed (+ (var-get total-matches-completed) u1))
    
    (ok true)
  )
)

;; Cancel a container listing
(define-public (cancel-container (container-id uint))
  (let (
    (container (unwrap! (map-get? containers { container-id: container-id }) err-not-found))
  )
    (asserts! (is-eq tx-sender (get owner container)) err-unauthorized)
    (asserts! (is-eq (get status container) status-available) err-invalid-status)
    
    (map-set containers
      { container-id: container-id }
      (merge container { status: status-cancelled, last-updated: stacks-block-height })
    )
    (ok true)
  )
)

;; Update container location
(define-public (update-container-location 
  (container-id uint)
  (new-location (string-ascii 50))
)
  (let (
    (container (unwrap! (map-get? containers { container-id: container-id }) err-not-found))
  )
    (asserts! (is-eq tx-sender (get owner container)) err-unauthorized)
    
    (map-set containers
      { container-id: container-id }
      (merge container { 
        current-location: new-location,
        last-updated: stacks-block-height 
      })
    )
    (ok true)
  )
)

;; Admin function to update platform fee
(define-public (set-platform-fee (new-fee-percentage uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-fee-percentage u1000) err-invalid-price) ;; Max 10%
    (var-set platform-fee-percentage new-fee-percentage)
    (ok true)
  )
)

;; Read-only functions

(define-read-only (get-container (container-id uint))
  (map-get? containers { container-id: container-id })
)

(define-read-only (get-demand (demand-id uint))
  (map-get? demand-requests { demand-id: demand-id })
)

(define-read-only (get-match (match-id uint))
  (map-get? matches { match-id: match-id })
)

(define-read-only (get-user-stats (user principal))
  (map-get? user-stats { user: user })
)

(define-read-only (get-escrow-balance (match-id uint))
  (map-get? escrow-balances { match-id: match-id })
)

(define-read-only (get-platform-stats)
  {
    total-containers: (var-get total-containers-tracked),
    total-matches: (var-get total-matches-completed),
    platform-fee: (var-get platform-fee-percentage)
  }
)

(define-read-only (get-container-by-owner (owner principal) (index uint))
  (map-get? container-ownership { owner: owner, index: index })
)

(define-read-only (get-owner-container-count (owner principal))
  (default-to { count: u0 } (map-get? owner-container-count { owner: owner }))
)

;; title: container-repositioning-optimizer
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

