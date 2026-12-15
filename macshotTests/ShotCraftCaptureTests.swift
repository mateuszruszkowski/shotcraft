import Carbon
import Cocoa
import XCTest

final class ShotCraftCaptureTests: XCTestCase {
    func testDefaultShortcutsAndSound() {
        let slot = HotkeyManager.HotkeySlot.self
        XCTAssertEqual(slot.captureOCR.defaultKeyCode, UInt32(kVK_ANSI_1))
        XCTAssertEqual(slot.captureOCR.defaultModifiers, UInt32(cmdKey | shiftKey))
        XCTAssertEqual(slot.captureArea.defaultKeyCode, UInt32(kVK_ANSI_2))
        XCTAssertEqual(slot.captureArea.defaultModifiers, UInt32(cmdKey | shiftKey))
        XCTAssertEqual(slot.captureAI.defaultKeyCode, UInt32(kVK_ANSI_2))
        XCTAssertEqual(slot.captureAI.defaultModifiers, UInt32(controlKey | shiftKey))
        withDefaults(["playCopySound": nil]) { XCTAssertFalse(CaptureSound.enabled) }
    }

    func testCapsReleaseAndDeviceRemovalDisarmCommandTwo() {
        let caps = HeldCapsLock()
        defer { caps.stop() }
        var count = 0
        caps.onCapture = { count += 1 }
        let first = NSObject(), second = NSObject()
        caps.fire()
        XCTAssertEqual(count, 0)
        caps.update(device: ObjectIdentifier(first), down: true)
        caps.fire()
        XCTAssertEqual(count, 1)
        caps.update(device: ObjectIdentifier(second), down: true)
        caps.update(device: ObjectIdentifier(first), down: false)
        caps.fire()
        XCTAssertEqual(count, 2)
        caps.update(device: ObjectIdentifier(second), down: false)
        caps.fire()
        XCTAssertEqual(count, 2)
        caps.update(device: ObjectIdentifier(first), down: true)
        caps.stop()
        caps.fire()
        XCTAssertEqual(count, 2)
    }

    @MainActor
    func testLiveSelection() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SHOTCRAFT_GUI"] == "1")
        let app = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main)
        let size = screen.frame.size
        let fixture = ImageProbe.makeImage(width: Int(size.width), height: Int(size.height)) { ctx in
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 180, y: 0, width: size.width - 180, height: size.height))
        }
        let image = try XCTUnwrap(fixture.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let controller = OverlayWindowController(screen: screen)
        controller.imagePasteboard = board
        defer { controller.tearDown() }
        let window = try XCTUnwrap(app.window(withWindowNumber: Int(controller.windowNumber)))
        let view = try XCTUnwrap(window.contentView?.subviews.compactMap { $0 as? OverlayView }.first)
        func select() throws {
            controller.setScreenshot(image)
            controller.showOverlay()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            XCTAssertTrue(window.isVisible)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                let point = type == .leftMouseDown ? NSPoint(x: 100, y: 100) : NSPoint(x: 260, y: 196)
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
        }
        try withDefaults(["openEditorAfterSelection": true, "autoCopyOnSelect": false,
                          "quickCaptureOpenEditor": true, "lastSelectionRect": nil, "lastSelectionScreenFrame": nil]) {
            let before = board.changeCount
            controller.setAreaMode(.clipboard)
            try select()
            XCTAssertFalse(window.isVisible)
            let deadline = Date().addingTimeInterval(3)
            while board.changeCount == before && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertGreaterThan(board.changeCount, before)
            XCTAssertNotNil(board.data(forType: .tiff))
            let png = try XCTUnwrap(board.data(forType: .png))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
            XCTAssertEqual(bitmap.pixelsWide, 160)
            XCTAssertEqual(bitmap.pixelsHigh, 96)
            let left = try XCTUnwrap(bitmap.colorAt(x: 40, y: 48)?.usingColorSpace(.sRGB))
            let right = try XCTUnwrap(bitmap.colorAt(x: 120, y: 48)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(left.redComponent, 0.9)
            XCTAssertLessThan(left.blueComponent, 0.1)
            XCTAssertGreaterThan(right.blueComponent, 0.9)
            XCTAssertLessThan(right.redComponent, 0.1)
            controller.setAreaMode(.annotate)
            try select()
            XCTAssertTrue(window.isVisible)
            XCTAssertTrue(view.showToolbars)
            XCTAssertEqual(controller.selectionRect.size, NSSize(width: 160, height: 96))
            controller.dismiss()
            XCTAssertEqual(view.areaMode, .standard)
            controller.setAutoAIMode()
            try select()
            XCTAssertTrue(window.isVisible)
            XCTAssertTrue(view.showToolbars)
            XCTAssertFalse(view.autoAIMode)
        }
    }
}
