// Ported verbatim from the earlier app (HandwritingCanvas.swift), Nov 7 2026; only the
// palette lookup changed. Keep the two in step.
import SwiftUI
import PencilKit

/// Public entry point. Wraps the underlying UIViewRepresentable in a SwiftUI
/// shim that REMOUNTS the canvas (via `.id` bump) the moment strokes
/// transition from non-empty → empty.
///
/// Why: on iPadOS 18, fully erasing strokes leaves PencilKit's drawing
/// gesture recognizer wedged in eraser-mode state — the next Pencil touch
/// falls through to the scroll gesture instead of inking. Setting
/// `canvas.tool` doesn't unstick it; toggling `isUserInteractionEnabled`
/// doesn't unstick it; tapping the picker tool doesn't reliably unstick it.
/// The only thing that reliably gives a working canvas back is creating a
/// brand-new PKCanvasView — i.e., re-running `makeUIView`. Bumping the
/// SwiftUI `.id` does exactly that without touching parent state (drawing,
/// auto-saver, tool picker), so the user sees a smooth blank canvas they
/// can immediately write on.
struct HandwritingCanvas: View {
    @Binding var drawing: PKDrawing
    @Binding var toolPicker: PKToolPicker
    var drawingPolicy: PKCanvasViewDrawingPolicy = .pencilOnly
    /// Faint ruled lines behind the ink.
    var ruled: Bool = false
    var resetToken: Int = 0
    /// Oct 16 2026 (feedback: the Agent pad scrolled whenever her wrist landed on it): only TWO fingers scroll; a resting
    /// wrist or palm (one touch) never moves the page. No bounce either.
    var twoFingerScroll: Bool = false

    @State private var remountToken: Int = 0
    @State private var wasEmpty: Bool = true

    var body: some View {
        HandwritingCanvasRep(
            drawing: $drawing,
            toolPicker: $toolPicker,
            ruled: ruled,
            drawingPolicy: drawingPolicy,
            resetToken: resetToken,
            twoFingerScroll: twoFingerScroll
        )
        .id("hwc-\(remountToken)")
        .onChange(of: drawing.strokes.isEmpty) { _, isEmpty in
            // Non-empty → empty: bump the id so SwiftUI tears down the
            // wedged canvas and creates a fresh one. iPadOS 26's PencilKit
            // wedges its drawing-gesture state after a full erase such
            // that subsequent Pencil touches fall through to scroll
            // instead of inking. Remount sidesteps that. (User-visible
            // Clear button on each capture sheet is the explicit escape
            // hatch when in-session erasing still gets stuck.)
            if isEmpty && !wasEmpty {
                remountToken &+= 1
            }
            wasEmpty = isEmpty
        }
    }
}

/// Thin UIKit → SwiftUI wrapper around PKCanvasView. Owns no state beyond the
/// drawing binding; the SwiftUI layer holds the PKDrawing and tool picker.
///
/// The tool-picker attachment is done by a subclass of PKCanvasView that
/// waits until it's actually in a window (`didMoveToWindow`) before asking
/// for the window's shared PKToolPicker and becoming first responder.
/// Doing this inline in `makeUIView` is unreliable when the canvas lives
/// inside a TabView — the view isn't in a window yet, so
/// `PKToolPicker.shared(for: window)` can't resolve and `becomeFirstResponder`
/// has nothing to focus on, leaving the Pencil input dead.
private struct HandwritingCanvasRep: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    @Binding var toolPicker: PKToolPicker       // retained for API compatibility with existing callers
    var ruled: Bool = false
    /// `.pencilOnly` for transcription-bound canvases (avoids stray finger
    /// marks), `.anyInput` for capture surfaces like the Scratchpad where
    /// you may not always have the Pencil handy.
    var drawingPolicy: PKCanvasViewDrawingPolicy = .pencilOnly
    /// Increment from the parent to force-reset the canvas: drops strokes,
    /// snaps tool back to pen, reclaims first responder, re-shows the picker.
    /// Programmatic `drawing = PKDrawing()` alone leaves the canvas in a
    /// half-bound state where Pencil input is silently swallowed (esp. after
    /// the user has been erasing). Bumping this token routes through the
    /// Coordinator so the kick happens on the actual UIKit instance.
    var resetToken: Int = 0
    var twoFingerScroll: Bool = false
    @Environment(\.palette) private var palette

    private var paperColor: UIColor { UIColor(palette.paper) }

    /// Rule colour. A light line on a dark ground reads fainter than a dark
    /// line on a light one at the same alpha, so dark themes get more.
    private var ruleColor: UIColor { UIColor(palette.text.opacity(palette.isDark ? 0.22 : 0.15)) }

    /// Ruled paper as a PATTERN on the canvas's own backgroundColor.
    ///
    /// Modelled on PaperCanvasView.ruledPattern, which has done this correctly
    /// in this app for months: the tile paints the paper AND the line, so the
    /// canvas keeps a single opaque background.
    ///
    /// Deliberately NOT the approach that broke the pen on Jul 24: inserting a
    /// ruled subview required backgroundColor = .clear + isOpaque = false, and
    /// changing PKCanvasView's compositing sits right next to the already
    /// fragile eraser-to-pen tool binding (see CanvasToolPickerObserver). The
    /// canvas stays OPAQUE here — no subviews, no transparency, nothing that
    /// touches how PencilKit composites or routes touches.
    private static func ruledTile(paper: UIColor, line: UIColor,
                                  spacing: CGFloat = 32) -> UIImage {
        let size = CGSize(width: 24, height: spacing)
        return UIGraphicsImageRenderer(size: size).image { _ in
            paper.setFill()
            UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()
            line.setStroke()
            let path = UIBezierPath()
            path.lineWidth = 1
            path.move(to: CGPoint(x: 0, y: size.height - 0.5))
            path.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
            path.stroke()
        }
    }

    private var canvasBackground: UIColor {
        guard ruled else { return paperColor }
        return UIColor(patternImage: Self.ruledTile(paper: paperColor, line: ruleColor))
    }

    func makeUIView(context: Context) -> HostedCanvasView {
        let canvas = HostedCanvasView()
        canvas.drawing = drawing
        canvas.drawingPolicy = drawingPolicy
        // Explicit default ink tool. Without an active tool PKCanvasView
        // silently swallows strokes — observed on iPadOS 18 inside a
        // TabView, where the inline tool-picker bootstrap races the view
        // being added to the window.
        canvas.tool = PKInkingTool(.pen, color: .black, width: 3)
        canvas.backgroundColor = canvasBackground
        canvas.isUserInteractionEnabled = true
        canvas.alwaysBounceVertical = true
        canvas.alwaysBounceHorizontal = false
        canvas.isScrollEnabled = true
        canvas.isDirectionalLockEnabled = true
        canvas.showsHorizontalScrollIndicator = false
        canvas.contentSize = CGSize(width: 1024, height: 4000)
        if twoFingerScroll {
            // Oct 16 2026: a resting palm is several touches, so even two-finger scroll moved it. The Agent pad
            // does not scroll at all (its 170pt is the whole page; Feedback: "the size is right").
            canvas.isScrollEnabled = false
            canvas.panGestureRecognizer.isEnabled = false
            canvas.alwaysBounceVertical = false
            canvas.bounces = false
        }
        canvas.delegate = context.coordinator
        // Hand the canvas its tool picker. PKToolPicker() is the current
        // recommended API; shared(for:) was deprecated in iOS 14 and can
        // return a picker that doesn't bind strokes on iPadOS 18.
        canvas.attachedToolPicker = toolPicker
        return canvas
    }

    func updateUIView(_ uiView: HostedCanvasView, context: Context) {
        if uiView.drawing != drawing {
            uiView.drawing = drawing
        }
        if uiView.drawingPolicy != drawingPolicy {
            uiView.drawingPolicy = drawingPolicy
        }
        uiView.backgroundColor = canvasBackground

        // Reset-token bump = parent demanded a hard kick. Snap to a working
        // pen, drop any erased-tool state, reclaim first responder, and
        // re-show the picker bound to this canvas.
        if context.coordinator.lastResetToken != resetToken {
            context.coordinator.lastResetToken = resetToken
            uiView.tool = PKInkingTool(.pen, color: .black, width: 3)
            if !uiView.isFirstResponder { uiView.becomeFirstResponder() }
            uiView.attachedToolPicker?.setVisible(true, forFirstResponder: uiView)
        }

        // Keep contentSize width clamped to the view's width so the canvas
        // never scrolls horizontally — only vertically as the drawing grows.
        let width = uiView.bounds.width
        if width > 0 && uiView.contentSize.width != width {
            uiView.contentSize.width = width
        }
        let minHeight = max(uiView.bounds.height * 2, 2000)
        if uiView.contentSize.height < minHeight {
            uiView.contentSize.height = minHeight
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    class Coordinator: NSObject, PKCanvasViewDelegate {
        var parent: HandwritingCanvasRep
        var lastResetToken: Int = 0
        init(_ parent: HandwritingCanvasRep) {
            self.parent = parent
            self.lastResetToken = parent.resetToken
        }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            parent.drawing = canvasView.drawing

            // Strokes just hit zero. On iPadOS 26 / PencilKit, fully erasing
            // the canvas leaves the drawing gesture recognizer wedged —
            // the next Pencil touch falls through to scroll instead of
            // inking, the canvas appears to "pan." User-discovered manual
            // workaround: tap undo+redo on the tool palette, which jolts
            // PencilKit's internal stroke state and unsticks the gesture.
            // Replicate that cycle programmatically here. Dispatch async
            // so PencilKit finishes its current eraser gesture before we
            // hit the undo manager.
            if canvasView.drawing.strokes.isEmpty {
                DispatchQueue.main.async { [weak canvasView] in
                    guard let cv = canvasView else { return }
                    cv.undoManager?.undo()
                    cv.undoManager?.redo()
                    cv.tool = PKInkingTool(.pen, color: .black, width: 3)
                    if !cv.isFirstResponder { cv.becomeFirstResponder() }
                    if let host = cv as? HostedCanvasView {
                        host.attachedToolPicker?.setVisible(true, forFirstResponder: host)
                    }
                }
            }

            // Auto-expand the paper as the user draws near the bottom edge.
            // Keeps continuous-canvas surfaces (Scratchpad) free of dead-ends.
            let drawBottom = canvasView.drawing.bounds.maxY
            let slack: CGFloat = 600
            if drawBottom + slack > canvasView.contentSize.height {
                canvasView.contentSize.height = drawBottom + slack * 2
            }
        }
    }
}

/// PKCanvasView subclass that wires up the caller-provided PKToolPicker and
/// grabs first-responder status the moment it's actually in a window —
/// essential inside a TabView, where `makeUIView` runs before the view is
/// in the window hierarchy and the inline attach silently no-ops.
///
/// Also reclaims first-responder + picker visibility whenever the tool
/// changes (PKToolPicker can lose its binding after eraser→pen swaps,
/// leaving the canvas unable to draw despite the picker still showing
/// a writing tool).
final class HostedCanvasView: PKCanvasView {
    var attachedToolPicker: PKToolPicker?
    private var toolObserver: CanvasToolPickerObserver?

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, let picker = attachedToolPicker else { return }
        picker.setVisible(true, forFirstResponder: self)
        picker.addObserver(self)

        // Dedicated observer that copies the picker's selected tool back
        // onto the canvas on every tool-change event. PKToolPicker's own
        // default routing silently drops the binding after eraser→pen
        // swaps on iPadOS 18, leaving the canvas with the eraser still
        // active even though the picker UI shows pen — Pencil touches
        // then fall through to the scroll gesture instead of inking.
        // Per the iOS-app skill: this MUST be a separate NSObject, not
        // a method override on PKCanvasView (which crashes at runtime).
        if toolObserver == nil {
            let obs = CanvasToolPickerObserver()
            obs.canvas = self
            picker.addObserver(obs)
            toolObserver = obs
        }

        DispatchQueue.main.async { [weak self] in
            self?.becomeFirstResponder()
        }
    }

    /// Tapping the canvas itself reclaims first responder. PKCanvasView's
    /// default touch handling normally does this for stroke input, but
    /// after a tool-picker interaction or background dismissal we sometimes
    /// see touches arrive without the canvas being first responder, which
    /// silently swallows the stroke.
    ///
    /// Also: if the canvas is empty and the active tool is the eraser
    /// (typical state right after the user erased every stroke), snap
    /// back to a pen here. Doing this in `canvasViewDrawingDidChange`
    /// races with PencilKit finishing its eraser gesture and gets stomped;
    /// touchesBegan runs after that gesture and just before the new
    /// stroke is dispatched, so the override sticks.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !isFirstResponder { becomeFirstResponder() }
        if drawing.strokes.isEmpty, !(tool is PKInkingTool) {
            tool = PKInkingTool(.pen, color: .black, width: 3)
        }
        super.touchesBegan(touches, with: event)
    }
}

/// Standalone observer that mirrors the picker's selected tool onto its
/// bound canvas. See `HostedCanvasView.didMoveToWindow` for context.
final class CanvasToolPickerObserver: NSObject, PKToolPickerObserver {
    weak var canvas: HostedCanvasView?

    func toolPickerSelectedToolDidChange(_ toolPicker: PKToolPicker) {
        guard let canvas = canvas else { return }
        canvas.tool = toolPicker.selectedTool
        if !canvas.isFirstResponder { canvas.becomeFirstResponder() }
    }
}

