import Foundation

/// Persists which unread conversations have already been seen per account so both
/// foreground refreshes and cold iOS background wakes announce genuinely new mail
/// without ever re-announcing mail that was already present.
public struct AnnouncedMailLedger: Codable, Equatable, Sendable {
    public static let maxStoredIDsPerAccount = 250

    /// Known conversation IDs per account ID. A missing key means the account has never
    /// been seeded yet (so its first snapshot seeds quietly without posting notifications).
    /// An empty array means the account was seeded with zero unread announceable mail.
    private var knownByAccount: [String: [String]]

    public init(knownByAccount: [String: [String]] = [:]) {
        self.knownByAccount = knownByAccount
    }

    public func knownIDs(for accountID: String) -> [String]? {
        knownByAccount[accountID]
    }

    /// Reconciles the current set of announceable unread conversation IDs for one account.
    ///
    /// - Returns: The subset of `currentConversationIDs` that are genuinely new since the
    ///   previous reconciliation, preserving input order. On the first observation of an
    ///   account, seeds the ledger and returns `[]` so existing unread mail is never spammed.
    public mutating func reconcile(
        accountID: String,
        currentConversationIDs: [String]
    ) -> [String] {
        let normalized = Self.deduplicatedAndCapped(currentConversationIDs)
        guard let previous = knownByAccount[accountID] else {
            knownByAccount[accountID] = normalized
            return []
        }
        let previousSet = Set(previous)
        let arrivals = normalized.filter { !previousSet.contains($0) }
        knownByAccount[accountID] = normalized
        return arrivals
    }

    /// Removes all stored tracking for an account that was signed out.
    public mutating func removeAccount(_ accountID: String) {
        knownByAccount.removeValue(forKey: accountID)
    }

    /// Drops entries for accounts that are no longer configured.
    public mutating func prune(keeping activeAccountIDs: Set<String>) {
        knownByAccount = knownByAccount.filter { activeAccountIDs.contains($0.key) }
    }

    private static func deduplicatedAndCapped(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(ids.count, maxStoredIDsPerAccount))
        for id in ids {
            if seen.insert(id).inserted {
                result.append(id)
                if result.count >= maxStoredIDsPerAccount { break }
            }
        }
        return result
    }
}
