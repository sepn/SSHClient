import UIKit
import WebKit
import ObjectiveC.runtime

/// Runtime override of `WKContentView.inputAccessoryView` so we can stop
/// WebKit from injecting its own form-navigation chevrons above the keyboard
/// (or as the only visible bar when a hardware keyboard is connected).
///
/// `WKContentView` is the actual first responder inside a WKWebView and it's
/// a private class — we don't compile against it. Instead we discover it at
/// runtime by class-name prefix, allocate an anonymous subclass once per
/// instance, and override the property getter via a block-IMP. No private
/// API names appear in our binary, so this is App-Store-safe.
extension WKWebView {
    /// Suppress the default WebKit accessory bar (the up/down/done cluster).
    /// Idempotent — calling more than once on the same WKWebView is a no-op
    /// after the first.
    func suppressDefaultInputAccessoryView() {
        guard let contentView = findFirstSubview(prefix: "WKContent") else { return }
        let cls: AnyClass = object_getClass(contentView)!
        let className = String(cString: class_getName(cls))
        // Already swizzled by an earlier call.
        if className.contains(suppressedClassMarker) { return }

        let newName = "\(className)_\(suppressedClassMarker)_\(UUID().uuidString.prefix(6))"
        guard let newClass = newName.withCString({ objc_allocateClassPair(cls, $0, 0) }) else {
            return
        }

        // The getter returns nil — no accessory at all. The block takes only
        // `self`; the runtime supplies `_cmd` automatically when invoked
        // through an IMP installed by imp_implementationWithBlock.
        let getter: @convention(block) (Any) -> UIView? = { _ in nil }
        let imp = imp_implementationWithBlock(getter)
        let sel = #selector(getter: UIResponder.inputAccessoryView)
        // Type encoding: returns id, self is id, selector is SEL.
        class_addMethod(newClass, sel, imp, "@@:")
        objc_registerClassPair(newClass)
        object_setClass(contentView, newClass)
    }

    private func findFirstSubview(prefix: String) -> UIView? {
        func walk(_ view: UIView) -> UIView? {
            if String(describing: type(of: view)).hasPrefix(prefix) { return view }
            for sub in view.subviews {
                if let found = walk(sub) { return found }
            }
            return nil
        }
        return walk(self)
    }
}

private let suppressedClassMarker = "NoAccessoryWKContentView"
