import CoreML
import Foundation

guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: swift inspect_coreml.swift /path/LaMa.mlmodelc")
}
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let config = MLModelConfiguration()
config.computeUnits = .all
let model = try MLModel(contentsOf: url, configuration: config)
let features = [("input", model.modelDescription.inputDescriptionsByName),
                ("output", model.modelDescription.outputDescriptionsByName)]
for (kind, entries) in features {
    for (name, value) in entries.sorted(by: { $0.key < $1.key }) {
        if let constraint = value.imageConstraint {
            print(kind, name, constraint.pixelsWide, constraint.pixelsHigh,
                  String(format: "%08x", constraint.pixelFormatType), constraint.sizeConstraint.type.rawValue)
        }
    }
}
let plan = try await MLComputePlan.load(contentsOf: url, configuration: config)
if case .program(let program) = plan.modelStructure {
    var counts: [String: Int] = [:]
    for operation in program.functions.values.flatMap({ $0.block.operations }) {
        if let usage = plan.deviceUsage(for: operation) {
            counts[String(describing: usage.preferred), default: 0] += 1
        }
    }
    print("Preferred-device operations", counts)
}
