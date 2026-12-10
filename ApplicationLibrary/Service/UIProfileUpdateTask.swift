import BackgroundTasks
import Foundation
import Library
#if canImport(UIKit)
    import UIKit
#endif

#if os(iOS) || os(tvOS)
    public class UIProfileUpdateTask: BGAppRefreshTask {
        private static let taskSchedulerPermittedIdentifier = AppConfiguration.backgroundTaskID

        private static var registered = false
        public static func configure() throws {
            if !registered {
                let success = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskSchedulerPermittedIdentifier, using: nil) { task in
                    NSLog("profile update task started")
                    Task {
                        await UIProfileUpdateTask.getAndUpdateProfiles(task)
                    }
                }
                if !success {
                    throw NSError(domain: "UIProfileUpdateTask", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Register task failed")])
                }
                registered = true
            }
            Task {
                BGTaskScheduler.shared.cancelAllTaskRequests()
                let profiles = (try? await ProfileManager.listAutoUpdateEnabled()) ?? []
                let earliestDate = await calculateEarliestBeginDate(profiles: profiles)
                if let earliestDate {
                    try? scheduleUpdate(earliestDate)
                }
            }
            Task {
                if await UIApplication.shared.backgroundRefreshStatus != .available {
                    await updateOnce()
                }
            }
        }

        private nonisolated static func calculateEarliestBeginDate(profiles: [Profile]) async -> Date? {
            var earliest: Date?
            if !profiles.isEmpty {
                earliest = ProfileUpdateTask.calculateEarliestBeginDate(profiles)
            }
            if await SharedPreferences.subscriptionAutoUpdate.get() {
                let hours = max(1, min(168, await SharedPreferences.subscriptionUpdateHours.get()))
                let lastUpdated = await SharedPreferences.subscriptionUpdatedAt.get()
                let nextSubDate: Date
                if lastUpdated > 0 {
                    nextSubDate = max(Date.now, Date(timeIntervalSince1970: TimeInterval(lastUpdated + Int64(hours) * 3600)))
                } else {
                    nextSubDate = Date.now.addingTimeInterval(TimeInterval(hours) * 3600)
                }
                if let current = earliest {
                    earliest = min(current, nextSubDate)
                } else {
                    earliest = nextSubDate
                }
            }
            return earliest
        }

        private nonisolated static func updateOnce() async {
            NSLog("update profiles at start since background refresh unavailable")
            await ProfileManager.refreshSubscriptionIfNeeded()
            let profiles: [Profile]
            do {
                profiles = try await ProfileManager.listAutoUpdateEnabled()
            } catch {
                return
            }
            if profiles.isEmpty {
                return
            }
            _ = await ProfileUpdateTask.updateProfiles(profiles)
        }

        private nonisolated static func getAndUpdateProfiles(_ task: BGTask) async {
            await ProfileManager.refreshSubscriptionIfNeeded()
            let profiles = (try? await ProfileManager.listAutoUpdateEnabled()) ?? []
            let success = profiles.isEmpty ? true : await ProfileUpdateTask.updateProfiles(profiles)
            let nextDate = await calculateEarliestBeginDate(profiles: profiles)
            if let nextDate {
                try? scheduleUpdate(nextDate)
            }
            task.setTaskCompleted(success: success)
            task.expirationHandler = {
                try? scheduleUpdate(nil)
            }
        }

        private static func scheduleUpdate(_ earliestBeginDate: Date?) throws {
            let request = BGAppRefreshTaskRequest(identifier: taskSchedulerPermittedIdentifier)
            request.earliestBeginDate = earliestBeginDate
            try BGTaskScheduler.shared.submit(request)
        }
    }
#endif
