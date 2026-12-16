import SwiftUI
import PencilKit

// Ported from the earlier app (AgentSessionsView.swift InlineHandwritePanel), Nov 7 2026. Changes: the reader
// (HandwritingReader instead of AITranscriber, Vision-only on other people's servers) and haptics. Keep in step.

/// Hover the Pencil over the agent message box → write here (Oct 7 2026,
/// Feedback: "hover over a text box … it turns into a handwriting panel, and I
/// can just handwrite"). Oct 16 2026: read live on 0.8 s pauses; Send / Edit finish. The ink is read by
/// the Mini's AI transcription — far better than Scribble for her hand — and
/// the text lands in the message box for review.
struct InlineHandwritePanel: View {
    var accent: Color
    var secondary: Color
    var onText: (String) -> Void
    /// Send the ink itself as a picture (sketches, arrows) instead of text.
    var onInkImage: (UIImage) -> Void = { _ in }
    /// Oct 16 2026: send straight from the panel (the reading goes into the message and it sends).
    var onSend: ((String) -> Void)? = nil
    var onCancel: () -> Void
    /// the home server reads with the Mini's AI; anyone else's with Apple's on-device reader (HandwritingReader).
    var useMini: Bool = true

    // Oct 16 2026 (feedback: the 2 s wait "feels like it's slowing me down... I can't even hit send"): the ink is read
    // in the background on every short pause (0.8 s) and the reading shows live above the pad. Nothing closes or
    // sends on a pause any more; she taps Send (or Edit to review it in the box). Revert: .bak-20261016-livewrite.
    @State private var drawing = PKDrawing()
    @State private var toolPicker = PKToolPicker()
    @State private var reading = false          // a background read is in flight
    @State private var sending = false          // Send / Edit pressed, waiting for the final read
    @State private var failed = false
    @State private var liveText = ""
    @State private var liveSig = ""            // which ink `liveText` belongs to
    @State private var idleTask: Task<Void, Never>?
    // Oct 16 2026 (feedback: "see what I was writing appear right away"): Apple's on-device text recognition (Vision)
    // reads the ink a quarter second after each stroke for an instant, rougher preview; the AI read replaces it.
    @State private var quickText = ""
    @State private var quickSig = ""
    @State private var quickTask: Task<Void, Never>?
    @State private var quickSeq = 0
    @State private var liveStart: CFTimeInterval = 0

    private static func sig(_ d: PKDrawing) -> String {
        let b = d.strokes.isEmpty ? .zero : d.bounds
        return "\(d.strokes.count)|\(Int(b.minX))|\(Int(b.maxX))|\(Int(b.maxY))|\(d.strokes.last?.path.count ?? 0)"
    }
    private var upToDate: Bool { !liveText.isEmpty && liveSig == Self.sig(drawing) }

    /// The on-device guess's words beyond what the AI reading already covers (by word count; rough on purpose).
    static func tail(of quick: String, after ai: String) -> String {
        let q = quick.split(whereSeparator: \.isWhitespace)
        let n = ai.split(whereSeparator: \.isWhitespace).count
        return q.count > n ? q[n...].joined(separator: " ") : ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "pencil.tip").foregroundStyle(accent)
                Text(failed ? "Couldn't read that. Write a little more or try again."
                     : drawing.strokes.isEmpty ? "Write here" : "Reads as you write")
                    .font(.footnote).foregroundStyle(failed ? .red : secondary)
                Spacer()
                Button("Cancel", action: onCancel)
                    .font(.footnote.weight(.semibold))
                    .disabled(sending)
                Button {
                    idleTask?.cancel()
                    if let img = DrawingRenderer.renderForOCR(drawing) { onInkImage(img) }
                } label: {
                    Image(systemName: "photo")
                }
                .accessibilityLabel("Attach as Image")
                .disabled(drawing.strokes.isEmpty || sending)
                Button("Edit") { Task { await finish(send: false) } }
                    .font(.footnote.weight(.semibold))
                    .disabled(drawing.strokes.isEmpty || sending)
                    .accessibilityLabel("Put the text in the message box to edit")
                Button {
                    Task { await finish(send: onSend != nil) }
                } label: {
                    if sending { ProgressView().controlSize(.small) }
                    else { Label("Send", systemImage: "arrow.up").font(.footnote.weight(.bold)) }
                }
                .buttonStyle(.borderedProminent).tint(accent).controlSize(.small)
                .disabled(drawing.strokes.isEmpty || sending)
            }
            // the live reading, updating as she writes. Oct 16 2026 (feedback: the preview changing is the annoying part):
            // the instant on-device guess shows ONLY until the first AI reading lands; after that the line is AI text
            // only and just grows. No "Reading…" swap: a small dot shows a read is in progress, the text stays still.
            if !drawing.strokes.isEmpty {
                // AI text stays solid and never changes under her; the words written since the last AI read come from
                // the on-device preview as a faded tail (Oct 16 2026: Vision "stops after my first pause").
                let tail = upToDate ? "" : Self.tail(of: quickText, after: liveText)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Circle().fill(accent).frame(width: 6, height: 6)
                        .opacity(reading ? 1 : 0)
                        .animation(.easeInOut(duration: 0.2), value: reading)
                    (Text(liveText).foregroundStyle(Color.primary.opacity(0.95))
                     + Text(liveText.isEmpty || tail.isEmpty ? tail : " " + tail).foregroundStyle(Color.primary.opacity(0.45)))
                        .font(.callout)
                        .lineLimit(5)
                        .truncationMode(.head)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 4)
            }
            HandwritingCanvas(drawing: $drawing, toolPicker: $toolPicker, ruled: true, twoFingerScroll: true)
                .frame(height: 170)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(accent.opacity(0.35), lineWidth: 1))
        }
        .padding(8)
        .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onChange(of: drawing) { _, d in
            failed = false
            idleTask?.cancel()
            guard !d.strokes.isEmpty else { liveText = ""; liveSig = ""; quickText = ""; quickSig = ""; return }
            quickTask?.cancel()
            quickTask = Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
                let s = Self.sig(d)
                guard let img = DrawingRenderer.renderForOCR(d),
                      let t = await VisionTranscriber.transcribe(image: img), !Task.isCancelled else { return }
                // always show the newest instant read, even if she has kept writing (it catches up on the next stroke)
                quickSeq += 1
                quickText = t.replacingOccurrences(of: "\n", with: " "); quickSig = s
            }
            idleTask = Task {
                // Oct 16 2026 ("don't send until I stop writing"): the AI read waits for a real stop
                // (1.5 s with no ink), not every short pause; Apple's on-device preview covers the words meanwhile.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                await readLive()
            }
        }
        .onDisappear { idleTask?.cancel(); quickTask?.cancel() }
    }

    /// Background read of the whole page so far; never closes or sends anything.
    @discardableResult
    private func readLive() async -> Bool {
        let snap = drawing
        let s = Self.sig(snap)
        let myStart = CACurrentMediaTime()
        guard !snap.strokes.isEmpty, let img = DrawingRenderer.renderForOCR(snap) else { return false }
        reading = true
        defer { reading = false }
        if let text = await HandwritingReader.read(img, useMini: useMini),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Oct 16 2026: always show it unless a read that STARTED later already landed (she keeps writing, so
            // "ink unchanged" was never true and the line stayed blank). `upToDate` still says if it covers all ink.
            if myStart >= liveStart { liveText = text; liveSig = s; liveStart = myStart }
            return true
        }
        if Self.sig(drawing) == s { failed = true }
        return false
    }

    /// Send (or Edit): use the live reading if it covers all the ink, else read once more first.
    private func finish(send: Bool) async {
        idleTask?.cancel()
        sending = true
        defer { sending = false }
        if !upToDate {
            // wait out a read already in flight, then read the final ink if still needed
            while reading { try? await Task.sleep(nanoseconds: 100_000_000) }
            if !upToDate { _ = await readLive() }
        }
        guard upToDate else { failed = true; UINotificationFeedbackGenerator().notificationOccurred(.warning); return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        // the FINISHED ink is filed once as a handwriting sample, in the background (never delays the send)
        if useMini, let img = DrawingRenderer.renderForOCR(drawing) {
            let t = liveText
            Task.detached { await HandwritingReader.archiveSample(img, text: t) }   // filed, not re-read
        }
        if send, let onSend {
            let text = liveText
            // clear the pad for the next message (the panel stays open)
            drawing = PKDrawing(); liveText = ""; liveSig = ""; quickText = ""; quickSig = ""; liveStart = 0
            onSend(text)
        } else { onText(liveText) }
    }
}
