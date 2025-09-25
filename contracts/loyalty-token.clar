;; Loyalty Token Smart Contract
;; Issue and redeem loyalty points that work across partner merchant networks
;; This contract enables a universal loyalty program with cross-merchant redemption

;; Fungible Token Implementation
;; Note: SIP-010 trait implementation can be added later

;; Define the Loyalty Token
(define-fungible-token loyalty-token)

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-INSUFFICIENT-BALANCE (err u101))
(define-constant ERR-MERCHANT-NOT-FOUND (err u102))
(define-constant ERR-MERCHANT-NOT-ACTIVE (err u103))
(define-constant ERR-INVALID-AMOUNT (err u104))
(define-constant ERR-CUSTOMER-NOT-FOUND (err u105))
(define-constant ERR-REWARD-NOT-FOUND (err u106))
(define-constant ERR-REWARD-EXPIRED (err u107))
(define-constant ERR-CAMPAIGN-NOT-ACTIVE (err u108))
(define-constant ERR-INVALID-TIER (err u109))
(define-constant ERR-TOKEN-TRANSFER-FAILED (err u110))

;; Token Configuration
(define-constant TOKEN-NAME "Universal Loyalty Token")
(define-constant TOKEN-SYMBOL "ULT")
(define-constant TOKEN-DECIMALS u6)
(define-constant INITIAL-SUPPLY u1000000000000) ;; 1 billion tokens with 6 decimals
(define-constant MAX-SUPPLY u10000000000000) ;; 10 billion tokens max
(define-constant PLATFORM-FEE-RATE u50) ;; 0.5% platform fee (50/10000)

;; Tier Constants
(define-constant TIER-BRONZE u1)
(define-constant TIER-SILVER u2)
(define-constant TIER-GOLD u3)
(define-constant TIER-PLATINUM u4)

;; Merchant Status
(define-constant MERCHANT-STATUS-ACTIVE u1)
(define-constant MERCHANT-STATUS-SUSPENDED u2)
(define-constant MERCHANT-STATUS-PENDING u3)

;; Data Variables
(define-data-var total-supply uint INITIAL-SUPPLY)
(define-data-var merchant-counter uint u0)
(define-data-var campaign-counter uint u0)
(define-data-var reward-counter uint u0)
(define-data-var platform-fees-collected uint u0)

;; Data Maps

;; Token balances (required by SIP-010)
(define-map token-balances principal uint)

;; Merchant registry
(define-map merchants
    uint ;; merchant-id
    {
        owner: principal,
        name: (string-ascii 64),
        description: (string-ascii 256),
        status: uint, ;; 1=active, 2=suspended, 3=pending
        earning-rate: uint, ;; tokens per STX spent (with decimals)
        redemption-rate: uint, ;; STX value per token (with decimals)
        total-tokens-issued: uint,
        total-tokens-redeemed: uint,
        registration-date: uint,
        last-activity: uint
    }
)

;; Customer profiles
(define-map customers
    principal
    {
        total-earned: uint,
        total-redeemed: uint,
        tier: uint, ;; 1=bronze, 2=silver, 3=gold, 4=platinum
        tier-points: uint, ;; points toward next tier
        registration-date: uint,
        last-activity: uint,
        referral-count: uint
    }
)

;; Merchant-specific customer data
(define-map merchant-customers
    {merchant-id: uint, customer: principal}
    {
        tokens-earned: uint,
        tokens-redeemed: uint,
        last-transaction: uint,
        loyalty-level: uint
    }
)

;; Loyalty campaigns
(define-map campaigns
    uint ;; campaign-id
    {
        merchant-id: uint,
        name: (string-ascii 64),
        description: (string-ascii 256),
        multiplier: uint, ;; earning rate multiplier (100 = 1x, 200 = 2x)
        start-height: uint,
        end-height: uint,
        max-tokens: uint,
        tokens-distributed: uint,
        is-active: bool
    }
)

;; Reward offerings
(define-map rewards
    uint ;; reward-id
    {
        merchant-id: uint,
        name: (string-ascii 64),
        description: (string-ascii 256),
        cost-in-tokens: uint,
        max-redemptions: uint,
        current-redemptions: uint,
        expiry-height: uint,
        is-active: bool,
        tier-required: uint
    }
)

;; Transaction history
(define-map transactions
    uint ;; transaction-id
    {
        customer: principal,
        merchant-id: uint,
        transaction-type: (string-ascii 20), ;; "earn", "redeem", "transfer"
        amount: uint,
        timestamp: uint,
        campaign-id: (optional uint)
    }
)

(define-data-var transaction-counter uint u0)

;; Public Functions

;; Initialize contract with initial token distribution
(define-public (initialize)
    (begin
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        (try! (ft-mint? loyalty-token INITIAL-SUPPLY CONTRACT-OWNER))
        (map-set token-balances CONTRACT-OWNER INITIAL-SUPPLY)
        (ok true)
    )
)

;; Register new merchant
(define-public (register-merchant 
    (name (string-ascii 64))
    (description (string-ascii 256))
    (earning-rate uint)
    (redemption-rate uint)
    )
    (let
        (
            (merchant-id (+ (var-get merchant-counter) u1))
        )
        (asserts! (> earning-rate u0) ERR-INVALID-AMOUNT)
        (asserts! (> redemption-rate u0) ERR-INVALID-AMOUNT)
        
        ;; Create merchant record
        (map-set merchants merchant-id {
            owner: tx-sender,
            name: name,
            description: description,
            status: MERCHANT-STATUS-PENDING,
            earning-rate: earning-rate,
            redemption-rate: redemption-rate,
            total-tokens-issued: u0,
            total-tokens-redeemed: u0,
            registration-date: stacks-block-height,
            last-activity: stacks-block-height
        })
        
        ;; Update counter
        (var-set merchant-counter merchant-id)
        
        (ok merchant-id)
    )
)

;; Activate merchant (admin only)
(define-public (activate-merchant (merchant-id uint))
    (let
        (
            (merchant (unwrap! (map-get? merchants merchant-id) ERR-MERCHANT-NOT-FOUND))
        )
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        (map-set merchants merchant-id 
            (merge merchant {status: MERCHANT-STATUS-ACTIVE})
        )
        (ok true)
    )
)

;; Issue tokens to customer (called by merchants)
(define-public (issue-tokens (customer principal) (amount uint) (merchant-id uint))
    (let
        (
            (merchant (unwrap! (map-get? merchants merchant-id) ERR-MERCHANT-NOT-FOUND))
            (customer-profile (default-to {
                total-earned: u0,
                total-redeemed: u0,
                tier: TIER-BRONZE,
                tier-points: u0,
                registration-date: stacks-block-height,
                last-activity: stacks-block-height,
                referral-count: u0
            } (map-get? customers customer)))
            (transaction-id (+ (var-get transaction-counter) u1))
        )
        ;; Validate merchant and amount
        (asserts! (is-eq tx-sender (get owner merchant)) ERR-NOT-AUTHORIZED)
        (asserts! (is-eq (get status merchant) MERCHANT-STATUS-ACTIVE) ERR-MERCHANT-NOT-ACTIVE)
        (asserts! (> amount u0) ERR-INVALID-AMOUNT)
        
        ;; Transfer tokens from contract to customer
        (try! (ft-transfer? loyalty-token amount (as-contract tx-sender) customer))
        
        ;; Update customer profile
        (map-set customers customer 
            (merge customer-profile {
                total-earned: (+ (get total-earned customer-profile) amount),
                last-activity: stacks-block-height,
                tier-points: (+ (get tier-points customer-profile) (/ amount u1000))
            })
        )
        
        ;; Update merchant-customer relationship
        (let
            (
                (merchant-customer-data (default-to {
                    tokens-earned: u0,
                    tokens-redeemed: u0,
                    last-transaction: stacks-block-height,
                    loyalty-level: u1
                } (map-get? merchant-customers {merchant-id: merchant-id, customer: customer})))
            )
            (map-set merchant-customers {merchant-id: merchant-id, customer: customer}
                (merge merchant-customer-data {
                    tokens-earned: (+ (get tokens-earned merchant-customer-data) amount),
                    last-transaction: stacks-block-height
                })
            )
        )
        
        ;; Update merchant stats
        (map-set merchants merchant-id
            (merge merchant {
                total-tokens-issued: (+ (get total-tokens-issued merchant) amount),
                last-activity: stacks-block-height
            })
        )
        
        ;; Record transaction
        (map-set transactions transaction-id {
            customer: customer,
            merchant-id: merchant-id,
            transaction-type: "earn",
            amount: amount,
            timestamp: stacks-block-height,
            campaign-id: none
        })
        
        (var-set transaction-counter transaction-id)
        
        ;; Check for tier upgrade (ignore result)
        (unwrap-panic (check-tier-upgrade customer))
        
        (ok transaction-id)
    )
)

;; Redeem tokens for rewards
(define-public (redeem-tokens (reward-id uint) (merchant-id uint))
    (let
        (
            (reward (unwrap! (map-get? rewards reward-id) ERR-REWARD-NOT-FOUND))
            (merchant (unwrap! (map-get? merchants merchant-id) ERR-MERCHANT-NOT-FOUND))
            (customer-profile (unwrap! (map-get? customers tx-sender) ERR-CUSTOMER-NOT-FOUND))
            (customer-balance (ft-get-balance loyalty-token tx-sender))
            (platform-fee (/ (* (get cost-in-tokens reward) PLATFORM-FEE-RATE) u10000))
            (merchant-amount (- (get cost-in-tokens reward) platform-fee))
            (transaction-id (+ (var-get transaction-counter) u1))
        )
        ;; Validate redemption
        (asserts! (get is-active reward) ERR-REWARD-NOT-FOUND)
        (asserts! (is-eq (get merchant-id reward) merchant-id) ERR-MERCHANT-NOT-FOUND)
        (asserts! (<= stacks-block-height (get expiry-height reward)) ERR-REWARD-EXPIRED)
        (asserts! (>= (get tier customer-profile) (get tier-required reward)) ERR-INVALID-TIER)
        (asserts! (>= customer-balance (get cost-in-tokens reward)) ERR-INSUFFICIENT-BALANCE)
        (asserts! (< (get current-redemptions reward) (get max-redemptions reward)) ERR-REWARD-EXPIRED)
        
        ;; Transfer tokens from customer to contract for fees
        (try! (ft-transfer? loyalty-token platform-fee tx-sender (as-contract tx-sender)))
        
        ;; Transfer tokens to merchant
        (try! (ft-transfer? loyalty-token merchant-amount tx-sender (get owner merchant)))
        
        ;; Update reward redemption count
        (map-set rewards reward-id
            (merge reward {
                current-redemptions: (+ (get current-redemptions reward) u1)
            })
        )
        
        ;; Update customer profile
        (map-set customers tx-sender
            (merge customer-profile {
                total-redeemed: (+ (get total-redeemed customer-profile) (get cost-in-tokens reward)),
                last-activity: stacks-block-height
            })
        )
        
        ;; Update merchant stats
        (map-set merchants merchant-id
            (merge merchant {
                total-tokens-redeemed: (+ (get total-tokens-redeemed merchant) (get cost-in-tokens reward)),
                last-activity: stacks-block-height
            })
        )
        
        ;; Update platform fees
        (var-set platform-fees-collected (+ (var-get platform-fees-collected) platform-fee))
        
        ;; Record transaction
        (map-set transactions transaction-id {
            customer: tx-sender,
            merchant-id: merchant-id,
            transaction-type: "redeem",
            amount: (get cost-in-tokens reward),
            timestamp: stacks-block-height,
            campaign-id: none
        })
        
        (var-set transaction-counter transaction-id)
        
        (ok transaction-id)
    )
)

;; Create loyalty campaign
(define-public (create-campaign
    (merchant-id uint)
    (name (string-ascii 64))
    (description (string-ascii 256))
    (multiplier uint)
    (duration-blocks uint)
    (max-tokens uint)
    )
    (let
        (
            (campaign-id (+ (var-get campaign-counter) u1))
            (merchant (unwrap! (map-get? merchants merchant-id) ERR-MERCHANT-NOT-FOUND))
        )
        (asserts! (is-eq tx-sender (get owner merchant)) ERR-NOT-AUTHORIZED)
        (asserts! (> multiplier u0) ERR-INVALID-AMOUNT)
        (asserts! (> duration-blocks u0) ERR-INVALID-AMOUNT)
        
        (map-set campaigns campaign-id {
            merchant-id: merchant-id,
            name: name,
            description: description,
            multiplier: multiplier,
            start-height: stacks-block-height,
            end-height: (+ stacks-block-height duration-blocks),
            max-tokens: max-tokens,
            tokens-distributed: u0,
            is-active: true
        })
        
        (var-set campaign-counter campaign-id)
        
        (ok campaign-id)
    )
)

;; Create reward offering
(define-public (create-reward
    (merchant-id uint)
    (name (string-ascii 64))
    (description (string-ascii 256))
    (cost-in-tokens uint)
    (max-redemptions uint)
    (duration-blocks uint)
    (tier-required uint)
    )
    (let
        (
            (reward-id (+ (var-get reward-counter) u1))
            (merchant (unwrap! (map-get? merchants merchant-id) ERR-MERCHANT-NOT-FOUND))
        )
        (asserts! (is-eq tx-sender (get owner merchant)) ERR-NOT-AUTHORIZED)
        (asserts! (> cost-in-tokens u0) ERR-INVALID-AMOUNT)
        (asserts! (and (>= tier-required u1) (<= tier-required u4)) ERR-INVALID-TIER)
        
        (map-set rewards reward-id {
            merchant-id: merchant-id,
            name: name,
            description: description,
            cost-in-tokens: cost-in-tokens,
            max-redemptions: max-redemptions,
            current-redemptions: u0,
            expiry-height: (+ stacks-block-height duration-blocks),
            is-active: true,
            tier-required: tier-required
        })
        
        (var-set reward-counter reward-id)
        
        (ok reward-id)
    )
)

;; Transfer tokens between users
(define-public (transfer (amount uint) (sender principal) (recipient principal) (memo (optional (buff 34))))
    (begin
        (asserts! (is-eq tx-sender sender) ERR-NOT-AUTHORIZED)
        (try! (ft-transfer? loyalty-token amount sender recipient))
        (match memo to-print (print to-print) 0x)
        
        ;; Record transaction
        (let
            (
                (transaction-id (+ (var-get transaction-counter) u1))
            )
            (map-set transactions transaction-id {
                customer: sender,
                merchant-id: u0,
                transaction-type: "transfer",
                amount: amount,
                timestamp: stacks-block-height,
                campaign-id: none
            })
            (var-set transaction-counter transaction-id)
        )
        
        (ok true)
    )
)

;; SIP-010 Standard Functions

(define-read-only (get-name)
    (ok TOKEN-NAME)
)

(define-read-only (get-symbol)
    (ok TOKEN-SYMBOL)
)

(define-read-only (get-decimals)
    (ok TOKEN-DECIMALS)
)

(define-read-only (get-balance (who principal))
    (ok (ft-get-balance loyalty-token who))
)

(define-read-only (get-total-supply)
    (ok (ft-get-supply loyalty-token))
)

(define-read-only (get-token-uri)
    (ok none)
)

;; Additional Read-Only Functions

;; Get merchant details
(define-read-only (get-merchant (merchant-id uint))
    (map-get? merchants merchant-id)
)

;; Get customer profile
(define-read-only (get-customer-profile (customer principal))
    (map-get? customers customer)
)

;; Get campaign details
(define-read-only (get-campaign (campaign-id uint))
    (map-get? campaigns campaign-id)
)

;; Get reward details
(define-read-only (get-reward (reward-id uint))
    (map-get? rewards reward-id)
)

;; Get merchant-customer relationship
(define-read-only (get-merchant-customer-data (merchant-id uint) (customer principal))
    (map-get? merchant-customers {merchant-id: merchant-id, customer: customer})
)

;; Get transaction details
(define-read-only (get-transaction (transaction-id uint))
    (map-get? transactions transaction-id)
)

;; Calculate tier from tier points
(define-read-only (calculate-tier (tier-points uint))
    (if (>= tier-points u10000) TIER-PLATINUM
    (if (>= tier-points u5000) TIER-GOLD
    (if (>= tier-points u1000) TIER-SILVER
    TIER-BRONZE
    )))
)

;; Get current counters
(define-read-only (get-counters)
    {
        merchants: (var-get merchant-counter),
        campaigns: (var-get campaign-counter),
        rewards: (var-get reward-counter),
        transactions: (var-get transaction-counter)
    }
)

;; Get platform stats
(define-read-only (get-platform-stats)
    {
        total-supply: (var-get total-supply),
        platform-fees: (var-get platform-fees-collected),
        total-merchants: (var-get merchant-counter),
        total-campaigns: (var-get campaign-counter),
        total-rewards: (var-get reward-counter)
    }
)

;; Private Functions

;; Check and update customer tier
(define-private (check-tier-upgrade (customer principal))
    (let
        (
            (customer-profile (unwrap-panic (map-get? customers customer)))
            (current-tier (get tier customer-profile))
            (tier-points (get tier-points customer-profile))
            (new-tier (calculate-tier tier-points))
        )
        (if (> new-tier current-tier)
            (begin
                (map-set customers customer
                    (merge customer-profile {tier: new-tier})
                )
                (ok true)
            )
            (ok false)
        )
    )
)

