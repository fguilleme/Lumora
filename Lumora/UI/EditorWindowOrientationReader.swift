import SwiftUI

/// A keyboard changes the editor's available height, not the orientation of its
/// window. Read the actual window so portrait editing never becomes two columns
/// just because a keyboard, input accessory or sheet reduces the content area.
struct EditorWindowOrientationReader: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> OrientationView {
        let view = OrientationView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }
    func updateUIView(_ uiView: OrientationView, context: Context) {
        uiView.onChange = onChange
        uiView.reportOrientation()
    }

    final class OrientationView: UIView {
        var onChange: ((Bool) -> Void)?
        private var lastLandscape: Bool?
        override func didMoveToWindow() { super.didMoveToWindow(); reportOrientation() }
        override func layoutSubviews() { super.layoutSubviews(); reportOrientation() }

        func reportOrientation() {
            guard let size = window?.bounds.size, size.width.isFinite, size.height.isFinite,
                  size.width > 0, size.height > 0 else { return }
            let landscape = size.width > size.height
            guard landscape != lastLandscape else { return }
            lastLandscape = landscape
            // Avoid changing SwiftUI state during its layout pass.
            Task { @MainActor [weak self] in self?.onChange?(landscape) }
        }
    }
}
