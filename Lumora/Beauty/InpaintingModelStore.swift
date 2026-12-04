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
    struct ModelFile: Sendable {
        let path: String
        let size: Int64
        let sha256: String

        var remoteURL: URL {
            InpaintingModelStore.remotePackage.appendingPathComponent(path)
        }
    }

    static let shared = InpaintingModelStore()
    private static let remotePackage = URL(string: "https://huggingface.co/mlboydaisuke/LaMa-CoreML/resolve/5ed76e3799ab4cad31381750d29880c267477e18/LaMa.mlpackage/")!
    static let files = [
        ModelFile(path: "Manifest.json", size: 617,
                  sha256: "c814fff3cedf827c044094545ef80b0280b6cb8dd0e5c0bcf69fd31921191e58"),
        ModelFile(path: "Data/com.apple.CoreML/model.mlmodel", size: 1_101_809,
                  sha256: "06a100ef99e0fd16326a3a8c4a687d13f7b26f544ea906a75338932d8554f953"),
        ModelFile(path: "Data/com.apple.CoreML/weights/weight.bin", size: 215_544_960,
                  sha256: "d0541f6044a94cd4982bfdac074fc1ccfe11d8f1f590c299d6b5071b501fc184")
    ]
    static var modelURL: URL {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["LUMORA_INPAINT_MODEL_PATH"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return URL.applicationSupportDirectory.appendingPathComponent("LumoraModels/LaMa-v1.mlmodelc", isDirectory: true)
    }
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: modelURL.path) }

    func install(from package: URL) async throws {
        guard !Self.isInstalled else { return }
        let manager = FileManager.default
        for file in Self.files {
            let handle = try FileHandle(forReadingFrom: package.appendingPathComponent(file.path))
            defer { try? handle.close() }
            var hash = SHA256()
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256 else {
                throw InpaintingError.invalidDownload
            }
        }
        var compiled = try await MLModel.compileModel(at: package)
        defer { try? manager.removeItem(at: compiled) }
        try Task.checkCancellation()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try compiled.setResourceValues(values)
        let destination = Self.modelURL
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: compiled, to: destination)
    }
}
