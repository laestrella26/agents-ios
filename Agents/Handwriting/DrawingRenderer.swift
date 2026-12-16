// Ported from the earlier app (Shared/DrawingRenderer.swift), Nov 7 2026.
import UIKit
import PencilKit

/// Renders a PKDrawing to a UIImage that's always suitable for OCR: dark ink
/// on an opaque white background, regardless of the app's current dark/light
/// appearance. Uses `UITraitCollection.performAsCurrent` so PencilKit renders
/// strokes with light-mode (dark-ink) colors even when the app is in dark mode.
enum DrawingRenderer {
    static func renderForOCR(_ drawing: PKDrawing) -> UIImage? {
        guard !drawing.strokes.isEmpty else { return nil }
        let bounds = drawing.bounds.insetBy(dx: -40, dy: -40)
        guard bounds.width > 0, bounds.height > 0 else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)

        let lightTraits = UITraitCollection(userInterfaceStyle: .light)

        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: bounds.size))

            // Render the drawing under light-mode traits so PencilKit emits
            // dark ink even if the app is currently in dark mode.
            lightTraits.performAsCurrent {
                let strokes = drawing.image(from: bounds, scale: 2.0)
                strokes.draw(in: CGRect(origin: .zero, size: bounds.size))
            }
        }
    }
}
