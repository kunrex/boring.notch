import AppKit
import XCTest
@testable import boringNotch

@MainActor
final class ExtensionSettingsContainerTests: XCTestCase {
    private func makeController() -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView(frame: .zero)
        return controller
    }

    private func assertMounted(_ child: NSViewController, in host: ExtensionSettingsContainer,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(child.parent === host, file: file, line: line)
        XCTAssertTrue(child.view.superview === host.view, file: file, line: line)
        XCTAssertEqual(host.children.count, 1, file: file, line: line)
        XCTAssertEqual(child.view.frame, host.view.bounds, file: file, line: line)
        XCTAssertEqual(child.view.autoresizingMask, [.width, .height], file: file, line: line)
    }

    // Order seen in the logs when a section above this one is uninstalled:
    // make new host, update old host, dismantle old host.
    func testStaleHostUpdateDoesNotReclaimChild() {
        let child = makeController()
        let oldHost = ExtensionSettingsContainer(content: child)
        let newHost = ExtensionSettingsContainer(content: child)

        oldHost.update(child)
        oldHost.unmount()

        assertMounted(child, in: newHost)
    }

    func testUpdateReattachesUnownedChild() {
        let child = makeController()
        let host = ExtensionSettingsContainer(content: child)
        child.view.removeFromSuperview()
        child.removeFromParent()

        host.update(child)
        assertMounted(child, in: host)
    }

    func testReplacementMountsRequestedChild() {
        let original = makeController()
        let replacement = makeController()
        let host = ExtensionSettingsContainer(content: original)

        host.mount(replacement)

        XCTAssertNil(original.parent)
        XCTAssertNil(original.view.superview)
        assertMounted(replacement, in: host)
    }

    func testDetachedSameChildIsRestored() {
        let child = makeController()
        let host = ExtensionSettingsContainer(content: child)
        child.view.removeFromSuperview()

        host.mount(child)
        assertMounted(child, in: host)

        child.view.removeFromSuperview()
        child.removeFromParent()
        host.mount(child)
        assertMounted(child, in: host)
    }

    func testOldHostTeardownPreservesNewParent() {
        let child = makeController()
        let oldHost = ExtensionSettingsContainer(content: child)
        let newHost = ExtensionSettingsContainer(content: child)
        newHost.view.frame = NSRect(x: 0, y: 0, width: 480, height: 380)
        newHost.viewDidLayout()

        oldHost.viewDidLayout()
        oldHost.unmount()

        XCTAssertTrue(oldHost.children.isEmpty)
        assertMounted(child, in: newHost)
    }
}
