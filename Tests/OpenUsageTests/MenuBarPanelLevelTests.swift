import AppKit
import XCTest
@testable import OpenUsage

/// A panel that drops to the normal level as it's ordered front, like AppKit on macOS 27.
private final class LevelResettingMenuBarPanel: MenuBarPanel {
    private(set) var didResetLevel = false

    override var canBecomeKey: Bool { false }

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        super.order(place, relativeTo: otherWin)
        guard place == .above else { return }
        level = .normal
        didResetLevel = true
    }
}

/// Backported from the original's v0.8.2-beta.4: the dashboard stays above other apps' windows.
@MainActor
final class MenuBarPanelLevelTests: XCTestCase {
    func testOpeningRestoresThePanelLevelIfAppKitResetsIt() {
        let screens = NSScreen.screens.map(\.frame)
        let panel = LevelResettingMenuBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: PanelHeightController.panelWidth, height: 300),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.alphaValue = 0
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.setFrameOrigin(NSPoint(
            x: (screens.map(\.maxX).max() ?? 0) + 1_000,
            y: (screens.map(\.maxY).max() ?? 0) + 1_000
        ))
        defer { panel.orderOut(nil) }

        panel.makeKeyAndOrderFront(nil)

        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.didResetLevel)
        XCTAssertEqual(panel.level, .popUpMenu)
    }
}
