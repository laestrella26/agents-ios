import UIKit
import UniformTypeIdentifiers

// MARK: - Pasting images into the composer (Nov 26 2026)
// Feedback: on recent iOS, a copied image shows up in the keyboard's suggestion strip, and tapping it drops the image into
// the text field in other apps. Agents' composer is a plain-text SwiftUI TextField, so the image was refused. SwiftUI's
// vertical TextField is backed by a UITextView: while it's focused, we widen its paste configuration to accept images
// and add a paste delegate that turns image items into attachments (the same Upload as the photo picker). Text pastes
// go through untouched. Also covers Edit > Paste and Cmd-V on a hardware keyboard.

final class ComposerImagePaste: NSObject, UITextPasteDelegate {
    static let shared = ComposerImagePaste()
    /// Set by the focused composer: receives each pasted image.
    var onImage: ((Data) -> Void)?

    /// Install on the composer's text view (called when it gains focus; SwiftUI may rebuild the view, so it's idempotent).
    func install(on tv: UITextView, onImage: @escaping (Data) -> Void) {
        self.onImage = onImage
        if tv.pasteDelegate !== self { tv.pasteDelegate = self }
        // Nov 27 2026: the keyboard's copied-image chip doesn't go through the paste delegate. It inserts the image as
        // an attachment, and only into a text view that takes rich text. Let it, then lift each attachment out into an
        // upload (watchAttachments) so the text itself stays plain.
        if !tv.allowsEditingTextAttributes { tv.allowsEditingTextAttributes = true }
        if watched !== tv {
            if let o = observer { NotificationCenter.default.removeObserver(o) }
            watched = tv
            observer = NotificationCenter.default.addObserver(forName: UITextView.textDidChangeNotification, object: tv,
                                                              queue: .main) { [weak self] n in
                if let tv = n.object as? UITextView { self?.liftAttachments(tv) }
            }
        }
        let types = tv.pasteConfiguration?.acceptableTypeIdentifiers ?? []
        if !types.contains(UTType.image.identifier) {
            tv.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: types + [UTType.image.identifier, UTType.text.identifier])
        }
    }

    private weak var watched: UITextView?

    /// After a send: empty the text view itself. With rich text allowed, SwiftUI's binding could go to "" while the
    /// view kept showing the sent words (Nov 27 2026).
    func clearIfShowing(_ sent: String) {
        guard let tv = watched else { return }
        let now = (tv.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !now.isEmpty, now == sent || sent.hasPrefix(now) || now.hasPrefix(sent) {
            tv.attributedText = NSAttributedString(string: "", attributes: tv.typingAttributes)
        }
    }
    private var observer: NSObjectProtocol?

    /// Move any image attachments out of the text into uploads (and drop the attachment characters).
    func liftAttachments(_ tv: UITextView) {
        // Keyboard dictation puts its own placeholder (an attachment character) in the text: leave it alone (Nov 27 2026).
        if tv.textInputMode?.primaryLanguage == "dictation" { return }
        let at = tv.attributedText ?? NSAttributedString()
        var ranges: [NSRange] = []
        at.enumerateAttribute(.attachment, in: NSRange(location: 0, length: at.length)) { v, r, _ in
            guard let a = v as? NSTextAttachment else { return }
            // Only a real pasted image (data or a stored image) is lifted; anything else (dictation, Genmoji) stays.
            var data: Data? = a.contents ?? a.fileWrapper?.regularFileContents
            if data == nil, let img = a.image { data = img.jpegData(compressionQuality: 0.9) }
            guard let data, UIImage(data: data) != nil else { return }
            ranges.append(r)
            onImage?(data)
        }
        guard !ranges.isEmpty else { return }
        let m = NSMutableAttributedString(attributedString: at)
        for r in ranges.reversed() { m.deleteCharacters(in: r) }
        let sel = tv.selectedRange
        tv.attributedText = m
        tv.selectedRange = NSRange(location: min(sel.location, m.length), length: 0)
        // Tell SwiftUI's binding the text changed (setting attributedText doesn't post the notification).
        tv.delegate?.textViewDidChange?(tv)
    }

    func textPasteConfigurationSupporting(_ s: UITextPasteConfigurationSupporting, transform item: UITextPasteItem) {
        let p = item.itemProvider
        let isImage = p.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        // An image wins even when it also carries a link or name (Safari and Photos copies do); Nov 27 2026.
        guard isImage else { item.setDefaultResult(); return }
        let type = p.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true } ?? UTType.image.identifier
        p.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
            DispatchQueue.main.async {
                if let data { self.onImage?(data) }
            }
        }
        item.setNoResult()   // the image becomes an attachment, nothing goes into the text
    }
}

extension UIResponder {
    private static weak var _composerFound: UIResponder?
    /// The current first responder.
    static var firstResponderNow: UIResponder? {
        _composerFound = nil
        UIApplication.shared.sendAction(#selector(_composerGrab), to: nil, from: nil, for: nil)
        return _composerFound
    }
    @objc private func _composerGrab() { UIResponder._composerFound = self }
}
