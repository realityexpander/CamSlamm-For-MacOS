import AppKit
import Foundation
import Observation
import os
import StoreKit

// MARK: - Local Trial Storage Abstraction

@MainActor
public protocol TrialDateStorage {
    func loadTrialStartDate() -> Date?
    func saveTrialStartDate(_ date: Date)
}

@MainActor
public struct PersistentTrialDateStorage: TrialDateStorage {
    private static let defaultsKey = "com.camslamm.localTrialStartDateV1"
    private let defaults: UserDefaults
    private let useKeychain: Bool

    public init(defaults: UserDefaults = .standard, useKeychain: Bool = true) {
        self.defaults = defaults
        self.useKeychain = useKeychain
    }

    public func loadTrialStartDate() -> Date? {
        if useKeychain, let keychainDate = try? KeychainStore.loadLocalTrialStartDate() {
            if defaults.object(forKey: Self.defaultsKey) == nil {
                defaults.set(keychainDate.timeIntervalSince1970, forKey: Self.defaultsKey)
            }
            return keychainDate
        }
        if let seconds = defaults.object(forKey: Self.defaultsKey) as? Double {
            let date = Date(timeIntervalSince1970: seconds)
            if useKeychain {
                try? KeychainStore.saveLocalTrialStartDate(date)
            }
            return date
        }
        return nil
    }

    public func saveTrialStartDate(_ date: Date) {
        defaults.set(date.timeIntervalSince1970, forKey: Self.defaultsKey)
        if useKeychain {
            try? KeychainStore.saveLocalTrialStartDate(date)
        }
    }
}

@MainActor
public final class InMemoryTrialDateStorage: TrialDateStorage {
    public var storedDate: Date?

    public init(initialDate: Date? = nil) {
        self.storedDate = initialDate
    }

    public func loadTrialStartDate() -> Date? {
        storedDate
    }

    public func saveTrialStartDate(_ date: Date) {
        storedDate = date
    }
}

// MARK: - SubscriptionManager

/// Manages CamSlamm's `$7.99/month` auto-renewable subscription via StoreKit 2 alongside a friction-free
/// 7-day local first-launch free trial.
@Observable
@MainActor
public final class SubscriptionManager {
    public static let monthlyProductID = "com.camslamm.app.pro.monthly"
    public static let localTrialDurationDays = 7
    public static let privacyPolicyURL = URL(string: "https://realityexpander.github.io/CamSlamm-For-MacOS/CamSlamm-Privacy-Policy.html")!
    public static let termsOfUseURL = URL(string: "https://realityexpander.github.io/CamSlamm-For-MacOS/CamSlamm-Terms-of-Service.html")!
    public static let manageSubscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions")!

    public private(set) var monthlyProduct: Product?
    public private(set) var isSubscribed: Bool = false
    public private(set) var willAutoRenew: Bool = false
    public private(set) var isStoreKitIntroTrial: Bool = false
    public private(set) var storeKitExpirationDate: Date?
    public private(set) var localTrialStartDate: Date
    public private(set) var lastEvaluationDate: Date
    public private(set) var isLoading: Bool = false
    public private(set) var statusMessage: String?

    private struct ObserverBox: @unchecked Sendable {
        let token: any NSObjectProtocol
    }

    @ObservationIgnored private let trialStorage: any TrialDateStorage
    @ObservationIgnored private let nowProvider: @Sendable () -> Date
    @ObservationIgnored private nonisolated let updatesTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private nonisolated let activationObserverLock = OSAllocatedUnfairLock<ObserverBox?>(initialState: nil)

    public init(
        startListening: Bool = true,
        defaults: UserDefaults = .standard,
        trialStorage: (any TrialDateStorage)? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        let resolvedStorage = trialStorage ?? PersistentTrialDateStorage(defaults: defaults, useKeychain: startListening)
        self.trialStorage = resolvedStorage
        self.nowProvider = nowProvider

        let currentNow = nowProvider()
        self.lastEvaluationDate = currentNow
        if let existingStart = resolvedStorage.loadTrialStartDate() {
            self.localTrialStartDate = existingStart
        } else {
            self.localTrialStartDate = currentNow
            resolvedStorage.saveTrialStartDate(currentNow)
        }

        if startListening {
            let txTask = observeTransactionUpdates()
            updatesTaskLock.withLock { $0 = txTask }
            let token = observeAppActivation()
            activationObserverLock.withLock { $0 = ObserverBox(token: token) }
            Task {
                await loadProducts()
                await refreshEntitlements()
            }
        }
    }

    deinit {
        updatesTaskLock.withLock { task in
            task?.cancel()
            task = nil
        }
        let box: ObserverBox? = activationObserverLock.withLock { current in
            let prev = current
            current = nil
            return prev
        }
        if let box {
            NotificationCenter.default.removeObserver(box.token)
        }
    }

    // MARK: - Derived Trial & Subscription State

    private var evaluationNow: Date {
        _ = lastEvaluationDate
        return nowProvider()
    }

    public var localTrialExpirationDate: Date {
        localTrialStartDate.addingTimeInterval(TimeInterval(Self.localTrialDurationDays * 86_400))
    }

    public var localTrialDaysRemaining: Int {
        Self.daysRemaining(until: localTrialExpirationDate, from: evaluationNow)
    }

    /// True while the user is within their 7-day local first-launch trial (and hasn't subscribed in StoreKit yet).
    public var isLocalTrialActive: Bool {
        !isSubscribed && evaluationNow < localTrialExpirationDate
    }

    /// True when the user is either in the 7-day local free trial or an active StoreKit introductory free trial.
    public var isInFreeTrial: Bool {
        isLocalTrialActive || (isSubscribed && isStoreKitIntroTrial && willAutoRenew)
    }

    public var activeTrialExpirationDate: Date {
        if isSubscribed && isStoreKitIntroTrial, let skExp = storeKitExpirationDate {
            return skExp
        }
        return localTrialExpirationDate
    }

    public var activeTrialDaysRemaining: Int {
        Self.daysRemaining(until: activeTrialExpirationDate, from: evaluationNow)
    }

    /// True when the user cancelled their StoreKit subscription (`willAutoRenew == false`) and still has active days left.
    public var isCancelledWithRemainingTime: Bool {
        guard isSubscribed && !willAutoRenew else { return false }
        if let exp = storeKitExpirationDate {
            return exp > evaluationNow
        }
        return true
    }

    /// Remaining days on a StoreKit subscription (0 if none or expired).
    public var subscriptionDaysRemaining: Int {
        guard isSubscribed, let exp = storeKitExpirationDate else { return 0 }
        return Self.daysRemaining(until: exp, from: evaluationNow)
    }

    /// True when the user can use Pro features (Recording, YouTube Upload, AI Thumbnails & Transcription, Still Photo Capture).
    public var canRecordAndUpload: Bool {
        if isSubscribed {
            if let exp = storeKitExpirationDate {
                return exp > evaluationNow
            }
            return true
        }
        return isLocalTrialActive
    }

    // MARK: - CamSlamm Menu Labels

    /// Primary status line shown in the CamSlamm application menu.
    public var menuStatusItemTitle: String? {
        if isCancelledWithRemainingTime {
            let days = subscriptionDaysRemaining
            let unit = days == 1 ? "day" : "days"
            return "\(days) \(unit) remaining on subscription"
        }

        if isInFreeTrial || !isSubscribed {
            let expDate = activeTrialExpirationDate
            let days = Self.daysRemaining(until: expDate, from: evaluationNow)
            let unit = days == 1 ? "day" : "days"
            let formatted = Self.formatExpirationDate(expDate)
            return "\(days) \(unit) left on free trial, Expires \(formatted)"
        }

        return nil
    }

    /// Secondary action item shown below the status line in the CamSlamm application menu.
    public var menuActionItemTitle: String {
        if isCancelledWithRemainingTime {
            return "Renew Subscription..."
        }
        if isSubscribed {
            return "Manage Subscription..."
        }
        return "Purchase Subscription..."
    }

    // MARK: - Formatting Helpers

    public static func daysRemaining(until expirationDate: Date, from now: Date) -> Int {
        let remaining = expirationDate.timeIntervalSince(now)
        guard remaining > 0 else { return 0 }
        return max(1, Int(ceil(remaining / 86_400.0)))
    }

    public static func formatExpirationDate(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MM/dd/yy"
        return formatter.string(from: date)
    }

    public func touchEvaluationDate() {
        lastEvaluationDate = nowProvider()
    }

    /// Used by unit tests to verify UI & gating behavior across StoreKit entitlement states without Apple ID network calls.
    public func applySimulatedStoreKitState(
        isSubscribed: Bool,
        willAutoRenew: Bool = true,
        isIntroTrial: Bool = false,
        expirationDate: Date? = nil
    ) {
        self.isSubscribed = isSubscribed
        self.willAutoRenew = isSubscribed ? willAutoRenew : false
        self.isStoreKitIntroTrial = isSubscribed ? isIntroTrial : false
        self.storeKitExpirationDate = isSubscribed ? expirationDate : nil
        self.lastEvaluationDate = nowProvider()
    }

    // MARK: - StoreKit 2 Actions

    public func loadProducts() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let products = try await Product.products(for: [Self.monthlyProductID])
            monthlyProduct = products.first
        } catch {
            statusMessage = "Unable to load subscription options: \(error.localizedDescription)"
        }
    }

    public func purchase() async {
        if monthlyProduct == nil {
            await loadProducts()
        }
        guard let product = monthlyProduct else {
            statusMessage = "Subscription product is not available yet."
            return
        }
        isLoading = true
        defer { isLoading = false }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                if case .verified(let transaction) = verification {
                    await transaction.finish()
                    await refreshEntitlements()
                    statusMessage = "CamSlamm Pro is active!"
                } else {
                    statusMessage = "Purchase could not be verified."
                }
            case .userCancelled:
                statusMessage = nil
            case .pending:
                statusMessage = "Purchase is pending approval."
            @unknown default:
                break
            }
        } catch {
            statusMessage = "Purchase failed: \(error.localizedDescription)"
        }
    }

    /// Re-subscribes or re-enables auto-renewal when a subscription was previously cancelled.
    public func renewSubscription() async {
        if monthlyProduct == nil {
            await loadProducts()
        }
        if monthlyProduct != nil {
            await purchase()
        } else {
            openManageSubscriptions()
        }
    }

    /// Opens Apple's official App Store Subscriptions management page so the user can cancel or modify auto-renewal.
    public func openManageSubscriptions() {
        NSWorkspace.shared.open(Self.manageSubscriptionsURL)
        statusMessage = "Opened App Store Subscriptions. Status updates automatically when you return to CamSlamm."
    }

    public func restorePurchases() async {
        isLoading = true
        defer { isLoading = false }
        do {
            try await AppStore.sync()
            await refreshEntitlements()
            statusMessage = isSubscribed ? "Purchases restored." : "No active subscription found."
        } catch {
            statusMessage = "Restore failed: \(error.localizedDescription)"
        }
    }

    public func refreshEntitlements() async {
        lastEvaluationDate = nowProvider()
        if monthlyProduct == nil {
            if let products = try? await Product.products(for: [Self.monthlyProductID]),
               let first = products.first {
                monthlyProduct = first
            }
        }

        let now = nowProvider()
        var foundActive = false
        var foundAutoRenew = true
        var foundIntroTrial = false
        var foundExpiration: Date?

        if let statuses = try? await monthlyProduct?.subscription?.status {
            for status in statuses {
                guard case .verified(let transaction) = status.transaction,
                      transaction.productID == Self.monthlyProductID,
                      transaction.revocationDate == nil else {
                    continue
                }
                let validState: Bool = {
                    switch status.state {
                    case .subscribed, .inGracePeriod, .inBillingRetryPeriod:
                        if let exp = transaction.expirationDate {
                            return exp > now
                        }
                        return true
                    default:
                        return false
                    }
                }()
                guard validState else { continue }

                foundActive = true
                foundExpiration = transaction.expirationDate
                foundIntroTrial = (transaction.offerType == .introductory)
                if case .verified(let renewalInfo) = status.renewalInfo {
                    foundAutoRenew = renewalInfo.willAutoRenew
                } else {
                    foundAutoRenew = true
                }
                break
            }
        }

        if !foundActive {
            for await result in Transaction.currentEntitlements {
                if case .verified(let transaction) = result,
                   transaction.productID == Self.monthlyProductID,
                   transaction.revocationDate == nil {
                    if let exp = transaction.expirationDate, exp <= now {
                        continue
                    }
                    foundActive = true
                    foundExpiration = transaction.expirationDate
                    foundIntroTrial = (transaction.offerType == .introductory)
                    foundAutoRenew = true
                    break
                }
            }
        }

        isSubscribed = foundActive
        willAutoRenew = foundActive ? foundAutoRenew : false
        isStoreKitIntroTrial = foundActive ? foundIntroTrial : false
        storeKitExpirationDate = foundActive ? foundExpiration : nil
    }

    // MARK: - Background Listeners

    private func observeTransactionUpdates() -> Task<Void, Never> {
        Task(priority: .background) { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let transaction) = result {
                    await transaction.finish()
                    await self?.refreshEntitlements()
                }
            }
        }
    }

    private func observeAppActivation() -> any NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let manager = self else { return }
            Task { @MainActor in
                manager.touchEvaluationDate()
                await manager.refreshEntitlements()
            }
        }
    }
}
