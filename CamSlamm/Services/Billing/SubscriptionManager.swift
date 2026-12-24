import Foundation
import Observation
import os
import StoreKit

/// Manages CamSlamm's `$7.99/month` auto-renewable subscription with a 7-day free trial via StoreKit 2.
@Observable
@MainActor
public final class SubscriptionManager {
    public static let monthlyProductID = "com.camslamm.app.pro.monthly"
    public static let privacyPolicyURL = URL(string: "https://camslamm.app/privacy")!
    public static let termsOfUseURL = URL(string: "https://camslamm.app/terms")!

    public private(set) var monthlyProduct: Product?
    public private(set) var isSubscribed: Bool = false
    public private(set) var isLoading: Bool = false
    public private(set) var statusMessage: String?

    /// Allows unsigned local/CI preview builds (non-App-Store) to be tested without StoreKit sandbox signing.
    public var isUnsignedPreviewBuild: Bool {
        #if DEBUG
        return true
        #else
        return Bundle.main.appStoreReceiptURL.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true
        #endif
    }

    /// True when the user has an active StoreKit 2 subscription/trial (or is testing an unsigned preview build).
    public var canRecordAndUpload: Bool {
        isSubscribed || isUnsignedPreviewBuild
    }

    @ObservationIgnored private nonisolated let updatesTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    public init(startListening: Bool = true) {
        if startListening {
            let task = observeTransactionUpdates()
            updatesTaskLock.withLock { $0 = task }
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
    }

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
        var active = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result,
               transaction.productID == Self.monthlyProductID,
               transaction.revocationDate == nil {
                active = true
            }
        }
        isSubscribed = active
    }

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
}
