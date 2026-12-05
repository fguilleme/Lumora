import Foundation
import Observation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

@MainActor @Observable
final class AIImageController {
    var prompt = ""
    private(set) var isBusy = false
    private(set) var stage = "Preparing AI image…"
    private(set) var customRequestStartedAt: Date?
    private(set) var result: CGImage?
    private(set) var reference: CGImage?
    private(set) var resultURL: URL?
    private(set) var resultParameters: AIImageParameters?
    private(set) var sourceURL: URL?
    private(set) var sourceState: EditState?
    var error: String?
    var notice: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var directory: URL?

    func start(_ request: ExportRequest, prompt: String, engine: RenderEngine, configuration: AIConfiguration) {
        guard !isBusy else { return }
        guard !prompt.isEmpty, prompt.count <= 32_000 else { error = AIImageError.invalidPrompt.localizedDescription; return }
        let key: String
        do {
            _ = try configuration.endpoint
            let stored = try AIKeyStore.read(configuration.provider) ?? ""
            guard configuration.provider == .custom || !stored.isEmpty else { throw AIImageError.missingKey }
            key = stored
        } catch { self.error = error.localizedDescription; return }
        discard()
        sourceURL = request.sourceURL; sourceState = request.state
        isBusy = true; stage = "Preparing AI image…"; error = nil; notice = nil
        generation += 1
        let token = generation
        let root = URL.temporaryDirectory.appendingPathComponent("LumoraAI-\(UUID().uuidString)", isDirectory: true)
        directory = root
        task = Task {
            defer {
                if token == generation { isBusy = false; customRequestStartedAt = nil; task = nil }
                // Every export and pending result lives in its own temporary directory.
                if token != generation || resultURL == nil { try? FileManager.default.removeItem(at: root) }
            }
            do {
                let photo = try await engine.export(request: request,
                    settings: ExportSettings(format: .jpeg, quality: 0.95, maximumDimension: 2048,
                                             colorSpace: .sRGB, includeMetadata: false, removeLocation: true), directory: root)
                try Task.checkCancellation()
                guard token == generation else { return }
                let reference = try await Task.detached {
                    try Self.image(at: photo.url)
                }.value
                let input = try AIImageInput.withoutMetadata(Data(contentsOf: photo.url))
                switch configuration.provider {
                case .openAI: stage = "Editing image…"
                case .fal: stage = "Waiting for fal.ai…"
                case .custom:
                    stage = "Waiting for custom server…"
                    customRequestStartedAt = .now
                }
                let data = try await AIImageClient().edit(image: input, prompt: prompt, configuration: configuration, key: key) { message in
                    Task { @MainActor in
                        if token == self.generation { self.stage = message }
                    }
                }
                try Task.checkCancellation()
                customRequestStartedAt = nil
                let destination = root.appendingPathComponent("Lumora-AI.png")
                let output = try await Task.detached {
                    try data.write(to: destination, options: .atomic)
                    return try Self.image(at: destination)
                }.value
                try Task.checkCancellation()
                guard token == generation else { return }
                resultParameters = AIImageParameters(prompt: prompt, configuration: configuration)
                self.reference = reference; result = output; resultURL = destination
            } catch is CancellationError {} catch {
                if token == generation { self.error = error.localizedDescription }
            }
        }
    }

    func cancel() {
        guard isBusy else { return }
        generation += 1; task?.cancel(); task = nil; isBusy = false; customRequestStartedAt = nil
        notice = String(localized: "Cancelled on this device. A request already sent to the provider may still be processed and charged.")
    }

    func discard() {
        result = nil; reference = nil; resultURL = nil; resultParameters = nil
        sourceURL = nil; sourceState = nil
        if !isBusy, let directory { try? FileManager.default.removeItem(at: directory); self.directory = nil }
    }

    func documentChanged() { cancel(); discard(); notice = nil }

    nonisolated private static func image(at url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 8192, height <= 8192,
              width * height <= 20_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { throw AIImageError.invalidImage }
        return image
    }
}
