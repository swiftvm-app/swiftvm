import AgentControl
import CoreGraphics
import Foundation
import GuestChannel
import Installers
import VMCore

/// Having a macOS guest let its guest tools read the screen as a tree and act on it, and, with what they
/// run, record the screen and open every file.
///
/// macOS takes that from someone at its screen and from nobody else: in System Settings, with the
/// account's password. The app is that someone. It has the machine's own display, mouse and keyboard, and
/// the guest tools, which can't see the screen yet, know where the settings' window is. So the app reads
/// the screen, and does what it asks for (``MacAccessScreen``) until macOS says the access is allowed.
extension MachineHost {
    enum AccessError: Error, LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .failed(let reason): reason
            }
        }
    }

    /// Has macOS in `machine`'s guest let the guest tools read what is on its screen as a tree of its
    /// parts and act on them, and, with guest tools that can ask for it, record the screen and have
    /// Full Disk Access. Returns once it does. What is allowed already is left as it is, but whether
    /// macOS still asks about the window picker takes up to twenty seconds to see.
    ///
    /// - Parameter sessionPatience: How long the guest tools in the session of whoever is logged in get
    ///   to answer. They start with a login, which a guest that has only just come up is still at.
    public func allowAutomation(on machine: VirtualMachine, password: String, sessionPatience: Duration = .seconds(20)) async throws {
        let name = machine.name
        guard machine.configuration.os.family == .macOS else {
            throw AccessError.failed("Only a macOS guest asks before its screen is read as a tree. “\(name)” needs nothing allowed.")
        }
        guard machine.state == .running else { throw VMError.notRunning(name: name) }
        guard machine.agent.isConnected else { throw GuestJobError.noAgent(name: name) }
        guard machine.agent.offers(GuestFeature.permission) else {
            throw GuestJobError.notOffered(name: name, version: machine.agent.version.map { ShownText.line($0, limit: 32) })
        }
        // The password is typed on the machine's keyboard, and ends with the key that sends it.
        guard !password.isEmpty, password.allSatisfy({ !$0.isNewline && MacKeys.press(typing: $0) != nil }) else {
            throw AccessError.failed("The password has to be typed on the machine's keyboard, which has the keys of a US keyboard. This one has characters that none of them types.")
        }
        guard machinesBeingAllowed.insert(machine.id).inserted else {
            throw AccessError.failed("“\(name)” is being asked already. Try again in a moment.")
        }
        defer { machinesBeingAllowed.remove(machine.id) }

        // Older guest tools know only of accessibility.
        let accesses = machine.agent.offers(GuestFeature.fullAccess) ? GuestJob.Permission.Access.allCases : [.accessibility]
        for access in accesses {
            try await allow(access, on: machine, password: password, sessionPatience: sessionPatience)
        }
        // Looked at each time: the list can allow it while macOS still has this to ask, after a setup
        // that stopped short, and again about once a month.
        if accesses.contains(.screenRecording) {
            try await approveScreenRecording(on: machine)
        }
        automationSetupProblems[machine.id] = nil
    }

    // MARK: Private

    private func allow(
        _ access: GuestJob.Permission.Access, on machine: VirtualMachine, password: String, sessionPatience: Duration
    ) async throws {
        var state = try await permissionState(access, of: machine, sessionPatience: sessionPatience)
        guard !state.isAllowed else { return }
        // The banners that setting up leaves lie over the switches at the end of this list, and a click
        // there opens what they are about. With accessibility allowed, the guest tools can close them.
        if access == .screenRecording {
            _ = try? await machine.collect(MacGuestAgent.dismissSetupNotifications, patience: 20)
        }
        // A guest that had nothing to do has turned its display off, and shows no settings on it.
        try await machine.press(.init(keys: ["shift"]))
        state = try await permission(.ask, access, on: machine)
        do {
            try await answer(access, for: machine, from: state, password: password)
        } catch {
            _ = try? await permission(.finish, access, on: machine)
            throw error
        }
        _ = try? await permission(.finish, access, on: machine)
    }

    /// What System Settings › Privacy & Security calls the list that has the switch for `access`.
    private static func listName(for access: GuestJob.Permission.Access) -> String {
        switch access {
        case .accessibility: "System & App Protection Override (Accessibility before macOS 27)"
        case .screenRecording: "Screen & System Audio Recording"
        case .fullDiskAccess: "Full Disk Access"
        }
    }

    /// Does what the guest's screen asks for, one thing for each look at it, until the access is allowed.
    private func answer(
        _ access: GuestJob.Permission.Access, for machine: VirtualMachine, from asked: GuestPermissionState, password: String
    ) async throws {
        let list = Self.listName(for: access)
        let deadline = ContinuousClock.now + .seconds(120)
        var state = asked
        var hasGivenPassword = false
        // Looks at a list that didn't name the guest tools, and turns of the wheel since something was
        // last found to acknowledge.
        var looksWithoutLine = 0
        var scrolls = 0
        while !state.isAllowed {
            guard let settings = state.settings, settings.count == 4 else {
                throw AccessError.failed("System Settings didn't come up on the screen of “\(machine.name)”.")
            }
            guard ContinuousClock.now < deadline else {
                throw AccessError.failed("macOS in “\(machine.name)” didn't come to allow the guest tools. If something lies over System Settings, or the screen is locked, see to that and try again. Or in the guest, turn on swiftvm-agent under System Settings › Privacy & Security › \(list).")
            }
            let window = CGRect(x: settings[0], y: settings[1], width: settings[2], height: settings[3])
            let step = try await nextStep(for: access, on: machine, state: state)
            switch step {
            case .click(let place):
                scrolls = 0
                try await click(place, on: machine)
            case .enterPassword:
                guard !hasGivenPassword else {
                    // Still asking: it shook its head.
                    try? await machine.press(.init(keys: ["Escape"]))
                    throw AccessError.failed("macOS in “\(machine.name)” didn't take the password. It has to be that of an administrator's account that is logged in at the guest's screen.")
                }
                // The question is there before it listens: what is typed while it still slides into
                // place is lost, and the rest is no password.
                try await Task.sleep(for: .milliseconds(1500))
                // Looked at again: the keys go to whatever is in front by now.
                state = try await permission(.check, access, on: machine)
                guard try await nextStep(for: access, on: machine, state: state) == .enterPassword else { continue }
                try await machine.press(.init(text: password, keys: ["Return"]))
                hasGivenPassword = true
                _ = try await waitForPermission(access, on: machine, for: .seconds(8)) { $0.isAllowed }
            case .choosePath:
                try await machine.press(.init(keys: ["cmd+shift+g"]))
                try await Task.sleep(for: .seconds(1))
                try await machine.press(.init(text: MacGuestTools.path))
                try await Task.sleep(for: .seconds(1))
                // The first goes to the program, the second adds it.
                for _ in 1...2 {
                    try await machine.press(.init(keys: ["Return"]))
                    try await Task.sleep(for: .seconds(1))
                }
            case .confirm(let place):
                if scrolls < 3 {
                    scrolls += 1
                    try await scroll(in: window, on: machine)
                } else {
                    scrolls = 0
                    try await click(place, on: machine)
                }
            case .add(let place):
                looksWithoutLine += 1
                // macOS may put the guest tools on the list a moment after they asked.
                if looksWithoutLine == 3 {
                    // The button is below the list, which may be longer than the window.
                    try await scroll(in: window, on: machine)
                } else if looksWithoutLine > 3 {
                    looksWithoutLine = 0
                    try await click(place, on: machine)
                }
            case .wait:
                break
            }
            try await Task.sleep(for: .seconds(1))
            state = try await permission(.check, access, on: machine)
        }
    }

    private func click(_ place: CGPoint, on machine: VirtualMachine) async throws {
        // The window is the guest's word, and a place worked out from it may not fit a number.
        guard let x = Int(exactly: place.x.rounded()), let y = Int(exactly: place.y.rounded()) else { return }
        try await machine.pointer(.init(action: .click, x: x, y: y))
    }

    private func scroll(in window: CGRect, on machine: VirtualMachine) async throws {
        guard let x = Int(exactly: window.midX.rounded()), let y = Int(exactly: window.midY.rounded()) else { return }
        try await machine.pointer(.init(action: .scroll, x: x, y: y, deltaY: 10))
    }

    private func nextStep(
        for access: GuestJob.Permission.Access, on machine: VirtualMachine, state: GuestPermissionState
    ) async throws -> MacAccessScreen.Step {
        // Recognition sometimes fails on a picture of a window that is still being drawn.
        guard let image = try await machine.frame().image, let lines = try? await ScreenText.lines(in: image) else { return .wait }
        func rectangle(_ sides: [Int]?) -> CGRect? {
            sides.flatMap { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil }
        }
        return MacAccessScreen.next(
            for: access, lines: lines, window: rectangle(state.settings) ?? .zero, sheet: rectangle(state.sheet), scale: state.scale
        )
    }

    /// macOS asks once more before a program records the screen past its window picker. The app has that
    /// happen, and says yes, while it has the screen. No question is no failure.
    private func approveScreenRecording(on machine: VirtualMachine) async throws {
        // One pixel: the picture is for nothing, and stays behind if this stops half way.
        let capture = "f=$(mktemp -u /private/tmp/swiftvm-capture.XXXXXXXX).png; /usr/sbin/screencapture -x -R0,0,1,1 \"$f\"; rm -f \"$f\""
        _ = try? await machine.collect(.exec(.init(arguments: ["/bin/sh", "-c", capture])), patience: 20)
        let scale = try await permission(.check, .screenRecording, on: machine).scale
        // The question comes a while after the picture, longer on a guest that has only just been set up.
        let deadline = ContinuousClock.now + .seconds(20)
        var isAsking = false
        while ContinuousClock.now < deadline, machine.state == .running {
            try await Task.sleep(for: .seconds(1))
            guard let image = try await machine.frame().image, let lines = try? await ScreenText.lines(in: image) else { continue }
            guard let place = MacAccessScreen.answerToPrompt(lines: lines, scale: scale) else {
                if isAsking { return }
                continue
            }
            isAsking = true
            try await click(place, on: machine)
        }
        guard !isAsking else {
            throw AccessError.failed("macOS in “\(machine.name)” keeps asking whether swiftvm-agent may record the screen. Choose Allow in the guest.")
        }
    }

    private func permission(
        _ action: GuestJob.Permission.Action, _ access: GuestJob.Permission.Access, on machine: VirtualMachine
    ) async throws -> GuestPermissionState {
        // Asking waits in the guest for System Settings to open, which a busy guest takes its time over.
        let said = try await machine.collect(.permission(.init(action: action, access: access == .accessibility ? nil : access)), patience: 45)
        guard let state = try? JSONDecoder().decode(GuestPermissionState.self, from: said) else {
            throw AccessError.failed("The guest tools in “\(machine.name)” gave an answer that couldn't be read.")
        }
        return state
    }

    /// How things stand, from guest tools that may only just be starting in their session.
    private func permissionState(
        _ access: GuestJob.Permission.Access, of machine: VirtualMachine, sessionPatience: Duration
    ) async throws -> GuestPermissionState {
        let deadline = ContinuousClock.now + sessionPatience
        while true {
            do {
                return try await permission(.check, access, on: machine)
            } catch GuestJobError.refused(let reason) {
                guard ContinuousClock.now < deadline, machine.state == .running else { throw GuestJobError.refused(reason) }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Looks until `condition` holds or the time is up, and returns what was seen last.
    private func waitForPermission(
        _ access: GuestJob.Permission.Access, on machine: VirtualMachine, for patience: Duration,
        until condition: (GuestPermissionState) -> Bool
    ) async throws -> GuestPermissionState {
        let deadline = ContinuousClock.now + patience
        while true {
            let state = try await permission(.check, access, on: machine)
            if condition(state) || ContinuousClock.now >= deadline { return state }
            try await Task.sleep(for: .milliseconds(300))
        }
    }
}

/// How the guest tools for macOS show in the guest's System Settings.
nonisolated enum MacGuestTools {
    /// The name on the list of what may read the screen: the program's, as the installer puts it there.
    static let listedName = "swiftvm-agent"
    /// Where the installer puts that program.
    static let path = "\(MacGuestAgent.directory)/\(listedName)"

    /// How far in from the window's right edge the middle of a line's switch is, in points: the
    /// window's margin, the list's own, and half the switch.
    static let switchInset = 49.0

    /// Where to click to turn the switch of a line: at the line's height, at the end of the list.
    /// Everything is in the display's pixels. `nil` if the guest's geometry can't be used.
    static func switchPlace(onLine line: CGRect, of window: CGRect, scale: Double) -> (x: Int, y: Int)? {
        // The scale and the window are the guest's word. Neither may make a conversion trap on this Mac.
        guard scale.isFinite, scale > 0, window.width.isFinite, window.height.isFinite,
              window.width > 0, window.height > 0, window.contains(line),
              let x = Int(exactly: (window.maxX - switchInset * scale).rounded()),
              let y = Int(exactly: line.midY.rounded()), window.contains(CGPoint(x: x, y: y))
        else { return nil }
        return (x, y)
    }
}
