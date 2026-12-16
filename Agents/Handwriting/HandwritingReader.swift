import SwiftUI

// Reads handwriting for the hover-to-write pad (Nov 7 2026, feedback: "hover to write just like the earlier app").
// the home server: the Mini's AI reader (/api/transcribe-handwriting on the dashboard, the same one the earlier app uses,
// far better than Apple's for her hand). Any other server (another user's): Apple's on-device Vision reader only, so his
// writing never leaves his phone for the home server.
enum HandwritingReader {
    static let dashboard = Home.dashboard

    static func read(_ image: UIImage, useMini: Bool) async -> String? {
        if useMini, let t = await mini(image, archive: false) { return t }
        return await VisionTranscriber.transcribe(image: image)?.replacingOccurrences(of: "\n", with: " ")
    }

    private static func mini(_ image: UIImage, archive: Bool) async -> String? {
        guard let png = image.pngData(), let url = URL(string: "\(dashboard)/api/transcribe-handwriting") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["imageBase64": png.base64EncodedString(), "archive": archive])
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = j["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// File the finished ink with its reading as a handwriting sample (the earlier app does the same), no second model call.
    static func archiveSample(_ image: UIImage, text: String) async {
        guard let png = image.pngData(), let url = URL(string: "\(dashboard)/api/transcribe-handwriting") else { return }
        var req = URLRequest(url: url); req.httpMethod = "POST"; req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["imageBase64": png.base64EncodedString(), "archiveText": text])
        _ = try? await URLSession.shared.data(for: req)
    }
}

/// Apple Pencil HOVERING over a view (zOffset > 0; a trackpad pointer doesn't count). The recognizer sits on the
/// window so it sees the hover even over the text field on top; it only fires inside this view's own frame.
struct PencilHoverDetector: UIViewRepresentable {
    var onHover: () -> Void

    func makeUIView(context: Context) -> HoverHost { let v = HoverHost(); v.onHover = onHover; return v }
    func updateUIView(_ v: HoverHost, context: Context) { v.onHover = onHover }

    final class HoverHost: UIView {
        var onHover: (() -> Void)?
        private var rec: UIHoverGestureRecognizer?
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false; backgroundColor = .clear }
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let r = rec { r.view?.removeGestureRecognizer(r); rec = nil }
            guard let w = window else { return }
            let r = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
            r.cancelsTouchesInView = false
            w.addGestureRecognizer(r)
            rec = r
        }

        @objc private func hovered(_ g: UIHoverGestureRecognizer) {
            guard g.state == .began || g.state == .changed, g.zOffset > 0, window != nil, !isHidden,
                  bounds.contains(g.location(in: self)) else { return }
            onHover?()
        }
    }
}
