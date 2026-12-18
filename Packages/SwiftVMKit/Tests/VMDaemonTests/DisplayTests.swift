import Foundation
import GuestChannel
import SwiftVMProtocol
import Testing
import XPC
@testable import VMDaemon

@Suite struct DisplayTests {
    @Test func onlyTheFrameInFlightCanTimeOut() throws {
        var now = ContinuousClock.now
        var frames = DisplayFrames<Int>(now: { now })
        let offered = frames.offer(1, damage: nil)
        let first = try #require(offered)
        now += .milliseconds(1999)
        #expect(!frames.timedOut)
        #expect(frames.offer(2, damage: nil) == nil)
        #expect(frames.release(first.sequence + 1) == nil)
        let stuck = frames
        let released = frames.release(first.sequence)
        let second = try #require(released)
        now += .milliseconds(2)
        #expect(stuck.timedOut)
        #expect(!frames.timedOut)
        #expect(frames.release(second.sequence) == nil)
        now += .seconds(3)
        #expect(!frames.timedOut)
    }

    @Test func onlyTheMatchingReleaseSendsTheNewestPictureWithAllMissedDamage() throws {
        var frames = DisplayFrames<Int>()
        let firstFrame = frames.offer(1, damage: nil)
        let first = try #require(firstFrame)
        #expect(first.picture == 1 && first.damage == nil)
        #expect(frames.offer(2, damage: CGRect(x: 2, y: 3, width: 7, height: 8)) == nil)
        #expect(frames.offer(3, damage: CGRect(x: 7, y: 1, width: 8, height: 3)) == nil)
        #expect(frames.release(first.sequence + 1) == nil)
        let nextFrame = frames.release(first.sequence)
        let next = try #require(nextFrame)
        #expect(next.picture == 3 && next.damage == CGRect(x: 2, y: 1, width: 13, height: 10))
        #expect(frames.offer(4, damage: nil) == nil)
        #expect(frames.offer(5, damage: .zero) == nil)
        #expect(frames.release(first.sequence) == nil)
        let fullFrame = frames.release(next.sequence)
        let full = try #require(fullFrame)
        #expect(full.picture == 5 && full.damage == nil)
        #expect(frames.release(full.sequence) == nil)
        #expect(frames.offer(6, damage: nil)?.picture == 6)
    }

    @Test func displayRequiresTheMatchingAppAndTeam() {
        #expect(DisplayListener.requirement(for: .release, teamID: "AB123", adHoc: false)
            == #"identifier "com.swiftvm.app" and anchor apple generic and certificate leaf[subject.OU] = "AB123""#)
        #expect(DisplayListener.requirement(for: .development, teamID: "AB123", adHoc: false)
            == #"identifier "com.swiftvm.app.dev" and anchor apple generic and certificate leaf[subject.OU] = "AB123""#)
        #expect(DisplayListener.requirement(for: .development, teamID: nil, adHoc: true) == #"identifier "com.swiftvm.app.dev""#)
        #expect(DisplayListener.requirement(for: .release, teamID: nil, adHoc: true) == nil)
        #expect(DisplayListener.requirement(for: .development, teamID: nil, adHoc: false) == nil)
        #expect(DisplayListener.requirement(for: .release, teamID: "", adHoc: false) == nil)
    }

    @Test func anotherUserCannotAttach() {
        #expect(DisplayListener.accepts(peerUID: { geteuid() }))
        #expect(!DisplayListener.accepts(peerUID: { geteuid() ^ 1 }))
    }

    @Test @MainActor func attachRequiresAnOfferedDisplayAndAKnownVersion() throws {
        let id = UUID()
        let unavailable = ProtocolHello(programVersion: "test", features: ["subscribe"])
        #expect(DisplayMessage.attach(machineID: id, hello: unavailable) == nil)
        let hello = ProtocolHello(programVersion: "test", features: ["display"])
        #expect(DisplayAttachment.versionProblem(displayMessage(DisplayMessage.attach)) != nil)
        let message = try #require(DisplayMessage.attach(machineID: id, hello: hello))
        #expect(DisplayAttachment.versionProblem(message) == nil)
        let unknown = Int64(hello.protocolVersion + 1)
        xpc_dictionary_set_int64(message, DisplayMessage.protocolVersion, unknown)
        #expect(DisplayAttachment.versionProblem(message)?.contains(String(unknown)) == true)
    }

    @Test @MainActor func seamlessKeepsSignedWindowIDsAndGuestGeometry() throws {
        typealias Key = DisplayMessage
        let list = GuestWindowList(width: 1920, height: 1200, windows: [
            GuestWindow(id: .min, title: "Guest", x: -40, y: 20, width: 800, height: 400, isResizable: true, isFocused: true),
            GuestWindow(id: .max, x: 0, y: 0, width: 1920, height: 1200, isMaximized: true),
        ])
        let message = DisplayWindows.event(list)
        let windows = try #require(xpc_dictionary_get_array(message, Key.windows))
        let front = try #require(xpc_array_get_dictionary(windows, 0))
        #expect(xpc_dictionary_get_int64(front, Key.windowID) == .min)
        #expect(xpc_dictionary_get_double(front, Key.x) == -40)
        #expect(xpc_dictionary_get_bool(front, Key.focused) && xpc_dictionary_get_bool(front, Key.resizable))
        let request = displayMessage(Key.regions)
        xpc_dictionary_set_value(request, Key.regions, windows)
        #expect(DisplayWindows.hasRegions(request) == true)
        xpc_dictionary_set_double(front, Key.y, .infinity)
        #expect(DisplayWindows.hasRegions(request) == nil)
        xpc_dictionary_set_value(request, Key.regions, xpc_array_create_empty())
        #expect(DisplayWindows.hasRegions(request) == false)
    }
}
