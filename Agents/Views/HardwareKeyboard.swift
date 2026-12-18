import UIKit
import GameController
import ObjectiveC

// MARK: - No on-screen keyboard while a hardware keyboard is attached (Dec 17 2026)
// the user, iPad Pro + Magic Keyboard: "the virtual keyboard is still popping up even though i have the Magic Keyboard
// attached." Agents has no custom keyboard of its own (plain SwiftUI fields), so iPadOS was deciding to show it;
// the same thing happened in another app.
//
// Build 261217.1124 answered every field's `inputView` with an empty view. That hid the keyboard, but the user then got
// an intermittent caps-lock state on letters only (numbers normal, Caps Lock light off, only in Agents, cleared by an
// app switch): the hidden software keyboard's own caps lock (double Shift) still applying to hardware typing.
// So now (Dec 17 2026, second pass):
//   1. First choice: tell UIKit a hardware keyboard is expected (UITextInputContext.isHardwareKeyboardInputExpected,
//      Apple's public hint for exactly this), set just before any field asks for its keyboard. No inputView swap,
//      so no hidden software keyboard and no stray caps state.
//   2. Fallback, only if iPadOS still shows the full keyboard (a keyboard frame taller than the shortcut bar while
//      GameController reports a keyboard): the empty inputView for the rest of this app run.
// Not covered: text inputs inside web pages (WKWebView draws its own).

enum HardwareKeyboard {
    /// True while a hardware keyboard is connected (GameController; checked in the iPad Pro simulator).
    static var isConnected: Bool { GCKeyboard.coalesced != nil }

    /// Set when the hint alone didn't stop the full on-screen keyboard (see 2. above).
    fileprivate static var useEmptyInputView = false

    /// The shared empty input view (zero height: no software keyboard).
    fileprivate static let emptyInputView: UIView = {
        let v = UIView(frame: .zero)
        v.autoresizingMask = []
        return v
    }()

    private static var installed = false
    private static var lastConnected = false

    /// Keep UIKit's hint in step with the keyboard. Cheap; called whenever a field asks for its input view.
    fileprivate static func syncHint() {
        guard let ctx = UITextInputContext.current() else { return }
        let want = isConnected
        if ctx.isHardwareKeyboardInputExpected != want { ctx.isHardwareKeyboardInputExpected = want }
    }

    /// Call once at launch.
    static func install() {
        guard !installed, UIDevice.current.userInterfaceIdiom == .pad else { return }
        installed = true
        swizzleInputView(UITextView.self, #selector(UITextView.agents_hwInputView))
        swizzleInputView(UITextField.self, #selector(UITextField.agents_hwInputView))
        let nc = NotificationCenter.default
        lastConnected = isConnected
        syncHint()
        for name in [NSNotification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                // Only on a real change: repeat connect notifications (e.g. coming back to the app) must not reload
                // the input session mid-typing.
                let now = isConnected
                guard now != lastConnected else { return }
                lastConnected = now
                syncHint()
                UIResponder.firstResponderNow?.reloadInputViews()
            }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in syncHint() }
        // Fallback trigger: a full software keyboard (taller than the ~55-80pt shortcut bar) with a keyboard attached.
        nc.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { n in
            guard !useEmptyInputView, isConnected,
                  let f = (n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue,
                  f.height > 150 else { return }
            NSLog("Agents: full keyboard shown with a hardware keyboard (h=%.0f); using the empty input view", f.height)
            useEmptyInputView = true
            UIResponder.firstResponderNow?.reloadInputViews()
        }
    }

    private static func swizzleInputView(_ cls: AnyClass, _ replacement: Selector) {
        let original = #selector(getter: UIResponder.inputView)
        guard let o = class_getInstanceMethod(cls, original),
              let r = class_getInstanceMethod(cls, replacement) else { return }
        // Make sure the class has its own inputView before exchanging, so the superclass is never touched.
        if class_addMethod(cls, original, method_getImplementation(o), method_getTypeEncoding(o)),
           let own = class_getInstanceMethod(cls, original) {
            method_exchangeImplementations(own, r)
        } else {
            method_exchangeImplementations(o, r)
        }
    }
}

extension UITextView {
    @objc func agents_hwInputView() -> UIView? {
        let own = agents_hwInputView()   // exchanged: this is the original getter
        guard own == nil, isEditable else { return own }
        HardwareKeyboard.syncHint()
        if HardwareKeyboard.useEmptyInputView, HardwareKeyboard.isConnected { return HardwareKeyboard.emptyInputView }
        return own
    }
}

extension UITextField {
    @objc func agents_hwInputView() -> UIView? {
        let own = agents_hwInputView()
        guard own == nil else { return own }
        HardwareKeyboard.syncHint()
        if HardwareKeyboard.useEmptyInputView, HardwareKeyboard.isConnected { return HardwareKeyboard.emptyInputView }
        return own
    }
}
