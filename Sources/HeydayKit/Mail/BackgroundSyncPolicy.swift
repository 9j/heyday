import Foundation

/// Single source of truth for Heyday's iOS `BGTaskScheduler` task identifiers,
/// scheduling intervals, and bounded background timeouts.
public enum BackgroundSyncSchedule {
    /// Short periodic wake (~15 min) for checking new mail, updating widgets, badges, and notifications.
    public static let appRefreshTaskIdentifier = "app.heyday.Heyday.mail-refresh"
    /// Longer opportunistic wake (typically charging/Wi-Fi, ~45 min) that also caches Set Aside bodies offline.
    public static let processingTaskIdentifier = "app.heyday.Heyday.mail-sync"

    public static let appRefreshInterval: TimeInterval = 15 * 60
    public static let processingInterval: TimeInterval = 45 * 60

    public static let appRefreshConnectTimeout: Duration = .seconds(12)
    public static let appRefreshSyncTimeout: Duration = .seconds(12)
    public static let processingConnectTimeout: Duration = .seconds(20)
    public static let processingSyncTimeout: Duration = .seconds(40)

    public static func nextAppRefreshDate(from now: Date = Date()) -> Date {
        now.addingTimeInterval(appRefreshInterval)
    }

    public static func nextProcessingDate(from now: Date = Date()) -> Date {
        now.addingTimeInterval(processingInterval)
    }
}

/// Which background refresh budget and scope a sync pass runs under.
public enum BackgroundSyncKind: String, Codable, Equatable, Sendable {
    case appRefresh
    case processing
    case manual

    public var includesOfflineSetAside: Bool {
        switch self {
        case .appRefresh: false
        case .processing, .manual: true
        }
    }

    public var connectTimeout: Duration {
        switch self {
        case .appRefresh: BackgroundSyncSchedule.appRefreshConnectTimeout
        case .processing, .manual: BackgroundSyncSchedule.processingConnectTimeout
        }
    }

    public var syncTimeout: Duration {
        switch self {
        case .appRefresh: BackgroundSyncSchedule.appRefreshSyncTimeout
        case .processing, .manual: BackgroundSyncSchedule.processingSyncTimeout
        }
    }
}

/// Persisted outcome of the most recent background sync pass, surfaced in iOS Settings.
public struct BackgroundSyncRecord: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Equatable, Sendable {
        case succeeded
        case noAccounts
        case timedOut
        case failed
    }

    public var completedAt: Date
    public var kind: BackgroundSyncKind
    public var outcome: Outcome
    public var accountsSynced: Int
    public var unreadMeboxCount: Int?
    public var notificationsPosted: Int

    public init(
        completedAt: Date,
        kind: BackgroundSyncKind,
        outcome: Outcome,
        accountsSynced: Int,
        unreadMeboxCount: Int?,
        notificationsPosted: Int
    ) {
        self.completedAt = completedAt
        self.kind = kind
        self.outcome = outcome
        self.accountsSynced = accountsSynced
        self.unreadMeboxCount = unreadMeboxCount
        self.notificationsPosted = notificationsPosted
    }

    /// Whether the iOS `BGTask` should report success so the system keeps waking Heyday regularly.
    public var isTaskSuccess: Bool {
        switch outcome {
        case .succeeded, .noAccounts: true
        case .timedOut, .failed: false
        }
    }
}
