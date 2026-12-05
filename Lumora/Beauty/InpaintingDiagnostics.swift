import CoreImage
import Foundation
#if DEBUG
import Darwin
import Dispatch
#endif

/// A per-request recorder. Release builds have no creation or export entry point.
final class InpaintingDiagnostics: @unchecked Sendable {
    #if DEBUG
    private struct Report: Codable {
        var milliseconds: [String: Double] = [:]
        var measurements: [String: Double] = [:]
        var details: [String: String] = [:]
        var initialFootprintBytes: UInt64 = 0
        var sampledPeakFootprintBytes: UInt64 = 0
    }

    let directory: URL
    private let start = ContinuousClock.now
    private let lock = NSLock()
    private var report = Report()
    private let sampler: DispatchSourceTimer

    init?() {
        directory = URL.temporaryDirectory.appendingPathComponent("Lumora-Inpainting-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
        else { return nil }
        let initial = Self.footprint()
        report.initialFootprintBytes = initial
        report.sampledPeakFootprintBytes = initial
        sampler = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        sampler.setEventHandler { [weak self] in self?.sampleMemory() }
        sampler.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(4))
        sampler.resume()
    }

    deinit { sampler.cancel() }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private func sampleMemory() {
        let bytes = Self.footprint()
        lock.withLock { report.sampledPeakFootprintBytes = max(report.sampledPeakFootprintBytes, bytes) }
    }

    func finish() -> URL? {
        sampler.cancel()
        phase("totalIncludingDiagnostics", since: start)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(lock.withLock({ report })),
              (try? data.write(to: directory.appendingPathComponent("metrics.json"), options: .atomic)) != nil
        else { return nil }
        return directory
    }
    #else
    private init() {}
    #endif

    func phase(_ name: String, since start: ContinuousClock.Instant) {
        #if DEBUG
        let time = start.duration(to: .now).components
        lock.withLock { report.milliseconds[name] = Double(time.seconds) * 1000 + Double(time.attoseconds) / 1e15 }
        #endif
    }

    func measure(_ name: String, _ value: Double) {
        #if DEBUG
        if value.isFinite { lock.withLock { report.measurements[name] = value } }
        #endif
    }

    func detail(_ name: String, _ value: String) {
        #if DEBUG
        lock.withLock { report.details[name] = value }
        #endif
    }

    func image(_ name: String, _ image: CIImage, context: CIContext, mask: Bool = false) {
        #if DEBUG
        let space = CGColorSpace(name: mask ? CGColorSpace.linearGray : CGColorSpace.sRGB)!
        do {
            try context.writePNGRepresentation(of: image, to: directory.appendingPathComponent(name + ".png"),
                                               format: mask ? .L8 : .RGBA8, colorSpace: space)
        } catch { detail("export.\(name)", error.localizedDescription) }
        #endif
    }
}
