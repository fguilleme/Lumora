import SwiftUI

struct ManualHealingControls: View {
  let session: EditorSession
  var general = false
  @State private var confirmDelete = false
  @State private var selectedParameterID = "healing-size"
  private var hasSource: Bool {
    !general || !session.state.repairs.contains { $0.id == session.selectedHealingID && $0.usesInpainting }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Button(general ? "Smart Eraser" : "Correction", systemImage: general ? "eraser" : "bandage") {
          session.toggleHealing(general: general)
        }
          .buttonStyle(.bordered).tint(session.healingActive ? .mint : .secondary)
          .accessibilityAddTraits(session.healingActive ? .isSelected : [])
          .accessibilityIdentifier("manual-healing-toggle")
          .accessibilityValue(session.healingPreparing ? session.healingProgressTitle : String(localized: "Ready"))
        if session.healingPreparing { AnimatedLoadingMessage(session.healingProgressTitle, compact: true) }
        Spacer()
        if general {
          Button("Undo", systemImage: "arrow.uturn.backward", action: session.undoEraserEdit)
            .buttonStyle(.bordered)
            .disabled(!session.canUndoEraserEdit)
            .accessibilityLabel("Undo eraser correction")
            .accessibilityIdentifier("eraser-undo")
        }
        if session.healingActive {
          Button("Done") { session.closeHealing() }.buttonStyle(.bordered)
        }
      }
      if session.healingActive {
        Text(general ? (session.eraserObjectMode ? "Tap the object you want to remove."
                        : "Tap an object to remove it. Adjust the area or move the source if needed.")
             : "Tap an imperfection. Drag the target or source to adjust.")
          .font(.caption).foregroundStyle(.secondary)
        if let notice = session.healingNotice {
          Text(notice).font(.caption).foregroundStyle(.orange)
        }
        if let c = session.selectedHealing {
          if hasSource, let map = session.healingGeometry,
             !(0...1).contains(map.display(c.sourceCenter).x) || !(0...1).contains(map.display(c.sourceCenter).y) {
            Button("Bring source into view") {
              session.moveHealing(c.id, source: true, visible: .init(x: 0.5, y: 0.5))
            }
          }
          if hasSource && c.confidence < 0.45 {
            Text("Check the source: low confidence or manually moved.")
              .font(.caption).foregroundStyle(.orange)
          }
          if general || c.objectMask == nil {
            Toggle(isOn: Binding(get:{session.healingPaintZone},set:{session.endHealingStroke();session.healingPaintZone=$0})) {
              if session.healingPaintZone {
                Label("Finish editing area", systemImage: "checkmark")
              } else {
                Label("Edit correction area", systemImage: "pencil.tip.crop.circle")
              }
            }
              .toggleStyle(.button).accessibilityIdentifier("healing-zone-mode")
          }
          if session.healingPaintZone && (general || c.objectMask == nil) {
            Picker("Brush operation",selection:Binding(get:{session.healingEraseZone},set:{session.endHealingStroke();session.healingEraseZone=$0})) {
              Text("Add").tag(false);Text("Erase").tag(true)
            }.pickerStyle(.segmented)
            if c.objectMask != nil {
              Text("Paint over any remaining shadow or object detail with Add. Use Erase to protect part of the background.")
                .font(.caption).foregroundStyle(.secondary)
            } else {
              Text("Add paints more of this correction area; Erase removes part of it. Finish editing to move the target or source, or tap another imperfection.").font(.caption)
            }
          }
          LinearAdjustmentControl(parameters: parameters(c), selectedID: $selectedParameterID,
            onBegin: { parameter in
              if parameter.id != "healing-zone-size" { session.beginInteraction(parameter.title) }
            }, onChange: { parameter, value in set(parameter.id, value, correction: c) },
            onEnd: {
              if selectedParameterID != "healing-zone-size" { session.finishHealingInteraction() }
            }, onReset: { parameter in
              set(parameter.id, parameter.resetValue, correction: c)
              session.refreshGeneratedRepair()
            })
            .padding(.horizontal, -18)
          Button("Delete correction", systemImage: "trash", role: .destructive) {
            session.deleteHealing()
          }
        }
        if !session.healingCorrections.isEmpty {
          Button("Delete all corrections", role: .destructive) {
            if session.healingCorrections.count > 1 {
              confirmDelete = true
            } else {
              session.deleteHealing(all: true)
            }
          }
          .confirmationDialog(
            "Delete all corrections?", isPresented: $confirmDelete, titleVisibility: .visible
          ) {
            Button("Delete all corrections", role: .destructive) {
              session.deleteHealing(all: true)
            }
          }
        }
      }
    }.font(.caption).controlSize(.small)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("healing-controls")
      .accessibilityValue(String(session.healingCorrections.count))
      .onChange(of:session.selectedHealing?.id) { _, id in
        if id == nil || session.selectedHealing?.objectMask != nil { session.endHealingStroke(); session.healingPaintZone=false }
      }
  }
  private func parameters(_ correction: ManualBlemishCorrection) -> [LinearAdjustmentParameter] {
    let strength = LinearAdjustmentParameter(id: "healing-strength", title: String(localized: "Strength"),
      value: correction.strength, range: 0...100, step: 1, precision: 0, resetValue: 100)
    var appearance = [strength]
    if general {
      appearance.append(.init(id: "healing-exposure", title: String(localized: "Repair exposure"),
        value: correction.repairExposure ?? 0, range: -2.5...2.5, step: 0.05, precision: 2, unit: " EV", resetValue: 0))
    }
    if correction.objectMask != nil {
      guard session.healingPaintZone else { return appearance }
      return [.init(id: "healing-zone-size", title: String(localized: "Brush size"),
                    value: session.eraserBrushDiameter, range: 12...160, step: 1,
                    precision: 0, unit: " pt", resetValue: 44)] + appearance
    }
    var result: [LinearAdjustmentParameter] = []
    if session.healingPaintZone {
      result += [
        .init(id: "healing-zone-size", title: String(localized: "Brush size"),
          value: general ? session.eraserBrushDiameter : session.healingBrushRadius * 100,
          range: general ? 12...160 : 0.1...5, step: general ? 1 : 0.1, precision: general ? 0 : 1,
          unit: general ? " pt" : "", resetValue: general ? 44 : 0.6),
        .init(id: "healing-zone-feather", title: String(localized: "Feather"), value: correction.feather * 100, range: 15...90, step: 1, precision: 0, resetValue: 45)
      ]
    }
    result += [
      .init(id: "healing-size", title: String(localized: "Size"),
        value: general ? session.healingDiameter(correction) : correction.targetRadius * 100,
        range: general ? 12...max(160, session.healingDiameter(correction)) : 0.1...5,
        step: general ? 1 : 0.1, precision: general ? 0 : 1, unit: general ? " pt" : "",
        resetValue: general ? 44 : 0.8)
    ]
    return result + appearance
  }
  private func set(_ id: String, _ value: Double, correction: ManualBlemishCorrection) {
    switch id {
    case "healing-zone-size":
      if general { session.eraserBrushDiameter = value }
      else { session.healingBrushRadius = value / 100 }
    case "healing-zone-feather": session.changeHealing(correction.id) { $0.feather = value / 100 }
    case "healing-size":
      if general { session.resizeEraser(correction.id, diameter: value) }
      else { session.changeHealing(correction.id) { $0.resizeTarget(to: value / 100) } }
    case "healing-strength": session.changeHealing(correction.id) { $0.strength = value }
    case "healing-exposure": session.changeHealing(correction.id) { $0.repairExposure = value == 0 ? nil : value }
    default: break
    }
  }
}
