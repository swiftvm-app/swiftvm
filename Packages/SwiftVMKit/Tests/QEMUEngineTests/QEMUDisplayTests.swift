import AppKit
import GuestChannel
import IOSurface
import Synchronization
import Testing
@testable import QEMUEngine

private final class RecordedInput: GuestScreenInput {
    enum Event: Equatable {
        case key(UInt16, Bool)
        case pointer(Int, Int, RFBClient.Buttons)
    }

    let events = Mutex<[Event]>([])
    func key(_ scancode: UInt16, down: Bool) { events.withLock { $0.append(.key(scancode, down)) } }
    func pointer(x: Int, y: Int, buttons: RFBClient.Buttons) { events.withLock { $0.append(.pointer(x, y, buttons)) } }
    func requestSize(width: Int, height: Int, scale: Double) {}
}

@Suite struct QEMUDisplayTests {
    @MainActor @Test func losingFocusReleasesTheKeysAndButtonsUsedForScrolling() {
        let input = RecordedInput()
        let controls = ScreenControls(input)
        let point = CGPoint(x: 13.5, y: 29)
        controls.key(.flagsChanged, code: 0x38, flags: .init(rawValue: 2), repeating: false)
        controls.key(.keyDown, code: 0, flags: .shift, repeating: false)
        controls.key(.keyDown, code: 0, flags: .shift, repeating: true)
        controls.pointer("down", at: point, buttons: 1, flags: .shift)
        controls.scroll(at: point, delta: CGPoint(x: 0, y: -25), precise: true, startsGesture: true)
        controls.scroll(at: point, delta: CGPoint(x: 0, y: -25), precise: true, startsGesture: false)
        controls.focusLost()
        controls.focusLost()
        let events = input.events.withLock { $0 }
        #expect(events.prefix(5) == [
            .key(0x2a, true), .key(0x1e, true), .pointer(13, 29, .left),
            .pointer(13, 29, [.left, .wheelDown]), .pointer(13, 29, .left),
        ])
        #expect(events.count == 8)
        #expect(events.contains(.key(0x2a, false)) && events.contains(.key(0x1e, false)))
        #expect(events.last == .pointer(13, 29, []))
    }

    @Test func aReusedSlotIncludesChangesMadeWhileLeased() throws {
        let pool = try #require(DisplayPool(width: 80, height: 40, format: RFBClient.pixelFormat))
        let first = try #require(pool.take())
        first.surface.incrementUseCount()
        defer { first.surface.decrementUseCount() }
        let left = CGRect(x: 0, y: 0, width: 3, height: 4)
        let right = CGRect(x: 60, y: 20, width: 4, height: 10)
        pool.record(left)
        #expect(pool.take()?.damage == pool.bounds)
        pool.record(right)
        #expect(pool.take()?.damage == pool.bounds)
        pool.record(left)
        let reused = try #require(pool.take())
        #expect(reused.surface.surfaceID != first.surface.surfaceID)
        #expect(reused.damage == left.union(right))
    }

    @Test func bootCanvasConvertsPaddedRGB555AndPreservesTheLastLeasedPicture() throws {
        let latest = Mutex<RFBClient.Picture?>(nil)
        let frames = SpiceFrames(frame: { picture, _ in latest.withLock { $0 = picture } }, cursor: { _ in })
        func update(_ value: UInt16) {
            let pixels: [UInt16] = [0x7c00, 0, value, 0]
            pixels.withUnsafeBytes { bytes in
                frames.canvas(bytes.baseAddress!, width: 1, height: 2, stride: 4, rgb555: true, damage: CGRect(x: 0, y: 1, width: 1, height: 1))
            }
        }
        func pixel(_ picture: RFBClient.Picture, row: Int) -> UInt32 {
            let surface = picture.surface
            surface.lock(options: .readOnly, seed: nil)
            defer { surface.unlock(options: .readOnly, seed: nil) }
            return surface.baseAddress.load(fromByteOffset: row * surface.bytesPerRow, as: UInt32.self)
        }
        update(31)
        let first = try #require(latest.withLock { $0 })
        for value in 1...8 { update(UInt16(value)) }
        let last = try #require(latest.withLock { $0 })
        #expect(pixel(first, row: 1) == 0xff0000ff)
        #expect(pixel(last, row: 0) == 0xffff0000)
        #expect(pixel(last, row: 1) == 0xff000042)
    }

    @MainActor @Test func aSlowViewerCannotExhaustThePoolOrLoseTheLastDraw() throws {
        let redraw = Redraw()
        let source = QEMUDisplaySource(input: RecordedInput(), scale: 1, redraw: redraw, resize: { _ in })
        let frames = SpiceFrames(frame: { redraw.offer($0, damage: $1) }, cursor: { _ in })
        var seen: [UInt32] = []
        let first = source.attach(frame: { picture, _, _, _ in
            let surface = picture.surface
            surface.lock(options: .readOnly, seed: nil)
            seen.append(surface.baseAddress.load(as: UInt32.self))
            surface.unlock(options: .readOnly, seed: nil)
        }, cursor: { _ in })
        var held: RFBClient.Picture?
        let second = source.attach(frame: { picture, _, _, _ in
            if held == nil { held = picture }
        }, cursor: { _ in })
        for value in UInt32(1)...10 {
            withUnsafeBytes(of: value) { bytes in
                frames.canvas(bytes.baseAddress!, width: 1, height: 1, stride: 4, rgb555: false, damage: .null)
            }
            if value <= 2 { redraw.deliver() }
        }
        #expect(seen == [1, 2])
        redraw.deliver()
        #expect(seen == [1, 2, 10])
        let surface = try #require(held?.surface)
        surface.lock(options: .readOnly, seed: nil)
        let original = surface.baseAddress.load(as: UInt32.self)
        surface.unlock(options: .readOnly, seed: nil)
        #expect(original == 1)
        second.detach()
        first.detach()
    }

    @MainActor @Test func theLastViewerClosesTheBackdropAndWindowSubscription() throws {
        let descriptor = Darwin.open("/dev/null", O_RDWR)
        try #require(descriptor >= 0)
        let client = RFBClient(descriptor: descriptor)
        defer { client.close() }
        let source = QEMUDisplaySource(input: client, scale: 1, redraw: Redraw(), resize: { _ in })
        let first = source.attach(frame: { _, _, _, _ in }, cursor: { _ in })
        let second = source.attach(frame: { _, _, _, _ in }, cursor: { _ in })
        var changes: [Bool] = []
        first.reportWindows(true) { changes.append($0) }
        first.setRegions(true)
        second.reportWindows(true) { changes.append($0) }
        second.setRegions(true)
        first.reportWindows(false) { changes.append($0) }
        first.detach()
        #expect(changes == [true] && client.clearsBackdrop)
        second.setRegions(false)
        #expect(!client.clearsBackdrop && changes == [true])
        second.reportWindows(false) { changes.append($0) }
        second.detach()
        #expect(changes == [true, false])
    }

    @Test func aTrackpadTurnsTheWheelAboutAsFarAsTheFingersMove() {
        var wheel = WheelNotches()
        // A 400-point swipe, as a trackpad reports it, in small steps: five notches, not the 16 it was.
        var turned = 0
        for step in 0..<40 { turned += wheel.notches(deltaX: 0, deltaY: 10, precise: true, startsGesture: step == 0).y }
        #expect(turned == 5)
        // Fingers that wobble back, or sideways, don't turn the wheel back and forth.
        #expect(wheel.notches(deltaX: 1, deltaY: -1, precise: true, startsGesture: false) == (0, 0))
        #expect(wheel.notches(deltaX: -2, deltaY: 1, precise: true, startsGesture: false) == (0, 0))
        // A short nudge still scrolls.
        #expect(wheel.notches(deltaX: 0, deltaY: -50, precise: true, startsGesture: true).y == -1)
        // What is left of one gesture doesn't turn the wheel at the start of the next.
        _ = wheel.notches(deltaX: 0, deltaY: 30, precise: true, startsGesture: true)
        #expect(wheel.notches(deltaX: 0, deltaY: 30, precise: true, startsGesture: true).y == 0)
        // A mouse's wheel turns the guest's notch for notch.
        #expect(wheel.notches(deltaX: -2, deltaY: 3, precise: false, startsGesture: false) == (-2, 3))
    }
}
