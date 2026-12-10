#if targetEnvironment(macCatalyst)
    import ObjectiveC
    import UIKit

    final class FLDCatalystHelper {
        static let shared = FLDCatalystHelper()
        private init() {}

        func install() {
            let selector = sel_registerName("didCreateUIScene:transitionContext:")
            guard let appDelegateClass = NSClassFromString("UINSApplicationDelegate"),
                  let method = class_getInstanceMethod(appDelegateClass, selector)
            else { return }
            let originalIMP = method_getImplementation(method)
            let block: @convention(block) (AnyObject, UIScene, AnyObject) -> Void = { _self, scene, context in
                typealias OriginalFunction = @convention(c) (AnyObject, Selector, UIScene, AnyObject) -> Void
                unsafeBitCast(originalIMP, to: OriginalFunction.self)(_self, selector, scene, context)
                FLDCatalystHelper.applyVisualEffectView(to: scene)
            }
            method_setImplementation(method, imp_implementationWithBlock(block as Any))
        }

        private static func call(_ target: NSObject, _ selectorName: String, with argument: Any? = nil) -> AnyObject? {
            let selector = NSSelectorFromString(selectorName)
            guard target.responds(to: selector) else { return nil }
            return (argument == nil ? target.perform(selector) : target.perform(selector, with: argument))?.takeUnretainedValue()
        }

        private static func applyVisualEffectView(to scene: UIScene) {
            guard let uiWindow = (scene as? UIWindowScene)?.keyWindow,
                  let nsAppClass = NSClassFromString("NSApplication") as? NSObject.Type,
                  let application = nsAppClass.perform(NSSelectorFromString("sharedApplication"))?.takeUnretainedValue() as? NSObject,
                  let delegate = call(application, "delegate") as? NSObject,
                  let windowProxy = call(delegate, "hostWindowForUIWindow:", with: uiWindow) as? NSObject,
                  let nsWindow = call(windowProxy, "attachedWindow") as? NSObject,
                  let nsWindowClass = NSClassFromString("UINSWindow"), nsWindow.isKind(of: nsWindowClass),
                  let contentView = call(nsWindow, "contentView") as? NSObject,
                  let themeFrame = call(contentView, "superview") as? NSObject,
                  let themeFrameClass = NSClassFromString("NSThemeFrame"), themeFrame.isKind(of: themeFrameClass),
                  let sceneView = (call(contentView, "subviews") as? [AnyObject])?.first,
                  let effectViewClass = (NSClassFromString("NSGlassEffectView") ?? NSClassFromString("NSVisualEffectView")) as? NSObject.Type,
                  let constraintClass = NSClassFromString("NSLayoutConstraint") as? NSObject.Type
            else { return }

            let effectView = effectViewClass.init()
            for (key, value) in [("material", 7), ("blendingMode", 0), ("style", 0)] where effectView.responds(to: NSSelectorFromString(key)) {
                effectView.setValue(value, forKey: key)
            }
            _ = call(contentView, "addSubview:", with: effectView)
            _ = call(contentView, "addSubview:", with: sceneView)
            effectView.setValue(false, forKey: "translatesAutoresizingMaskIntoConstraints")

            let anchorKeys = ["topAnchor", "leadingAnchor", "trailingAnchor", "bottomAnchor"]
            let constraints = anchorKeys.compactMap { key -> NSObject? in
                guard let anchor = effectView.value(forKey: key) as? NSObject,
                      let contentAnchor = contentView.value(forKey: key) as? NSObject
                else { return nil }
                return call(anchor, "constraintEqualToAnchor:", with: contentAnchor) as? NSObject
            }
            guard constraints.count == anchorKeys.count else { return }
            _ = constraintClass.perform(sel_registerName("activateConstraints:"), with: constraints)
        }
    }
#endif
