import Foundation
import Observation
import UIKit

/// One download shared by all editor windows. The attempt survives a process
/// restart so callbacks from the system can find the staged package.
@MainActor @Observable
final class RepairModelDownload {
    enum State: Equatable {
        case idle, downloading, preparing, installed, failed(String)
    }

    static let shared = RepairModelDownload()
    static let sessionIdentifier = "com.guilleme.Lumora.repair-model"
    static let totalBytes = InpaintingModelStore.files.reduce(0) { $0 + $1.size }
    private static let attemptKey = "repair-model-download-attempt"
    private static let downloads = URL.applicationSupportDirectory
        .appendingPathComponent("LumoraModels/Downloads", isDirectory: true)

    private(set) var state: State
    private(set) var downloadedBytes: Int64 = 0
    @ObservationIgnored private var attempt: UUID?
    @ObservationIgnored private var appIsActive = false
    @ObservationIgnored private var tasks: [Int: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var received: [Int: Int64] = [:]
    @ObservationIgnored private var backgroundCompletion: (() -> Void)?
    @ObservationIgnored private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.timeoutIntervalForResource = 2 * 60 * 60
        return URLSession(configuration: configuration, delegate: Delegate(owner: self), delegateQueue: .main)
    }()

    private init() {
        attempt = UserDefaults.standard.string(forKey: Self.attemptKey).flatMap(UUID.init(uuidString:))
        state = InpaintingModelStore.isInstalled ? .installed : attempt == nil ? .idle : .downloading
    }

    func setAppActive(_ active: Bool) {
        appIsActive = active
        guard active, let attempt else { return }
        Task { await reconnect(attempt) }
    }

    func start() {
        guard attempt == nil, !InpaintingModelStore.isInstalled else { return }
        let id = UUID()
        do {
            var directory = packageURL(id).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
        } catch {
            try? FileManager.default.removeItem(at: packageURL(id).deletingLastPathComponent())
            state = .failed(error.localizedDescription)
            return
        }
        attempt = id
        UserDefaults.standard.set(id.uuidString, forKey: Self.attemptKey)
        state = .downloading
        for index in InpaintingModelStore.files.indices { startFile(index, attempt: id) }
    }

    func cancel() {
        guard case .downloading = state else { return }
        clearAttempt(with: .idle)
    }

    func handleBackgroundEvents(_ completion: @escaping () -> Void) {
        backgroundCompletion = completion
        _ = session
    }

    private func reconnect(_ id: UUID) async {
        let activeTasks = await session.allTasks
        guard attempt == id else { return }
        if InpaintingModelStore.isInstalled {
            clearAttempt(with: .installed)
            return
        }
        guard case .downloading = state else { return }
        for task in activeTasks {
            guard let task = task as? URLSessionDownloadTask, let index = fileIndex(for: task) else { continue }
            tasks[index] = task
            received[index] = task.countOfBytesReceived
        }
        guard appIsActive else { return }
        for index in InpaintingModelStore.files.indices {
            if FileManager.default.fileExists(atPath: fileURL(index, attempt: id).path) {
                received[index] = InpaintingModelStore.files[index].size
            } else if tasks[index] == nil {
                startFile(index, attempt: id)
            }
        }
        updateProgress()
        prepareIfReady(id)
    }

    private func startFile(_ index: Int, attempt id: UUID) {
        let task = session.downloadTask(with: InpaintingModelStore.files[index].remoteURL)
        task.taskDescription = "\(id.uuidString)/\(index)"
        tasks[index] = task
        task.resume()
    }

    private func fileIndex(for task: URLSessionTask) -> Int? {
        guard let attempt, let description = task.taskDescription else { return nil }
        let parts = description.split(separator: "/")
        guard parts.count == 2, parts[0] == attempt.uuidString,
              let index = Int(parts[1]), InpaintingModelStore.files.indices.contains(index) else { return nil }
        return index
    }

    private func packageURL(_ id: UUID) -> URL {
        Self.downloads.appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent("LaMa.mlpackage", isDirectory: true)
    }

    private func fileURL(_ index: Int, attempt id: UUID) -> URL {
        packageURL(id).appendingPathComponent(InpaintingModelStore.files[index].path)
    }

    private func updateProgress() {
        guard case .downloading = state else { return }
        let bytes = received.reduce(Int64(0)) { result, entry in
            result + min(max(0, entry.value), InpaintingModelStore.files[entry.key].size)
        }
        if downloadedBytes != bytes { downloadedBytes = bytes }
    }

    private func save(_ location: URL, for task: URLSessionDownloadTask) {
        guard let attempt, let index = fileIndex(for: task) else { return }
        do {
            let file = InpaintingModelStore.files[index]
            let destination = fileURL(index, attempt: attempt)
            let manager = FileManager.default
            if !manager.fileExists(atPath: destination.path) {
                let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let response = task.response as? HTTPURLResponse,
                      (200..<300).contains(response.statusCode), size.map(Int64.init) == file.size else {
                    throw InpaintingError.invalidDownload
                }
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                // URLSession deletes its temporary file when this callback returns.
                try manager.moveItem(at: location, to: destination)
            }
            received[index] = file.size
            updateProgress()
            prepareIfReady(attempt)
        } catch {
            clearAttempt(with: .failed(error.localizedDescription))
        }
    }

    private func prepareIfReady(_ id: UUID) {
        guard appIsActive, case .downloading = state,
              InpaintingModelStore.files.indices.allSatisfy({
                  FileManager.default.fileExists(atPath: fileURL($0, attempt: id).path)
              }) else { return }
        state = .preparing
        let package = packageURL(id)
        Task {
            do {
                try await InpaintingModelStore.shared.install(from: package)
                clearAttempt(with: .installed)
            } catch {
                clearAttempt(with: .failed(error.localizedDescription))
            }
        }
    }

    private func clearAttempt(with newState: State) {
        guard let id = attempt else { return }
        attempt = nil
        UserDefaults.standard.removeObject(forKey: Self.attemptKey)
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        received.removeAll()
        downloadedBytes = 0
        try? FileManager.default.removeItem(at: packageURL(id).deletingLastPathComponent())
        state = newState
        // A cancellation can arrive before reconnect() has found the restored tasks.
        Task {
            for task in await session.allTasks where task.taskDescription?.hasPrefix(id.uuidString + "/") == true {
                task.cancel()
            }
        }
    }

    /// URLSession invokes this delegate on OperationQueue.main.
    @MainActor private final class Delegate: NSObject, @preconcurrency URLSessionDownloadDelegate {
        weak var owner: RepairModelDownload?

        init(owner: RepairModelDownload) { self.owner = owner }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            guard let owner, let index = owner.fileIndex(for: downloadTask) else { return }
            owner.received[index] = totalBytesWritten
            owner.updateProgress()
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            owner?.save(location, for: downloadTask)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let owner, let id = owner.attempt, let index = owner.fileIndex(for: task),
                  (owner.tasks[index]?.taskIdentifier ?? task.taskIdentifier) == task.taskIdentifier else { return }
            owner.tasks[index] = nil
            if let error, !FileManager.default.fileExists(atPath: owner.fileURL(index, attempt: id).path) {
                owner.clearAttempt(with: .failed(error.localizedDescription))
            }
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            let completion = owner?.backgroundCompletion
            owner?.backgroundCompletion = nil
            completion?()
        }
    }
}

@MainActor
final class RepairModelBackgroundDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == RepairModelDownload.sessionIdentifier else {
            completionHandler()
            return
        }
        RepairModelDownload.shared.handleBackgroundEvents(completionHandler)
    }
}
