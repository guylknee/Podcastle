//
//  PodcastleApp.swift
//  Podcastle
//
//  Created by Emídio Cunha on 15/05/2025.
//
//  MIT License
//
//  Copyright (c) 2025 Emídio Cunha
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

import SwiftUI
import BackgroundTasks
import SwiftData
// Change as needed for your bundle IDs
public let kAppRefreshIdentifier = "com.mobyte.voicefeed.Refresh"
public let kBackgroundIdentifier = "com.mobyte.voicefeed.backgroundDownload"
// "Continue Playing" in the More menu: auto-advance to the next unplayed episode.
public let kContinuePlayingEnabledKey = "continuePlayingEnabled"
// Height of the collapsed player sheet: a thin strip, just enough to grab and drag up.
public let kCollapsedPlayerHeight = 24.0
@MainActor public var kScreenScale = 2.0

@main
struct PodcastleApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var accentColor: Color = .blue
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var subscriptions: Subscriptions?
    // Shared with Siri intents and background tasks, which run without any UI.
    @StateObject var downloadStatus = PodcastleServices.shared.downloadStatus
    @StateObject var player = PodcastleServices.shared.player
    @StateObject var file = PodcastleServices.shared.file
    @StateObject var imageCache = ImageCache()
    private var downloads: Downloads { PodcastleServices.shared.downloads }
     
    var body: some Scene {
        WindowGroup {
            if let subscriptions {
                MainView()
                    .modelContainer(subscriptions.modelContainer)
                    .environmentObject(subscriptions)
                    .environmentObject(downloads)
                    .environmentObject(downloadStatus)
                    .environmentObject(player)
                    .environmentObject(file)
                    .environmentObject(imageCache)
/*#if targetEnvironment
                    .frame(minWidth: 480, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity )
                    .windowStyle(.titleBar)
                    .windowResizability(.contentSize)
#endif*/

            }
            else {
                ProgressView()
                    .task {
                        do {
                            // A Siri intent or background task may already have done this setup.
                            self.subscriptions = try PodcastleServices.shared.sharedSubscriptions()
                            try await PodcastleServices.shared.start()
                        } catch {
                            print("Could not initialize: \(error)")
                        }
                    }
            }
        }
        .onChange(of: scenePhase) { oldScenePhase, newScenePhase in
            if newScenePhase == .active {
                kScreenScale = UIScreen.main.scale
                Task {
                    await subscriptions?.refresh()
                }
            } else if newScenePhase == .background {
                appDelegate.scheduleAppRefresh()
            }
        }
    }
}

// The app's long-lived objects, owned here rather than by PodcastleApp so Siri
// intents and background tasks on a cold launch use the same instances as the UI.
@MainActor
final class PodcastleServices {
    static let shared = PodcastleServices()
    private init() {}

    let downloadStatus = DownloadStatus()
    let downloads = Downloads()
    let player = PodcastPlayer()
    let file = PodcastFile()
    weak var appDelegate: AppDelegate?

    private var subscriptions: Subscriptions?
    private var startTask: Task<Subscriptions, Error>?

    // The single Subscriptions instance, so there's never a second ModelContainer.
    func sharedSubscriptions() throws -> Subscriptions {
        if let subscriptions { return subscriptions }
        let sub = try Subscriptions(modelContainer: ModelContainer(for: Directory.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: false)))
        subscriptions = sub
        return sub
    }

    // Full app setup. Runs once; every caller waits for that same run.
    @discardableResult
    func start() async throws -> Subscriptions {
        if let startTask { return try await startTask.value }
        let task = Task { () throws -> Subscriptions in
            let subscriptions = try sharedSubscriptions()
            await subscriptions.setup(downloads: downloads)
            appDelegate?.registerSubscriptions(subscriptions)
            await migrateIfNeeded(subscriptions)
            await downloads.setup(status: downloadStatus)
            player.setup(subscriptions: subscriptions, file: file, downloads: downloads)
            appDelegate?.registerDownloads(downloads)
            appDelegate?.registerPlayer(player)
            PodcastleShortcuts.updateAppShortcutParameters()
            updateSiriIndex()
            return subscriptions
        }
        startTask = task
        do {
            return try await task.value
        } catch {
            // Let a later caller try again rather than replaying this failure.
            startTask = nil
            throw error
        }
    }

    private func migrateIfNeeded(_ subscriptions: Subscriptions) async {
        let migration = Migration(modelContainer: subscriptions.modelContainer)
        await migration.setup(subscriptions: subscriptions)
        if await migration.needsMigration() {
            await migration.migrateJSON()
        }
    }
}

// Makes setTaskCompleted run once, whether the work or the expirationHandler gets there first.
private final class TaskCompletion {
    private let lock = NSLock()
    private var finished = false
    private let task: BGProcessingTask

    init(_ task: BGProcessingTask) {
        self.task = task
    }

    func complete(_ success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        task.setTaskCompleted(success: success)
    }
}

class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private var subscriptions:Subscriptions?
    private var downloads:Downloads?
    private var player:PodcastPlayer?
    // Background URLSession events that arrive before setup finishes are held here until it does.
    private var pendingBackgroundSessionCompletion: (identifier: String, handler: () -> Void)?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    )  -> Bool {
        UserDefaults.standard.register(defaults: [
            kContinuePlayingEnabledKey: true
        ])
        PodcastleServices.shared.appDelegate = self
        registerBackgroundTasks()
        scheduleAppRefresh()
        return true
    }

    // See PodcastleServices.sharedSubscriptions.
    func sharedSubscriptions() throws -> Subscriptions {
        try PodcastleServices.shared.sharedSubscriptions()
    }

    func registerSubscriptions(_ sub:Subscriptions) {
        subscriptions = sub
    }

    func registerPlayer(_ p: PodcastPlayer) {
        player = p
    }

    func registerDownloads(_ d:Downloads) {
        downloads = d
        if let pending = pendingBackgroundSessionCompletion {
            pendingBackgroundSessionCompletion = nil
            Task {
                await d.setBackgroundCompletionHandler(pending.handler)
            }
        }
    }

    // Called when a background URLSession has events, possibly before setup has called
    // registerDownloads(). Buffered rather than dropped: the completion handler must be
    // called after urlSessionDidFinishEvents, or iOS penalizes the app.
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == kBackgroundDownloadIdentifier else {
            completionHandler()
            return
        }
        guard let downloads else {
            pendingBackgroundSessionCompletion = (identifier, completionHandler)
            return
        }
        Task {
            await downloads.setBackgroundCompletionHandler(completionHandler)
        }
    }

    func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier:kBackgroundIdentifier, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let completion = TaskCompletion(processingTask)
            let work = Task {
                // Background launches show no window, so setup happens here.
                guard let subscriptions = try? await PodcastleServices.shared.start() else {
                    completion.complete(false)
                    return
                }
                await subscriptions.backgroundRefresh()
                completion.complete(true)
            }
            task.expirationHandler = {
                work.cancel()
                completion.complete(false)
            }
            self.scheduleAppRefresh()
        }
    }

    func scheduleAppRefresh() {
        let request = BGProcessingTaskRequest(identifier: kBackgroundIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = .now.addingTimeInterval(3600 * 4)
        
        do {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: kBackgroundIdentifier)
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("Couldn't schedule app refresh \(error.localizedDescription)")
        }
    }
}

