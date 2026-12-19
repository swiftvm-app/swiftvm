import Foundation
import Testing
@testable import GuestChannel

@Suite struct GuestProtocolTests {
    private func text(_ message: HostMessage) -> String {
        String(decoding: GuestMessageCoding.line(for: message), as: UTF8.self)
    }

    private func decode(_ json: String) -> AgentMessage? {
        GuestMessageCoding.message(AgentMessage.self, from: Data(json.utf8))
    }

    @Test func theAppsMessagesAreOneJSONObjectPerLine() {
        // These are what the agent in a guest parses; changing one changes the protocol.
        #expect(text(.hello(protocol: 1)) == #"{"protocol":1,"type":"hello"}"# + "\n")
        #expect(text(.setClock(id: 7, nanoseconds: 1_790_000_000_123_456_789))
            == #"{"id":7,"nanoseconds":1790000000123456789,"type":"set-clock"}"# + "\n")
        #expect(text(.mountSharedFolders(id: 8, tag: "swiftvm", mountPoint: "/mnt/shared"))
            == #"{"id":8,"mountPoint":"/mnt/shared","tag":"swiftvm","type":"mount-shared-folders"}"# + "\n")
        // On QEMU, a device for each folder, mounted under the folder's name.
        let folder = SharedFolderDevice(tag: "swiftvm-1a2b3c4d", name: "Projects", readOnly: true)
        #expect(text(.mountSharedFolders(id: 8, tag: "swiftvm", mountPoint: "/mnt/shared", folders: [folder]))
            == #"{"folders":[{"name":"Projects","readOnly":true,"tag":"swiftvm-1a2b3c4d"}],"id":8,"mountPoint":"/mnt/shared","tag":"swiftvm","type":"mount-shared-folders"}"# + "\n")
        #expect(text(.shutDown(id: 9)) == #"{"id":9,"type":"shut-down"}"# + "\n")
        #expect(text(.setTimeZone(id: 10, identifier: "Europe/Berlin"))
            == #"{"id":10,"identifier":"Europe/Berlin","type":"set-time-zone"}"# + "\n")
        #expect(text(.clipboard(text: "two\nlines")) == #"{"text":"two\nlines","type":"clipboard"}"# + "\n")
        // Not a request: the size of a window changes many times, and nothing waits for an answer.
        #expect(text(.displaySize(width: 2400, height: 1496, scale: 2)) == #"{"height":1496,"scale":2,"type":"display-size","width":2400}"# + "\n")
        #expect(HostMessage.displaySize(width: 2400, height: 1496, scale: 2).requestID == nil)
    }

    @Test func onlyRequestsCarryAnID() {
        #expect(HostMessage.setClock(id: 1, nanoseconds: 2).requestID == 1)
        #expect(HostMessage.mountSharedFolders(id: 2, tag: "swiftvm", mountPoint: "/mnt/shared").requestID == 2)
        #expect(HostMessage.shutDown(id: 3).requestID == 3)
        #expect(HostMessage.setTimeZone(id: 4, identifier: "UTC").requestID == 4)
        #expect(HostMessage.hello(protocol: 1).requestID == nil)
        #expect(HostMessage.clipboard(text: "x").requestID == nil)
        #expect(HostMessage.unknown(type: "later").requestID == nil)
    }

    @Test func readsWhatAnAgentSends() {
        let hello = decode(#"{"type":"hello","protocol":1,"agent":"1.0","system":{"id":"ubuntu","name":"Ubuntu","version":"26.04","prettyName":"Ubuntu 26.04.1 LTS","kernel":"7.0.0-34-generic","architecture":"aarch64"},"hostName":"web"}"#)
        #expect(hello == .hello(AgentHello(
            protocol: 1, agent: "1.0",
            system: GuestSystem(
                id: "ubuntu", name: "Ubuntu", version: "26.04", prettyName: "Ubuntu 26.04.1 LTS",
                kernel: "7.0.0-34-generic", architecture: "aarch64"
            ),
            hostName: "web"
        )))

        let addresses = decode(#"{"type":"addresses","interfaces":[{"name":"enp0s1","mac":"02:1a:2b:3c:4d:5e","addresses":["192.168.232.11","fd00::1"]}]}"#)
        #expect(addresses == .addresses([
            GuestInterface(name: "enp0s1", mac: "02:1a:2b:3c:4d:5e", addresses: ["192.168.232.11", "fd00::1"]),
        ]))

        #expect(decode(#"{"type":"result","id":3,"ok":true}"#) == .result(GuestRequestResult(id: 3, ok: true)))
        #expect(decode(#"{"type":"result","id":4,"ok":false,"error":"mount: unknown filesystem type"}"#)
            == .result(GuestRequestResult(id: 4, ok: false, error: "mount: unknown filesystem type")))

        #expect(decode(#"{"type":"clipboard","text":"copied in the guest"}"#) == .clipboard(text: "copied in the guest"))
        #expect(decode(#"{"type":"clipboard-request"}"#) == .clipboardRequest)
        #expect(String(decoding: GuestMessageCoding.line(for: AgentMessage.clipboardRequest), as: UTF8.self) == #"{"type":"clipboard-request"}"# + "\n")
    }

    @Test func anAgentSaysWhatElseItCanDo() {
        let hello = decode(#"{"type":"hello","protocol":1,"agent":"1.0","system":{"id":"macos","name":"macOS","version":"27.0.1","prettyName":"macOS 27.0.1","build":"26A434","kernel":"27.0.0","architecture":"arm64"},"features":["clipboard","time-zone","something-later"]}"#)
        guard case .hello(let said) = hello else {
            Issue.record("not a hello")
            return
        }
        #expect(said.system.build == "26A434")
        #expect(said.system.displayName == "macOS 27.0.1")
        #expect(said.offers(GuestFeature.clipboard))
        #expect(said.offers(GuestFeature.timeZone))
        #expect(!said.offers("drag-and-drop"))
        // What this build doesn't know is kept, for whoever passes the hello on.
        #expect(said.features == ["clipboard", "time-zone", "something-later"])

        // An agent that says nothing about it offers nothing more, and its hello reads as it always did.
        let plain = AgentHello(agent: "1.0", system: GuestSystem(id: "ubuntu"))
        #expect(!plain.offers(GuestFeature.clipboard))
        let line = String(decoding: GuestMessageCoding.line(for: AgentMessage.hello(plain)), as: UTF8.self)
        #expect(line == #"{"agent":"1.0","protocol":1,"system":{"id":"ubuntu"},"type":"hello"}"# + "\n")
    }

    @Test func aGuestIsLockedAndUnlockedWithRequests() {
        // What the agent in a guest parses; changing one changes the protocol.
        #expect(text(.lock(id: 11)) == #"{"id":11,"type":"lock"}"# + "\n")
        #expect(text(.unlock(id: 12, user: "user", password: "pass word")) == #"{"id":12,"password":"pass word","type":"unlock","user":"user"}"# + "\n")
        // Without an account, the guest takes whoever is logged in at its screen.
        #expect(text(.unlock(id: 13, user: nil, password: "p")) == #"{"id":13,"password":"p","type":"unlock"}"# + "\n")
        #expect(HostMessage.lock(id: 11).requestID == 11)
        #expect(HostMessage.unlock(id: 12, user: nil, password: "p").requestID == 12)

        // An agent that can lock says whether it is. One from before that says nothing, and isn't.
        #expect(decode(#"{"type":"hello","protocol":1,"agent":"1.8","features":["lock"],"locked":true}"#)
            == .hello(AgentHello(agent: "1.8", features: [GuestFeature.lock], locked: true)))
        #expect(decode(#"{"type":"hello","protocol":1,"agent":"1.7","features":["exec"]}"#)
            == .hello(AgentHello(agent: "1.7", features: [GuestFeature.exec], locked: false)))
    }

    @Test func filesAreDroppedWithRequests() {
        // What the agent in a guest parses; changing one changes the protocol.
        let items = [DroppedItem(name: "a b.txt", isFolder: false), DroppedItem(name: "Pictures", isFolder: true)]
        #expect(text(.dropFiles(id: 14, drop: "d1", items: items))
            == #"{"drop":"d1","id":14,"items":[{"folder":false,"name":"a b.txt"},{"folder":true,"name":"Pictures"}],"type":"drop-files"}"# + "\n")
        #expect(text(.cancelDrop(id: 15, drop: "d1")) == #"{"drop":"d1","id":15,"type":"cancel-drop"}"# + "\n")
        #expect(HostMessage.dropFiles(id: 14, drop: "d1", items: items).requestID == 14)
        #expect(HostMessage.cancelDrop(id: 15, drop: "d1").requestID == 15)

        // What arrives is put in the drop's folder by its name, and nowhere else.
        #expect(DroppedItem(name: "notes.txt", isFolder: false).hasPlainName)
        for name in ["", ".", "..", "a/b", "../x", "a\u{0}b"] {
            #expect(!DroppedItem(name: name, isFolder: false).hasPlainName)
        }
        #expect(GuestDropFolder.isDrop(UUID().uuidString.lowercased()))
        #expect(!GuestDropFolder.isDrop("../x"))
        #expect(!GuestDropFolder.isDrop(""))
    }

    @Test func copiedTextThatIsTooLongForAMessageIsNotOne() throws {
        let fits = String(repeating: "a", count: 200_000)
        let line = try #require(GuestMessageCoding.clipboardLine(fits, as: HostMessage.clipboard(text:)))
        #expect(GuestMessageCoding.message(HostMessage.self, from: line.dropLast()) == .clipboard(text: fits))
        var framer = GuestMessageFramer()
        #expect(try framer.receive(line).count == 1)

        #expect(GuestMessageCoding.clipboardLine(String(repeating: "a", count: GuestProtocol.maximumLineLength), as: HostMessage.clipboard(text:)) == nil)
        // Line breaks take two bytes each when they are written down: short enough as text, too long as a line.
        let breaks = String(repeating: "\n", count: GuestProtocol.maximumLineLength / 2)
        #expect(GuestMessageCoding.clipboardLine(breaks, as: AgentMessage.clipboard(text:)) == nil)
        #expect(GuestMessageCoding.clipboardLine("", as: AgentMessage.clipboard(text:)) != nil)
    }

    @Test func readsHowAGuestsSetupIsDoing() {
        #expect(decode(#"{"type":"setup","state":"running","name":"KDE Plasma","step":"Installing KDE Plasma"}"#)
            == .setup(GuestSetupStatus(state: .running, name: "KDE Plasma", step: "Installing KDE Plasma")))
        #expect(decode(#"{"type":"setup","state":"pending","name":"Xfce"}"#) == .setup(GuestSetupStatus(state: .pending, name: "Xfce")))
        #expect(decode(#"{"type":"setup","state":"finished"}"#) == .setup(GuestSetupStatus(state: .finished)))
        #expect(GuestSetupStatus(state: .pending).isUnderWay)
        #expect(GuestSetupStatus(state: .running).isUnderWay)
        #expect(!GuestSetupStatus(state: .finished).isUnderWay)
        #expect(!GuestSetupStatus(state: .failed).isUnderWay)

        // A state from a later agent is no news to this build, and a setup without one isn't one.
        #expect(decode(#"{"type":"setup","state":"paused","name":"Xfce"}"#) == .unknown(type: "setup"))
        #expect(decode(#"{"type":"setup","name":"Xfce"}"#) == .unknown(type: "setup"))

        // A guest can say anything. What is kept of it is one short line.
        let long = String(repeating: "x", count: 500)
        guard case .setup(let status) = decode(#"{"type":"setup","state":"failed","name":"Two\nlines\u001b[31m","step":"\#(long)"}"#) else {
            Issue.record("a setup with odd text in it isn't read")
            return
        }
        #expect(status.name == "Twolines[31m")
        #expect(status.step?.count == GuestSetupStatus.maximumTextLength)
        #expect(decode(#"{"type":"setup","state":"running","name":"  ","step":"\t"}"#) == .setup(GuestSetupStatus(state: .running)))
    }

    @Test func whatAGuestSaysIsShownAsOnePlainLine() {
        #expect(ShownText.line("  KDE Plasma \n", limit: 60) == "KDE Plasma")
        #expect(ShownText.line("one\r\ntwo\u{2028}three\u{7}", limit: 60) == "onetwothree")
        #expect(ShownText.line(String(repeating: "é", count: 80), limit: 60).count == 60)
        // Marks that turn the text around them could make a message read as something it doesn't say.
        #expect(ShownText.line("safe\u{202E}txt.exe", limit: 60) == "safetxt.exe")
        #expect(ShownText.line("\u{2066}a\u{2069}\u{200F}b\u{061C}", limit: 60) == "ab")
        // Other scripts and what joins an emoji together are text like any other.
        #expect(ShownText.line("デスクトップ 👩‍💻", limit: 60) == "デスクトップ 👩‍💻")
        #expect(ShownText.line("\u{1B}\t ", limit: 60).isEmpty)
    }

    @Test func aNewerAgentIsStillUnderstood() {
        // Kinds of message and fields that came later are passed over, not held against the agent.
        #expect(decode(#"{"type":"screen","width":1920}"#) == .unknown(type: "screen"))
        #expect(decode(#"{"type":"hello","protocol":3,"agent":"2.4","uptime":12,"system":{"name":"Fedora Linux","variant":"Server"}}"#)
            == .hello(AgentHello(protocol: 3, agent: "2.4", system: GuestSystem(name: "Fedora Linux"))))
        // A hello that says nothing about the system is one all the same.
        #expect(decode(#"{"type":"hello","protocol":1,"agent":"1.0"}"#) == .hello(AgentHello(agent: "1.0")))
    }

    @Test func whatIsNotAMessageIsNotRead() {
        #expect(decode("") == nil)
        #expect(decode("SSH-2.0-OpenSSH_10.2") == nil)
        #expect(decode(#"["type","hello"]"#) == nil)
        #expect(decode(#"{"protocol":1}"#) == nil)
        // A hello has to say which protocol it speaks.
        #expect(decode(#"{"type":"hello","agent":"1.0"}"#) == nil)
        #expect(decode(#"{"type":"result","ok":true}"#) == nil)
    }

    @Test func messagesSurviveARoundTrip() throws {
        let fromTheApp: [HostMessage] = [
            .hello(protocol: 1), .setClock(id: 1, nanoseconds: .max), .mountSharedFolders(id: 2, tag: "swiftvm", mountPoint: "/mnt/a b"),
            .shutDown(id: 3), .setTimeZone(id: 4, identifier: "America/Argentina/Buenos_Aires"),
            .clipboard(text: "Über “quotes”\n\ttab \u{1F642} \\ / \u{0}"), .unknown(type: "later"),
            .seamless(enabled: true), .activateWindow(.max),
            .hitTest(GuestHitTest(request: 7, window: 197_402, x: -8, y: 40)), .moveWindow(197_402, x: -300, y: 12),
            .resizeWindow(197_402, x: -300, y: 12, width: 1200, height: 800), .pointerHandoff(enabled: true),
            .dropFiles(id: 5, drop: "d", items: [DroppedItem(name: "Über “x”", isFolder: true)]), .cancelDrop(id: 6, drop: "d"),
        ]
        for message in fromTheApp {
            #expect(GuestMessageCoding.message(HostMessage.self, from: GuestMessageCoding.line(for: message).dropLast()) == message)
        }
        let fromTheAgent: [AgentMessage] = [
            .hello(AgentHello(agent: "1.0", system: GuestSystem(id: "debian", prettyName: "Debian GNU/Linux 13 (trixie)"), hostName: "db")),
            .addresses([]), .addresses([GuestInterface(name: "eth0", mac: "02:00:00:00:00:01", addresses: ["10.0.0.2"])]),
            .hello(AgentHello(agent: "1.0", system: GuestSystem(id: "macos", build: "26A434"), features: [GuestFeature.clipboard])),
            .result(GuestRequestResult(id: 5, ok: false, error: "Line one\nline “two”")),
            .clipboard(text: "one\r\ntwo\u{2028}three"), .clipboardRequest, .unknown(type: "later"),
            .setup(GuestSetupStatus(state: .running, name: "GNOME", step: "Installing “GNOME”")), .setup(GuestSetupStatus(state: .failed)),
            .windows(GuestWindowList(width: 1920, height: 1080, windows: [])),
            .windows(GuestWindowList(width: 1920, height: 1080, windows: [
                GuestWindow(id: 9, title: "Start", x: 600, y: 200, width: 700, height: 800, isPopup: true, isMaximized: true, isResizable: true, isFocused: true),
            ])),
            .hit(GuestHit(request: 7, area: GuestHit.titleBar)),
            .cursor(nil),
            .cursor(GuestCursor(width: 2, height: 1, hotspotX: 1, hotspotY: 0, pixels: Data([0, 0, 255, 255, 255, 255, 255, 128]))),
        ]
        for message in fromTheAgent {
            let line = GuestMessageCoding.line(for: message)
            // Whatever is in a message, it stays on one line.
            #expect(line.filter { $0 == UInt8(ascii: "\n") }.count == 1)
            #expect(GuestMessageCoding.message(AgentMessage.self, from: line.dropLast()) == message)
        }
    }

    @Test func seamlessModeIsAskedForWithoutRequests() {
        // What the agent for Windows parses. Neither is a request: a window's id is not a request's.
        #expect(text(.seamless(enabled: true)) == #"{"enabled":true,"type":"seamless"}"# + "\n")
        #expect(text(.activateWindow(197_402)) == #"{"type":"activate-window","window":197402}"# + "\n")
        #expect(HostMessage.seamless(enabled: false).requestID == nil)
        #expect(HostMessage.activateWindow(5).requestID == nil)
    }

    @Test func handsThePointerOverWithoutRequests() {
        // What the agent for Windows parses. A handoff neither waits for an answer nor carries an id.
        #expect(text(.pointerHandoff(enabled: true)) == #"{"enabled":true,"type":"pointer-handoff"}"# + "\n")
        #expect(text(.pointerHandoff(enabled: false)) == #"{"enabled":false,"type":"pointer-handoff"}"# + "\n")
        #expect(HostMessage.pointerHandoff(enabled: true).requestID == nil)
    }

    @Test func readsThePointerAGuestHandsOver() throws {
        // A shape as the agent for Windows sends one: premultiplied BGRA.
        let shape = decode(##"{"type":"cursor","width":2,"height":1,"hotspotX":1,"hotspotY":0,"pixels":"AAD///8A//8="}"##)
        #expect(shape == .cursor(GuestCursor(
            width: 2, height: 1, hotspotX: 1, hotspotY: 0, pixels: Data([0, 0, 255, 255, 255, 0, 255, 255])
        )))
        // No pointer to draw: the guest hides it, or draws it itself.
        #expect(decode(##"{"type":"cursor"}"##) == .cursor(nil))
        // A shape without one of its parts is no shape, and no pointer is drawn rather than half of one.
        #expect(decode(##"{"type":"cursor","width":2,"height":1,"hotspotX":0,"hotspotY":0}"##) == .cursor(nil))
        // A shape whose pixels aren't its size is drawn as nothing either.
        #expect(!GuestCursor(width: 4, height: 4, hotspotX: 0, hotspotY: 0, pixels: Data([0, 0, 0, 255])).isDrawable)
        #expect(GuestCursor(width: 2, height: 1, hotspotX: 1, hotspotY: 0, pixels: Data(repeating: 0, count: 8)).isDrawable)
        let side = GuestCursor.maximumSide
        let largest = GuestCursor(width: side, height: side, hotspotX: 0, hotspotY: 0, pixels: Data(repeating: 255, count: side * side * 4))
        let line = GuestMessageCoding.line(for: AgentMessage.cursor(largest))
        #expect(line.count <= GuestProtocol.maximumLineLength)
        var framer = GuestMessageFramer()
        #expect(try framer.receive(line).count == 1)
        #expect(decode(String(decoding: line, as: UTF8.self)) == .cursor(largest))
        #expect(!GuestCursor(width: Int.max, height: Int.max, hotspotX: 0, hotspotY: 0, pixels: Data()).isDrawable)
        // A hotspot a guest puts outside its shape is brought inside.
        #expect(GuestCursor(width: 4, height: 4, hotspotX: 9, hotspotY: -2, pixels: Data(repeating: 0, count: 64)).clampedHotspot == (3, 0))
    }

    @Test func readsTheGuestsWindows() throws {
        let message = decode(#"{"type":"windows","width":3024,"height":1890,"windows":[{"id":197402,"title":"Notepad","x":-8,"y":40,"width":1200,"height":800,"focused":true},{"id":65890,"title":"","x":100,"y":200,"width":300,"height":400,"popup":true,"maximized":false,"shadow":2}]}"#)
        #expect(message == .windows(GuestWindowList(width: 3024, height: 1890, windows: [
            GuestWindow(id: 197_402, title: "Notepad", x: -8, y: 40, width: 1200, height: 800, isFocused: true),
            GuestWindow(id: 65890, x: 100, y: 200, width: 300, height: 400, isPopup: true),
        ])))
        // A title is shown on the Mac, as one short line.
        let window = try JSONDecoder().decode(GuestWindow.self, from: Data(#"{"id":1,"title":"‮evil\nname","x":0,"y":0,"width":1,"height":1}"#.utf8))
        #expect(window.title == "evilname")
        // However many windows a guest says it has, the Mac opens no more than so many.
        let many = (0..<1000).map { #"{"id":\#($0),"x":0,"y":0,"width":10,"height":10}"# }.joined(separator: ",")
        guard case .windows(let list) = decode(#"{"type":"windows","width":10,"height":10,"windows":["# + many + "]}") else {
            Issue.record("not a window list")
            return
        }
        #expect(list.windows.count == GuestWindowList.maximumWindows)
        // A window that doesn't say where it is isn't one.
        #expect(decode(#"{"type":"windows","width":10,"height":10,"windows":[{"id":1,"title":"x"}]}"#) == nil)
    }

    @Test func aSystemIsShownByItsOwnName() {
        #expect(GuestSystem(name: "Ubuntu", version: "26.04", prettyName: "Ubuntu 26.04.1 LTS").displayName == "Ubuntu 26.04.1 LTS")
        #expect(GuestSystem(name: "Ubuntu", version: "26.04").displayName == "Ubuntu 26.04")
        #expect(GuestSystem(name: "Arch Linux", version: "").displayName == "Arch Linux")
        #expect(GuestSystem(prettyName: "", kernel: "6.12").displayName == nil)
    }

    @Test func theClockIsReadInNanoseconds() {
        let now = GuestProtocol.currentTimeInNanoseconds()
        #expect(abs(Double(now) / 1e9 - Date().timeIntervalSince1970) < 1)
    }
}

@Suite struct GuestMessageFramerTests {
    @Test func cutsBytesIntoLinesHoweverTheyArrive() throws {
        var framer = GuestMessageFramer()
        #expect(try framer.receive(Data(#"{"type":"he"#.utf8)) == [])
        #expect(try framer.receive(Data("llo\"}\n{\"type\":\"a\"}\n\n{\"ty".utf8)) == [Data(#"{"type":"hello"}"#.utf8), Data(#"{"type":"a"}"#.utf8)])
        #expect(try framer.receive(Data()) == [])
        #expect(try framer.receive(Data("pe\":\"b\"}\n".utf8)) == [Data(#"{"type":"b"}"#.utf8)])
        #expect(try framer.receive(Data("\n\n".utf8)) == [])
    }

    @Test func givesUpOnALineThatNeverEnds() throws {
        var framer = GuestMessageFramer()
        let chunk = Data(repeating: UInt8(ascii: "x"), count: GuestProtocol.maximumLineLength / 2)
        #expect(try framer.receive(chunk) == [])
        #expect(throws: GuestMessageFramer.LineTooLong.self) { try framer.receive(chunk) }

        // Arriving in one piece with its line break doesn't make an oversized line any more welcome.
        var other = GuestMessageFramer()
        var line = Data(repeating: UInt8(ascii: "x"), count: GuestProtocol.maximumLineLength)
        line.append(UInt8(ascii: "\n"))
        #expect(throws: GuestMessageFramer.LineTooLong.self) { try other.receive(line) }
    }

    @Test func aLongLineWithinTheLimitComesThrough() throws {
        var framer = GuestMessageFramer()
        var line = Data(repeating: UInt8(ascii: "x"), count: GuestProtocol.maximumLineLength - 1)
        line.append(UInt8(ascii: "\n"))
        #expect(try framer.receive(line).map(\.count) == [GuestProtocol.maximumLineLength - 1])
    }
}
