// SPDX-License-Identifier: GPL-3.0-only
import AppKit

/// SwiftUI owns this host, while the extension manager caches the child controller.
final class ExtensionSettingsContainer: NSViewController {
    private var content: NSViewController?

    init(content: NSViewController) {
        super.init(nibName: nil, bundle: nil)
        mount(content)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = NSView(frame: .zero)
    }

    /// Called for SwiftUI updates. SwiftUI can still update an old host after it has
    /// made a replacement, so only re-attach if no other host has taken the child.
    func update(_ controller: NSViewController) {
        if content === controller, let parent = controller.parent, parent !== self { return }
        mount(controller)
    }

    /// Shows `controller`, taking it from any other host. The newest host wins.
    func mount(_ controller: NSViewController) {
        if content !== controller {
            unmount()
            content = controller
        }
        // A cached controller may have moved hosts, or its view may have been detached.
        if controller.parent !== self {
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            addChild(controller)
        }
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.width, .height]
        if controller.view.superview !== view {
            view.addSubview(controller.view)
        }
    }

    func unmount() {
        // An old host can be dismantled after the cached child has moved to a new one.
        if let content {
            if content.view.superview === view {
                content.view.removeFromSuperview()
            }
            if content.parent === self {
                content.removeFromParent()
            }
        }
        content = nil
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if let content, content.parent === self, content.view.superview === view {
            content.view.frame = view.bounds
        }
    }
}
