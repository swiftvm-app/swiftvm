import Testing
@testable import VMDaemon

@Test func daemonNeedsFiveUninterruptedIdleMinutes() {
    var idle = DaemonIdleExit()
    let start = ContinuousClock.now
    idle.hostChanged(active: false, creating: false, workingOnFiles: false, now: start)
    #expect(idle.deadline == start + .seconds(300))
    idle.connectionChanged(opened: true, now: start + .seconds(299))
    idle.connectionChanged(opened: true, now: start + .seconds(300))
    idle.connectionChanged(opened: false, now: start + .seconds(301))
    #expect(idle.deadline == nil)
    idle.hostChanged(active: true, creating: false, workingOnFiles: false, now: start + .seconds(302))
    idle.connectionChanged(opened: false, now: start + .seconds(303))
    #expect(idle.deadline == nil)
    idle.hostChanged(active: false, creating: true, workingOnFiles: false, now: start + .seconds(304))
    #expect(idle.deadline == nil)
    idle.hostChanged(active: false, creating: false, workingOnFiles: true, now: start + .seconds(305))
    #expect(idle.deadline == nil)
    idle.hostChanged(active: false, creating: false, workingOnFiles: false, now: start + .seconds(306))
    #expect(idle.deadline == start + .seconds(606))
}
