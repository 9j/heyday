#if os(iOS)
import BackgroundTasks
import HeydayKit
import os
import UIKit

/// UIKit launch delegate so `BGTaskScheduler` handlers are registered before the app
/// finishes launching — required by iOS for cold background wakes.
final class HeydayAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BackgroundSyncManager.shared.registerTasksIfNeeded()
        BackgroundSyncManager.shared.scheduleAllTasks()
        return true
    }
}

/// Owns iOS `BGAppRefreshTask`, `BGProcessingTask`, and short background-entry grace windows
/// so Proton Direct and IMAP accounts continue syncing periodically even when Heyday is closed.
@MainActor
final class BackgroundSyncManager {
    static let shared = BackgroundSyncManager()

    private static let log = Logger(subsystem: "app.heyday.Heyday", category: "background-sync")

    private var hasRegisteredTasks = false
    private var graceTaskID: UIBackgroundTaskIdentifier = .invalid
    private var graceWorkTask: Task<Void, Never>?

    private init() {}

    /// Registers Heyday's refresh and processing background tasks once at launch.
    func registerTasksIfNeeded() {
        guard !hasRegisteredTasks else { return }
        hasRegisteredTasks = true

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundSyncSchedule.appRefreshTaskIdentifier,
            using: .main
        ) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            MainActor.assumeIsolated {
                self.handleAppRefresh(refreshTask)
            }
        }

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundSyncSchedule.processingTaskIdentifier,
            using: .main
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            MainActor.assumeIsolated {
                self.handleProcessing(processingTask)
            }
        }
    }

    /// Queues both periodic app refresh and opportunistic deeper sync tasks with iOS.
    func scheduleAllTasks() {
        scheduleAppRefresh()
        scheduleProcessing()
    }

    func scheduleAppRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: BackgroundSyncSchedule.appRefreshTaskIdentifier)
        request.earliestBeginDate = BackgroundSyncSchedule.nextAppRefreshDate()
        do {
            try BGTaskScheduler.shared.submit(request)
            Self.log.info("Scheduled BGAppRefreshTask for \(BackgroundSyncSchedule.appRefreshTaskIdentifier, privacy: .public)")
        } catch {
            Self.log.error("Failed to schedule BGAppRefreshTask: \(error.localizedDescription, privacy: .public)")
        }
    }

    func scheduleProcessing() {
        let request = BGProcessingTaskRequest(identifier: BackgroundSyncSchedule.processingTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = BackgroundSyncSchedule.nextProcessingDate()
        do {
            try BGTaskScheduler.shared.submit(request)
            Self.log.info("Scheduled BGProcessingTask for \(BackgroundSyncSchedule.processingTaskIdentifier, privacy: .public)")
        } catch {
            Self.log.error("Failed to schedule BGProcessingTask: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Called when iOS moves the app into the background: cleanly stops foreground polling,
    /// schedules future periodic wakes, flushes the widget snapshot, and holds a short grace
    /// window if Set Aside offline caching or a move is still finishing.
    func handleEnterBackground(services: AppServices) {
        services.enteredBackground()
        scheduleAllTasks()
        beginGraceFlush(services: services)
    }

    /// Cancels any active background-entry grace window when the user returns to the foreground.
    func handleBecameActive() {
        endGraceFlush()
    }

    // MARK: - Task Handlers

    private func handleAppRefresh(_ task: BGAppRefreshTask) {
        // Schedule the next wake immediately so the chain never breaks on expiration.
        scheduleAppRefresh()
        runBackgroundTask(task, kind: .appRefresh)
    }

    private func handleProcessing(_ task: BGProcessingTask) {
        scheduleProcessing()
        runBackgroundTask(task, kind: .processing)
    }

    private func runBackgroundTask(_ task: BGTask, kind: BackgroundSyncKind) {
        let handle = BackgroundTaskHandle(task)
        let syncTask = Task { @MainActor in
            Self.log.info("Starting background sync (\(kind.rawValue, privacy: .public))")
            let record = await AppServices.shared.performBackgroundSync(kind: kind)
            Self.log.info(
                "Finished background sync (\(kind.rawValue, privacy: .public)): outcome=\(record.outcome.rawValue, privacy: .public), accounts=\(record.accountsSynced, privacy: .public), notifications=\(record.notificationsPosted, privacy: .public)"
            )
            handle.complete(success: record.isTaskSuccess)
        }

        task.expirationHandler = {
            Self.log.warning("Background sync expired (\(kind.rawValue, privacy: .public))")
            syncTask.cancel()
            Task { @MainActor in
                // Allow cooperative cancellation a brief slice to flush partial results,
                // then guarantee setTaskCompleted(success: false) before iOS kills the process.
                try? await Task.sleep(for: .milliseconds(500))
                handle.complete(success: false)
            }
        }
    }

    // MARK: - Short background grace window

    private func beginGraceFlush(services: AppServices) {
        endGraceFlush()

        let taskID = UIApplication.shared.beginBackgroundTask(withName: "Heyday.BackgroundFlush") { [weak self] in
            Task { @MainActor in
                self?.endGraceFlush()
            }
        }
        guard taskID != .invalid else { return }
        graceTaskID = taskID

        graceWorkTask = Task { @MainActor [weak self] in
            defer { self?.endGraceFlush() }

            // Flush widget snapshot immediately before suspension.
            _ = await services.publishWidgetSnapshotNow()

            // If Set Aside offline caching or an in-flight move is finishing, give it up to 12 seconds.
            let deadline = ContinuousClock.now + .seconds(12)
            while services.hasPendingBackgroundWork && !Task.isCancelled && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(150))
            }
            if !Task.isCancelled {
                _ = await services.publishWidgetSnapshotNow()
            }
        }
    }

    private func endGraceFlush() {
        graceWorkTask?.cancel()
        graceWorkTask = nil
        if graceTaskID != .invalid {
            let id = graceTaskID
            graceTaskID = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }
}

/// Guarantees `BGTask.setTaskCompleted(success:)` is invoked at most once on the main actor.
@MainActor
private final class BackgroundTaskHandle {
    private var task: BGTask?

    init(_ task: BGTask) {
        self.task = task
    }

    func complete(success: Bool) {
        guard let task else { return }
        self.task = nil
        task.setTaskCompleted(success: success)
    }
}
#endif
