import CoreML
import CryptoKit
import Foundation

enum InpaintingError: LocalizedError {
    case modelMissing, invalidDownload, invalidModel
    var errorDescription: String? {
        switch self {
        case .modelMissing: String(localized: "Download the offline repair model to reconstruct this area.")
        case .invalidDownload: String(localized: "The repair model download could not be verified. Please try again.")
        case .invalidModel: String(localized: "The repair model could not reconstruct this area.")
        }
    }
}

/// Only model files are downloaded. Photos and masks stay on the device.
actor InpaintingModelStore {
    static let shared = InpaintingModelStore()
    static var modelURL: URL {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["LUMORA_INPAINT_MODEL_PATH"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return URL.applicationSupportDirectory.appendingPathComponent("LumoraModels/LaMa-v1.mlmodelc", isDirectory: true)
    }
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: modelURL.path) }
    private var installation: Task<URL, Error>?

    func install() async throws -> URL {
        if Self.isInstalled { return Self.modelURL }
        if let installation { return try await installation.value }
        let task = Task { try await self.downloadAndCompile() }
        installation = task
        defer { installation = nil }
        return try await task.value
    }

    private func downloadAndCompile() async throws -> URL {
        let manager = FileManager.default
        let staging = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let package = staging.appendingPathComponent("LaMa.mlpackage", isDirectory: true)
        try manager.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        let revision = "5ed76e3799ab4cad31381750d29880c267477e18"
        let base = "https://huggingface.co/mlboydaisuke/LaMa-CoreML/resolve/\(revision)/LaMa.mlpackage/"
        let files = [
            ("Manifest.json", "c814fff3cedf827c044094545ef80b0280b6cb8dd0e5c0bcf69fd31921191e58"),
            ("Data/com.apple.CoreML/model.mlmodel", "06a100ef99e0fd16326a3a8c4a687d13f7b26f544ea906a75338932d8554f953"),
            ("Data/com.apple.CoreML/weights/weight.bin", "d0541f6044a94cd4982bfdac074fc1ccfe11d8f1f590c299d6b5071b501fc184")
        ]
        for (path, expected) in files {
            let (temporary, response) = try await URLSession.shared.download(from: URL(string: base + path)!)
            defer { try? manager.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw InpaintingError.invalidDownload }
            let handle = try FileHandle(forReadingFrom: temporary)
            defer { try? handle.close() }
            var hash = SHA256()
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
                throw InpaintingError.invalidDownload
            }
            let destination = package.appendingPathComponent(path)
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.moveItem(at: temporary, to: destination)
        }
        let compiled = try await MLModel.compileModel(at: package)
        defer { try? manager.removeItem(at: compiled) }
        let destination = Self.modelURL
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: compiled, to: destination)
        var excluded = destination
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        return destination
    }
}
