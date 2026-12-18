import Foundation
import Testing
@testable import VMDaemon

@Suite struct DisplayTests {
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

    @Test func anotherUserCannotAttach() {
        #expect(DisplayListener.accepts(peerUID: { geteuid() }))
        #expect(!DisplayListener.accepts(peerUID: { geteuid() ^ 1 }))
    }
}
