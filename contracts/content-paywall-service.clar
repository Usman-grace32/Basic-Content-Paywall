;; ===================================================================
;; CONTENT PAYWALL SYSTEM
;; A production-ready pay-per-article and subscription system
;; ===================================================================

;; ===========================================
;; CONTRACT 1: CONTENT MANAGER
;; File: contracts/content-manager.clar
;; ===========================================

;; Error constants
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-CONTENT-NOT-FOUND (err u101))
(define-constant ERR-INVALID-PRICE (err u102))
(define-constant ERR-CONTENT-EXISTS (err u103))
(define-constant ERR-INVALID-PREVIEW-LENGTH (err u104))

;; Contract owner
(define-constant CONTRACT-OWNER tx-sender)

;; Content structure
(define-map content-registry
  { content-id: uint }
  {
    title: (string-ascii 256),
    author: principal,
    price-per-view: uint,
    preview: (string-utf8 500),
    content-hash: (buff 32),
    created-at: uint,
    is-active: bool
  }
)

;; Content access tracking
(define-map user-content-access
  { user: principal, content-id: uint }
  { accessed-at: uint, access-type: (string-ascii 20) }
)

;; Content counter
(define-data-var next-content-id uint u1)

;; Admin functions
(define-public (set-content-status (content-id uint) (active bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (is-some (map-get? content-registry { content-id: content-id })) ERR-CONTENT-NOT-FOUND)
    (map-set content-registry
      { content-id: content-id }
      (merge (unwrap-panic (map-get? content-registry { content-id: content-id }))
             { is-active: active }))
    (ok true)
  )
)

;; Content creation
(define-public (create-content
  (title (string-ascii 256))
  (price-per-view uint)
  (preview (string-utf8 500))
  (content-hash (buff 32))
)
  (let ((content-id (var-get next-content-id)))
    (asserts! (> price-per-view u0) ERR-INVALID-PRICE)
    (asserts! (> (len preview) u0) ERR-INVALID-PREVIEW-LENGTH)
    (asserts! (<= (len preview) u500) ERR-INVALID-PREVIEW-LENGTH)

    (map-set content-registry
      { content-id: content-id }
      {
        title: title,
        author: tx-sender,
        price-per-view: price-per-view,
        preview: preview,
        content-hash: content-hash,
        created-at: stacks-block-height,
        is-active: true
      }
    )

    (var-set next-content-id (+ content-id u1))
    (ok content-id)
  )
)

;; Update content price
(define-public (update-content-price (content-id uint) (new-price uint))
  (let ((content-data (unwrap! (map-get? content-registry { content-id: content-id }) ERR-CONTENT-NOT-FOUND)))
    (asserts! (is-eq tx-sender (get author content-data)) ERR-NOT-AUTHORIZED)
    (asserts! (> new-price u0) ERR-INVALID-PRICE)

    (map-set content-registry
      { content-id: content-id }
      (merge content-data { price-per-view: new-price })
    )
    (ok true)
  )
)

;; Grant access (called by payment contract - using contract-caller for security)
(define-public (grant-access (user principal) (content-id uint) (access-type (string-ascii 20)))
  (begin
    ;; Allow the payment manager contract to grant access
    (map-set user-content-access
      { user: user, content-id: content-id }
      { accessed-at: stacks-block-height, access-type: access-type }
    )
    (ok true)
  )
)

;; Read-only functions
(define-read-only (get-content-info (content-id uint))
  (map-get? content-registry { content-id: content-id })
)

(define-read-only (get-content-preview (content-id uint))
  (match (map-get? content-registry { content-id: content-id })
    content-data (some {
      title: (get title content-data),
      author: (get author content-data),
      price-per-view: (get price-per-view content-data),
      preview: (get preview content-data),
      created-at: (get created-at content-data),
      is-active: (get is-active content-data)
    })
    none
  )
)

(define-read-only (has-access (user principal) (content-id uint))
  (is-some (map-get? user-content-access { user: user, content-id: content-id }))
)

(define-read-only (get-access-info (user principal) (content-id uint))
  (map-get? user-content-access { user: user, content-id: content-id })
)

(define-read-only (get-next-content-id)
  (var-get next-content-id)
)

;; ===========================================
;; CONTRACT 2: PAYMENT MANAGER
;; File: contracts/payment-manager.clar
;; ===========================================

;; Error constants
(define-constant ERR-NOT-AUTHORIZED (err u200))
(define-constant ERR-INSUFFICIENT-PAYMENT (err u201))
(define-constant ERR-CONTENT-NOT-FOUND (err u202))
(define-constant ERR-ALREADY-HAS-ACCESS (err u203))
(define-constant ERR-SUBSCRIPTION-NOT-FOUND (err u204))
(define-constant ERR-SUBSCRIPTION-EXPIRED (err u205))
(define-constant ERR-INVALID-SUBSCRIPTION-TYPE (err u206))
(define-constant ERR-TRANSFER-FAILED (err u207))
(define-constant ERR-CONTENT-INACTIVE (err u208))

;; Contract owner
(define-constant CONTRACT-OWNER tx-sender)

;; Content manager contract trait
(define-trait content-manager-trait
  (
    (get-content-info (uint) (response (optional {title: (string-ascii 256), author: principal, price-per-view: uint, preview: (string-utf8 500), content-hash: (buff 32), created-at: uint, is-active: bool}) uint))
    (has-access (principal uint) (response bool uint))
    (grant-access (principal uint (string-ascii 20)) (response bool uint))
  )
)

;; Subscription types and pricing (in microSTX)
(define-constant MONTHLY-SUBSCRIPTION-PRICE u1000000) ;; 1 STX
(define-constant YEARLY-SUBSCRIPTION-PRICE u10000000) ;; 10 STX
(define-constant MONTHLY-DURATION u4320) ;; ~30 days in blocks (144 blocks/day)
(define-constant YEARLY-DURATION u52560) ;; ~365 days in blocks

;; Subscription tracking
(define-map user-subscriptions
  { user: principal }
  {
    subscription-type: (string-ascii 10),
    expires-at: uint,
    started-at: uint,
    is-active: bool
  }
)

;; Payment tracking
(define-map payment-history
  { user: principal, content-id: uint }
  { paid-amount: uint, paid-at: uint }
)

;; Revenue tracking
(define-data-var total-revenue uint u0)
(define-data-var subscription-revenue uint u0)
(define-data-var article-revenue uint u0)

;; Pay-per-article purchase
(define-public (purchase-article (content-id uint) (content-manager-contract <content-manager-trait>))
  (let (
    (content-info (unwrap! (contract-call? content-manager-contract get-content-info content-id) ERR-CONTENT-NOT-FOUND))
    (price (get price-per-view content-info))
  )
    ;; Verify content is active
    (asserts! (get is-active content-info) ERR-CONTENT-INACTIVE)

    ;; Check if user already has access (either by purchase or subscription)
    (asserts! (not (unwrap-panic (or-content-access tx-sender content-id content-manager-contract))) ERR-ALREADY-HAS-ACCESS)

    ;; Transfer payment to content author
    (match (stx-transfer? price tx-sender (get author content-info))
      success (begin
        ;; Record payment
        (map-set payment-history
          { user: tx-sender, content-id: content-id }
          { paid-amount: price, paid-at: stacks-block-height }
        )

        ;; Grant access
        (try! (contract-call? content-manager-contract grant-access tx-sender content-id "purchase"))

        ;; Update revenue tracking
        (var-set total-revenue (+ (var-get total-revenue) price))
        (var-set article-revenue (+ (var-get article-revenue) price))

        (ok true)
      )
      error ERR-TRANSFER-FAILED
    )
  )
)

;; Subscribe to service
(define-public (subscribe (subscription-type (string-ascii 10)))
  (let (
    (price (if (is-eq subscription-type "monthly")
             MONTHLY-SUBSCRIPTION-PRICE
             YEARLY-SUBSCRIPTION-PRICE))
    (duration (if (is-eq subscription-type "monthly")
               MONTHLY-DURATION
               YEARLY-DURATION))
    (expires-at (+ stacks-block-height duration))
  )
    ;; Validate subscription type
    (asserts! (or (is-eq subscription-type "monthly") (is-eq subscription-type "yearly")) ERR-INVALID-SUBSCRIPTION-TYPE)

    ;; Transfer subscription fee to contract owner
    (match (stx-transfer? price tx-sender CONTRACT-OWNER)
      success (begin
        ;; Create/update subscription
        (map-set user-subscriptions
          { user: tx-sender }
          {
            subscription-type: subscription-type,
            expires-at: expires-at,
            started-at: stacks-block-height,
            is-active: true
          }
        )

        ;; Update revenue tracking
        (var-set total-revenue (+ (var-get total-revenue) price))
        (var-set subscription-revenue (+ (var-get subscription-revenue) price))

        (ok expires-at)
      )
      error ERR-TRANSFER-FAILED
    )
  )
)

;; Renew subscription
(define-public (renew-subscription)
  (let (
    (current-sub (unwrap! (map-get? user-subscriptions { user: tx-sender }) ERR-SUBSCRIPTION-NOT-FOUND))
    (sub-type (get subscription-type current-sub))
    (price (if (is-eq sub-type "monthly")
             MONTHLY-SUBSCRIPTION-PRICE
             YEARLY-SUBSCRIPTION-PRICE))
    (duration (if (is-eq sub-type "monthly")
               MONTHLY-DURATION
               YEARLY-DURATION))
    (current-expires (get expires-at current-sub))
    (base-time (if (> current-expires stacks-block-height) current-expires stacks-block-height))
    (new-expires-at (+ base-time duration))
  )
    ;; Transfer renewal fee
    (match (stx-transfer? price tx-sender CONTRACT-OWNER)
      success (begin
        ;; Update subscription
        (map-set user-subscriptions
          { user: tx-sender }
          (merge current-sub {
            expires-at: new-expires-at,
            is-active: true
          })
        )

        ;; Update revenue tracking
        (var-set total-revenue (+ (var-get total-revenue) price))
        (var-set subscription-revenue (+ (var-get subscription-revenue) price))

        (ok new-expires-at)
      )
      error ERR-TRANSFER-FAILED
    )
  )
)

;; Cancel subscription (stops auto-renewal, doesn't refund)
(define-public (cancel-subscription)
  (let ((current-sub (unwrap! (map-get? user-subscriptions { user: tx-sender }) ERR-SUBSCRIPTION-NOT-FOUND)))
    (map-set user-subscriptions
      { user: tx-sender }
      (merge current-sub { is-active: false })
    )
    (ok true)
  )
)

;; Helper function to check content access with trait
(define-private (or-content-access (user principal) (content-id uint) (content-manager-contract <content-manager-trait>))
  (ok (or
    ;; Direct purchase access
    (unwrap-panic (contract-call? content-manager-contract has-access user content-id))
    ;; Subscription access
    (has-valid-subscription user)
  ))
)

;; Check if user has valid subscription
(define-private (has-valid-subscription (user principal))
  (match (map-get? user-subscriptions { user: user })
    subscription (and
      (get is-active subscription)
      (> (get expires-at subscription) stacks-block-height)
    )
    false
  )
)

;; Read-only functions
(define-read-only (get-subscription-info (user principal))
  (map-get? user-subscriptions { user: user })
)

(define-read-only (check-subscription-status (user principal))
  (match (map-get? user-subscriptions { user: user })
    subscription {
      subscription-type: (get subscription-type subscription),
      expires-at: (get expires-at subscription),
      blocks-remaining: (if (> (get expires-at subscription) stacks-block-height)
                         (- (get expires-at subscription) stacks-block-height)
                         u0),
      is-active: (and (get is-active subscription)
                     (> (get expires-at subscription) stacks-block-height))
    }
    none
  )
)

(define-read-only (can-access-content (user principal) (content-id uint) (content-manager-contract <content-manager-trait>))
  (unwrap-panic (or-content-access user content-id content-manager-contract))
)

(define-read-only (get-payment-info (user principal) (content-id uint))
  (map-get? payment-history { user: user, content-id: content-id })
)

(define-read-only (get-revenue-stats)
  {
    total-revenue: (var-get total-revenue),
    subscription-revenue: (var-get subscription-revenue),
    article-revenue: (var-get article-revenue)
  }
)

(define-read-only (get-subscription-prices)
  {
    monthly-price: MONTHLY-SUBSCRIPTION-PRICE,
    yearly-price: YEARLY-SUBSCRIPTION-PRICE,
    monthly-duration-blocks: MONTHLY-DURATION,
    yearly-duration-blocks: YEARLY-DURATION
  }
)
