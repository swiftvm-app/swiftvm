import Foundation

/// The conversation between the app and the agent that runs inside a guest.
///
/// It runs over the machine's socket device (virtio-vsock), so it needs no network in the guest. The agent
/// listens, the app connects. Both sides send one JSON object per line, and every object says what it is
/// in `type`. A side ignores the types and fields it doesn't know, so that an agent and an app of different
/// ages still get along; what they may use with each other is settled by the lower of the two `protocol`
/// numbers they exchange in their `hello` messages.
public enum GuestProtocol {
    /// The newest version of the protocol this build speaks.
    public static let version = 1
    /// The port in the guest that the agent listens on. It is below 1024, where only root may listen, so
    /// that the app knows who answers.
    public static let agentPort: UInt32 = 717
    /// The port in the guest that the agent takes ``GuestJob``s on, each on a connection of its own.
    /// Below 1024 like the agent's own, for the same reason.
    public static let jobPort: UInt32 = 718
    /// No message is longer than this, its line break included.
    public static let maximumLineLength = 256 * 1024
    /// The version of the agent for macOS guests that is built from these sources, as it reports it
    /// when it connects. The agent for Linux keeps its own, in its script.
    public static let macAgentVersion = "1.12"

    /// The time on this Mac, in nanoseconds since 1970, as the agent takes it for setting the guest's clock.
    public static func currentTimeInNanoseconds() -> Int64 {
        var time = timespec()
        clock_gettime(CLOCK_REALTIME, &time)
        return Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
    }
}

/// What an agent can do beyond what every agent does (set the clock, mount shared folders, shut down).
/// An agent names the ones it offers in its `hello`, and the app asks for nothing else.
public enum GuestFeature {
    /// Shares the clipboard: both sides send ``HostMessage/clipboard(text:)`` and
    /// ``AgentMessage/clipboard(text:)`` when text is copied, and the agent sends
    /// ``AgentMessage/clipboardRequest`` when it has a clipboard to fill.
    public static let clipboard = "clipboard"
    /// Shares copied files as well, by an agent that shares the clipboard: it sends
    /// ``AgentMessage/clipboardFiles(paths:)`` when files are copied, and takes
    /// ``HostMessage/clipboardFiles(copy:items:)`` once files copied on the Mac have arrived by a
    /// ``GuestJob/exec(_:)``, in the copy's folder under ``GuestClipboardFolder``.
    public static let clipboardFiles = "clipboard-files"
    /// Answers ``HostMessage/setTimeZone(id:identifier:)``.
    public static let timeZone = "time-zone"
    /// Takes ``GuestJob``s on ``GuestProtocol/jobPort``, and runs commands: ``GuestJob/exec(_:)``.
    public static let exec = "exec"
    /// Types text that the machine's own keyboard has no keys for: ``GuestJob/keys(_:)``.
    public static let input = "input"
    /// Reads the screen as a tree of its parts and acts on them: ``GuestJob/tree(_:)`` and
    /// ``GuestJob/element(_:)``.
    public static let accessibility = "accessibility"
    /// Says whether its system lets it do that, and helps the app to have it allowed:
    /// ``GuestJob/permission(_:)``. For systems that ask someone at the screen first.
    public static let permission = "permission"
    /// Does the same for recording the screen and for reading every file, which a ``GuestJob/permission(_:)``
    /// names as its ``GuestJob/Permission/access``.
    public static let fullAccess = "full-access"
    /// Locks its system against the Mac on ``HostMessage/lock(id:)``, and unlocks it again on
    /// ``HostMessage/unlock(id:user:password:)`` with an administrator's password. A locked system takes
    /// no ``GuestJob``s and lets nobody sign in over SSH without a password. The agent says whether it
    /// is locked in its `hello`.
    public static let lock = "lock"
    /// Takes files dragged in from the Mac: readies a drag of them in the guest on
    /// ``HostMessage/dropFiles(id:drop:items:)``, and calls it off on ``HostMessage/cancelDrop(id:drop:)``.
    /// The files arrive by a ``GuestJob/exec(_:)``, in the drop's folder under ``GuestDropFolder``.
    public static let fileDrop = "file-drop"
    /// Catches a drag of files that leaves the guest's screen for the Mac, on ``HostMessage/catchDrag(id:)``,
    /// and says what it drags with ``AgentMessage/draggedFiles(id:paths:)``. The Mac copies the files out
    /// by a ``GuestJob/exec(_:)``.
    public static let fileDragOut = "file-drag-out"

    /// The guest has a driver for a display whose size can change with the window. Said by agents in
    /// guests whose engine gives them a choice of display: Windows guests on QEMU.
    public static let resizableDisplay = "resizable-display"
    /// Fits the desktop to the size of the window it is shown in: ``HostMessage/displaySize(width:height:scale:)``.
    /// For desktops that don't take a new size from the display itself.
    public static let displaySize = "display-size"
    public static let acceleratedDisplay = "accelerated-display"
    /// The active Windows 3D driver can add a new target mode while the machine is running.
    public static let liveDisplayResize = "live-display-resize"
    /// Hands the pointer to the Mac to draw: the guest stops drawing it itself, and says what it is with
    /// ``AgentMessage/cursor(_:)``, so that it moves as the Mac's own does. Windows guests on QEMU, whose
    /// display drivers have no pointer of their own the Mac could move.
    public static let nativePointer = "native-pointer"
    /// Shows the guest's windows one by one on the Mac: reports them with ``AgentMessage/windows(_:)``
    /// while asked to with ``HostMessage/seamless(enabled:)``, brings one forward on
    /// ``HostMessage/activateWindow(_:)``, says what is under a point with ``HostMessage/hitTest(_:)``,
    /// and moves and resizes one with ``HostMessage/moveWindow(_:x:y:)`` and
    /// ``HostMessage/resizeWindow(_:x:y:width:height:)``.
    public static let seamless = "seamless"

    /// The features that are kinds of ``GuestJob``.
    public static let jobs = [exec, input, accessibility]
}

/// What an agent says about itself and its system when a connection opens.
public struct AgentHello: Codable, Sendable, Hashable {
    /// The newest version of the protocol the agent speaks.
    public var `protocol`: Int
    /// The agent's own version.
    public var agent: String
    public var system: GuestSystem
    public var hostName: String?
    /// The ``GuestFeature``s the agent offers. Names this build doesn't know are kept and ignored.
    public var features: [String]
    /// Whether the system is locked against the Mac. Only an agent that offers ``GuestFeature/lock``
    /// says so.
    public var locked: Bool

    public init(
        protocol: Int = GuestProtocol.version, agent: String, system: GuestSystem = GuestSystem(), hostName: String? = nil,
        features: [String] = [], locked: Bool = false
    ) {
        self.protocol = `protocol`
        self.agent = agent
        self.system = system
        self.hostName = hostName
        self.features = features
        self.locked = locked
    }

    private enum CodingKeys: String, CodingKey {
        case `protocol`, agent, system, hostName, features, locked
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        `protocol` = try container.decode(Int.self, forKey: .protocol)
        agent = try container.decode(String.self, forKey: .agent)
        system = try container.decodeIfPresent(GuestSystem.self, forKey: .system) ?? GuestSystem()
        hostName = try container.decodeIfPresent(String.self, forKey: .hostName)
        features = try container.decodeIfPresent([String].self, forKey: .features) ?? []
        locked = try container.decodeIfPresent(Bool.self, forKey: .locked) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(`protocol`, forKey: .protocol)
        try container.encode(agent, forKey: .agent)
        try container.encode(system, forKey: .system)
        try container.encodeIfPresent(hostName, forKey: .hostName)
        // An agent without any says nothing about them, as the agents did before there were features.
        if !features.isEmpty {
            try container.encode(features, forKey: .features)
        }
        if locked {
            try container.encode(locked, forKey: .locked)
        }
    }

    public func offers(_ feature: String) -> Bool {
        features.contains(feature)
    }
}

/// The operating system in a guest, in its own words.
public struct GuestSystem: Codable, Sendable, Hashable {
    /// The distribution's identifier, such as `ubuntu` (`ID` in a Linux system's os-release), or `macos`.
    public var id: String?
    /// The system's name without a version, such as `Ubuntu`.
    public var name: String?
    public var version: String?
    /// Name and version the way the system shows them, such as `Ubuntu 26.04.1 LTS`.
    public var prettyName: String?
    /// The system's build, where it has one apart from its version, such as `26A434` for macOS.
    public var build: String?
    public var kernel: String?
    public var architecture: String?

    public init(
        id: String? = nil, name: String? = nil, version: String? = nil, prettyName: String? = nil, build: String? = nil,
        kernel: String? = nil, architecture: String? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.prettyName = prettyName
        self.build = build
        self.kernel = kernel
        self.architecture = architecture
    }

    /// The best the guest offers to show a person: `Ubuntu 26.04.1 LTS`, or failing that `Ubuntu 26.04`.
    public var displayName: String? {
        if let prettyName, !prettyName.isEmpty { return prettyName }
        guard let name, !name.isEmpty else { return nil }
        guard let version, !version.isEmpty else { return name }
        return "\(name) \(version)"
    }
}

/// One of the guest's network interfaces that holds an address.
public struct GuestInterface: Codable, Sendable, Hashable {
    /// The interface's name in the guest, such as `enp0s1`.
    public var name: String
    /// Its hardware address, colon-separated.
    public var mac: String
    /// The addresses it holds, IPv4 and IPv6, without those that only work on the link itself.
    public var addresses: [String]

    public init(name: String, mac: String, addresses: [String]) {
        self.name = name
        self.mac = mac
        self.addresses = addresses
    }
}

/// Text that a guest or a script says of itself, made fit to show on this Mac.
public enum ShownText {
    /// `text` as one line, no longer than `limit`: without line breaks and control characters, and
    /// without the marks that turn the direction of the text around them, which could make a message
    /// read as something it doesn't say.
    public static func line(_ text: String, limit: Int) -> String {
        let breaks: Set<Unicode.GeneralCategory> = [.control, .lineSeparator, .paragraphSeparator]
        let kept = text.unicodeScalars.filter { scalar in
            !breaks.contains(scalar.properties.generalCategory) && !directionMarks.contains(scalar.value)
        }
        return String(String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces).prefix(limit))
    }

    private static let directionMarks: Set<UInt32> = Set([0x061C, 0x200E, 0x200F] + Array(0x202A...0x202E) + Array(0x2066...0x2069))
}

/// How a guest's setup script is doing: the one that was picked when the machine was created, a desktop
/// for example. The guest keeps a note of it, and its agent passes that on.
public struct GuestSetupStatus: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable, Hashable {
        /// The script runs once the system's own first-boot setup is over.
        case pending
        case running
        case finished
        /// The script stopped with an error, or never came to its end.
        case failed
    }

    public var state: State
    /// What the script sets up, as it calls itself.
    public var name: String?
    /// The step the script says it is at. For a script that failed, the one it failed at.
    public var step: String?

    /// The longest a name or a step is kept at. A guest can say anything; what is shown of it is short.
    public static let maximumTextLength = 120

    public init(state: State, name: String? = nil, step: String? = nil) {
        self.state = state
        self.name = name.flatMap(Self.shown)
        self.step = step.flatMap(Self.shown)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            state: try container.decode(State.self, forKey: .state),
            name: try container.decodeIfPresent(String.self, forKey: .name),
            step: try container.decodeIfPresent(String.self, forKey: .step)
        )
    }

    /// Whether the script is still to run or running.
    public var isUnderWay: Bool {
        state == .pending || state == .running
    }

    /// What a setup that is under way is called: `Setting up KDE Plasma`.
    public var title: String {
        name.map { "Setting up \($0)" } ?? "Setting up"
    }

    /// `text` as one short line, or `nil` if nothing is left of it.
    private static func shown(_ text: String) -> String? {
        let line = ShownText.line(text, limit: maximumTextLength)
        return line.isEmpty ? nil : line
    }
}

/// A window on the guest's screen, as an agent that offers ``GuestFeature/seamless`` reports it.
public struct GuestWindow: Codable, Sendable, Hashable, Identifiable {
    /// The guest's own name for the window, which it is brought forward by. It stays the same for as
    /// long as the window is open.
    public var id: Int64
    public var title: String
    /// Where the window is on the guest's screen, in its pixels from the top left corner, without the
    /// shadow around it.
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    /// A menu, a tooltip or another window without a title bar, which doesn't take the keyboard unless
    /// the guest gives it the keyboard.
    public var isPopup: Bool
    /// Fills the screen, and so has no rounded corners.
    public var isMaximized: Bool
    /// Has borders to make it larger or smaller by.
    public var isResizable: Bool
    /// The window in front, which has the guest's keyboard.
    public var isFocused: Bool

    /// The longest a title is kept at. A guest can say anything; what is shown of it is short.
    public static let maximumTitleLength = 200

    public init(
        id: Int64, title: String = "", x: Int, y: Int, width: Int, height: Int,
        isPopup: Bool = false, isMaximized: Bool = false, isResizable: Bool = false, isFocused: Bool = false
    ) {
        self.id = id
        self.title = ShownText.line(title, limit: Self.maximumTitleLength)
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.isPopup = isPopup
        self.isMaximized = isMaximized
        self.isResizable = isResizable
        self.isFocused = isFocused
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, x, y, width, height
        case isPopup = "popup", isMaximized = "maximized", isResizable = "resizable", isFocused = "focused"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(Int64.self, forKey: .id),
            title: try container.decodeIfPresent(String.self, forKey: .title) ?? "",
            x: try container.decode(Int.self, forKey: .x),
            y: try container.decode(Int.self, forKey: .y),
            width: try container.decode(Int.self, forKey: .width),
            height: try container.decode(Int.self, forKey: .height),
            isPopup: try container.decodeIfPresent(Bool.self, forKey: .isPopup) ?? false,
            isMaximized: try container.decodeIfPresent(Bool.self, forKey: .isMaximized) ?? false,
            isResizable: try container.decodeIfPresent(Bool.self, forKey: .isResizable) ?? false,
            isFocused: try container.decodeIfPresent(Bool.self, forKey: .isFocused) ?? false
        )
    }
}

/// The windows on a guest's screen, front to back, and the size of the screen they are on.
public struct GuestWindowList: Codable, Sendable, Hashable {
    /// The size of the guest's screen, in pixels.
    public var width: Int
    public var height: Int
    /// The windows that are shown, the one in front first.
    public var windows: [GuestWindow]

    /// The most windows that are taken from a guest. Each is a window on the Mac, and a guest that
    /// says it has thousands mustn't have the Mac open them all.
    public static let maximumWindows = 64

    public init(width: Int, height: Int, windows: [GuestWindow]) {
        self.width = width
        self.height = height
        self.windows = Array(windows.prefix(Self.maximumWindows))
    }

    private enum CodingKeys: String, CodingKey {
        case width, height, windows
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            width: try container.decode(Int.self, forKey: .width),
            height: try container.decode(Int.self, forKey: .height),
            windows: try container.decode([GuestWindow].self, forKey: .windows)
        )
    }
}

/// A point on the guest's screen that the app asks about, before it passes on a click there: whether the
/// click would take hold of a window's title bar, by which the Mac then moves its window itself.
public struct GuestHitTest: Codable, Sendable, Hashable {
    /// The app's own number for the question, which the answer repeats.
    public var request: Int
    /// The ``GuestWindow/id`` of the window the point is in on the Mac.
    public var window: Int64
    /// The point, in the guest's pixels from the top left corner of its screen.
    public var x: Int
    public var y: Int

    public init(request: Int, window: Int64, x: Int, y: Int) {
        self.request = request
        self.window = window
        self.x = x
        self.y = y
    }
}

/// What a ``GuestHitTest`` found.
public struct GuestHit: Codable, Sendable, Hashable {
    /// The ``GuestHitTest/request`` this answers.
    public var request: Int
    /// What is at the point: ``titleBar``, or anything else, which the click goes to as it is.
    public var area: String

    /// The part of the window it is moved by: Windows' own title bar, or one an app draws itself.
    public static let titleBar = "caption"

    public init(request: Int, area: String) {
        self.request = request
        self.area = area
    }
}

/// The pointer a guest hands to the Mac to draw, as the guest's system has it: its own shape, at the size
/// the guest's pixels have on the Mac.
public struct GuestCursor: Codable, Sendable, Hashable {
    public var width: Int
    public var height: Int
    /// The pixel of the shape that the pointer acts at, from its top left corner.
    public var hotspotX: Int
    public var hotspotY: Int
    /// Premultiplied `BGRA`, four bytes a pixel, row by row from the top, as Windows keeps alpha cursors.
    public var pixels: Data

    public init(width: Int, height: Int, hotspotX: Int, hotspotY: Int, pixels: Data) {
        self.width = width
        self.height = height
        self.hotspotX = hotspotX
        self.hotspotY = hotspotY
        self.pixels = pixels
    }

    /// The largest shape handed over, so its pixels fit in one message. Larger cursors stay guest-drawn.
    public static let maximumSide = 128

    /// Whether this is something that can be drawn: a guest can say anything, and a shape that doesn't
    /// match its pixels would be read past its end.
    public var isDrawable: Bool {
        width > 0 && height > 0 && width <= Self.maximumSide && height <= Self.maximumSide
            && pixels.count == width * height * 4
    }

    /// The hotspot within the shape, which a guest may put anywhere.
    public var clampedHotspot: (x: Int, y: Int) {
        (min(max(hotspotX, 0), width - 1), min(max(hotspotY, 0), height - 1))
    }
}

/// The agent's answer to a request.
public struct GuestRequestResult: Codable, Sendable, Hashable {
    /// The `id` of the request this answers.
    public var id: Int
    public var ok: Bool
    /// Why it didn't work, in the agent's words.
    public var error: String?

    public init(id: Int, ok: Bool, error: String? = nil) {
        self.id = id
        self.ok = ok
        self.error = error
    }
}

/// A message from the agent to the app.
public enum AgentMessage: Sendable, Hashable {
    /// The first message on every connection.
    case hello(AgentHello)
    /// The interfaces that hold addresses: once after `hello`, and again whenever they change.
    case addresses([GuestInterface])
    case result(GuestRequestResult)
    /// Text was copied in the guest. Only from an agent that offers ``GuestFeature/clipboard``.
    case clipboard(text: String)
    /// Files were copied in the guest, in place of text: the full paths of each. Only from an agent that
    /// offers ``GuestFeature/clipboardFiles``.
    case clipboardFiles(paths: [String])
    /// Someone has logged in at the guest's screen and has nothing from the Mac on their clipboard yet:
    /// the agent asks for what is on the Mac's. Nothing is kept in the guest for them in the meantime,
    /// so that what they get is what is on the Mac now, or nothing if it isn't shared any more.
    case clipboardRequest
    /// What a drag that came over the strips ``HostMessage/catchDrag(id:)`` put up drags: the full paths
    /// of the files and folders. Sent once for a catch, and only when a drag of files came. Only from an
    /// agent that offers ``GuestFeature/fileDragOut``.
    case draggedFiles(id: Int, paths: [String])
    /// How the guest's setup script is doing: once after `hello` in a guest that has one, and again
    /// whenever that changes.
    case setup(GuestSetupStatus)
    /// The windows on the guest's screen: once when the app asks for them, and again whenever they
    /// change. Only from an agent that offers ``GuestFeature/seamless``.
    case windows(GuestWindowList)
    /// What is at a point that the app asked about with ``HostMessage/hitTest(_:)``.
    case hit(GuestHit)
    /// The pointer the Mac is to draw, or `nil` to draw none: the guest hides it, or draws it itself, as
    /// on a secure desktop. Only from an agent that offers ``GuestFeature/nativePointer``, and only while
    /// the guest has handed it over with ``HostMessage/pointerHandoff(enabled:)``.
    case cursor(GuestCursor?)
    /// A kind of message this build doesn't know. It is ignored.
    case unknown(type: String)
}

/// A message from the app to the agent. Those with an `id` are requests, which the agent answers with a
/// ``GuestRequestResult`` of the same `id`.
public enum HostMessage: Sendable, Hashable {
    /// The first message on every connection, with the newest version of the protocol the app speaks.
    case hello(protocol: Int)
    /// Set the system's clock to this time, in nanoseconds since 1970.
    case setClock(id: Int, nanoseconds: Int64)
    /// Mount the shared folders (the virtio-fs device with this tag) unless they are mounted already.
    /// A machine on QEMU has a device for each folder instead, which `folders` names: each is mounted
    /// in `mountPoint` under the folder's name.
    case mountSharedFolders(id: Int, tag: String, mountPoint: String, folders: [SharedFolderDevice] = [])
    /// Shut the system down.
    case shutDown(id: Int)
    /// Give the system this time zone, named as in the time zone database (`Europe/Berlin`). Only to
    /// an agent that offers ``GuestFeature/timeZone``.
    case setTimeZone(id: Int, identifier: String)
    /// Text was copied on the Mac. Only to an agent that offers ``GuestFeature/clipboard``.
    case clipboard(text: String)
    /// Files were copied on the Mac, and have arrived in the copy's folder, named `copy` under
    /// ``GuestClipboardFolder`` in the home folder of whoever is logged in at the screen. Put the items in
    /// it on the clipboard, and delete the folders of the copies before: those whose names sort before
    /// `copy`, byte by byte. A copy that sorts after it may still be arriving. Only to an agent that offers
    /// ``GuestFeature/clipboardFiles``.
    case clipboardFiles(copy: String, items: [DroppedItem])
    /// The window the guest is shown in is this large, in pixels, at this many pixels to a point.
    /// Only to an agent that offers ``GuestFeature/displaySize``.
    case displaySize(width: Int, height: Int, scale: Double)
    /// Report the guest's windows with ``AgentMessage/windows(_:)``, or stop. While it does, the guest
    /// lets its windows take the whole screen: its taskbar isn't shown on the Mac. Only to an agent that
    /// offers ``GuestFeature/seamless``.
    case seamless(enabled: Bool)
    /// Bring the window with this ``GuestWindow/id`` to the front, and give it the keyboard. Only to an
    /// agent that offers ``GuestFeature/seamless``.
    case activateWindow(Int64)
    /// Say what is at a point of the screen with ``AgentMessage/hit(_:)``. Only to an agent that offers
    /// ``GuestFeature/seamless``.
    case hitTest(GuestHitTest)
    /// Have the guest stop drawing the pointer itself, so that the Mac draws what the agent says instead,
    /// at the speed of the Mac's own: `true` to hand it over, `false` to have the guest draw it again.
    /// Only to an agent that offers ``GuestFeature/nativePointer``.
    case pointerHandoff(enabled: Bool)
    /// Move the window with this ``GuestWindow/id`` so that its top left corner, without its shadow, is
    /// at this point of the screen. Only to an agent that offers ``GuestFeature/seamless``.
    case moveWindow(Int64, x: Int, y: Int)
    /// Move the window with this ``GuestWindow/id`` and give it a size, both without its shadow, as
    /// ``GuestWindow`` has them. Only to an agent that offers ``GuestFeature/seamless``.
    case resizeWindow(Int64, x: Int, y: Int, width: Int, height: Int)
    /// Lock the system against the Mac. Only to an agent that offers ``GuestFeature/lock``.
    case lock(id: Int)
    /// Unlock the system, if `password` is that of the account named `user`, or without a name of
    /// whoever is logged in at the screen, and that account administers the system. Only to an agent
    /// that offers ``GuestFeature/lock``.
    case unlock(id: Int, user: String?, password: String)
    /// Files are being dragged onto the guest's screen from the Mac. Ready a drag of them in the guest:
    /// make the drop's folder, named `drop` under ``GuestDropFolder`` in the home folder of whoever is
    /// logged in at the screen, with an empty file or folder in it for each item, which the files that
    /// arrive there take the place of. Then put up something over the screen that begins the drag of
    /// those items when the mouse button is next pressed on it, and answer once it is up. Only to an
    /// agent that offers ``GuestFeature/fileDrop``.
    case dropFiles(id: Int, drop: String, items: [DroppedItem])
    /// The drag of this drop's files is called off before they are dropped: see that letting go of the
    /// mouse button drops them nowhere, once the pointer has moved, and answer. Before the drag has begun,
    /// take down what was put up for it. Delete the drop's folder. Only to an agent that offers
    /// ``GuestFeature/fileDrop``.
    case cancelDrop(id: Int, drop: String)
    /// The guest's left mouse button is held and the pointer has moved: a drag may be on its way out of the
    /// guest, past an edge of its screen. Put up along each outer edge of the screen a strip a point or two
    /// wide that takes drags of files and shows nothing, and answer once the strips are up. The first time
    /// a drag of files comes over a strip, send ``AgentMessage/draggedFiles(id:paths:)`` with their paths;
    /// send nothing if none comes. Whatever is let go of over a strip is refused, so that the drag ends in
    /// the guest with nothing moved: the Mac lets go of the guest's button there once its own drag has
    /// taken over. Take the strips down once the button is let go of, at the latest a minute after
    /// answering, and when another catch comes. Only to an agent that offers ``GuestFeature/fileDragOut``.
    case catchDrag(id: Int)
    /// A kind of message this build doesn't know.
    case unknown(type: String)
}

/// A file or folder dragged or copied in from the Mac, by the name it has there.
public struct DroppedItem: Codable, Sendable, Hashable {
    /// A name, not a path: it has no slash, and isn't `.` or `..`.
    public var name: String
    public var isFolder: Bool

    public init(name: String, isFolder: Bool) {
        self.name = name
        self.isFolder = isFolder
    }

    /// Whether ``name`` names something in the drop's or the copy's folder, and nothing outside it.
    public var hasPlainName: Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 && !name.contains("/") && !name.contains("\0")
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case isFolder = "folder"
    }
}

/// Where the files dragged in from the Mac wait to be dropped, by system: a folder per drop in this folder
/// of the home folder of whoever is logged in at the screen. The agent and the app both go by these.
public enum GuestDropFolder {
    public static let macOS = "Library/Caches/SwiftVM/Drops"
    public static let linux = ".cache/swiftvm/drops"
    public static let windows = #"AppData\Local\SwiftVM\Drops"#

    /// Whether `drop` is the name of a drop, which a folder has: letters, digits and dashes, as in a UUID.
    public static func isDrop(_ drop: String) -> Bool {
        (1...64).contains(drop.utf8.count) && drop.utf8.allSatisfy { $0 == UInt8(ascii: "-") || ($0 < 128 && isalnum(Int32($0)) != 0) }
    }
}

/// Where the files copied on the Mac wait to be pasted, by system: a folder per copy in this folder of the
/// home folder of whoever is logged in at the screen, named as a drop's is. The agent and the app both go
/// by these.
public enum GuestClipboardFolder {
    public static let macOS = "Library/Caches/SwiftVM/Clipboard"
    public static let linux = ".cache/swiftvm/clipboard"
    public static let windows = #"AppData\Local\SwiftVM\Clipboard"#
}

// MARK: - Coding

private enum MessageKey: String, CodingKey {
    case type, id, `protocol`, interfaces, nanoseconds, tag, mountPoint, identifier, text, folders, width, height, scale
    case enabled, window, x, y, user, password, drop, items, copy, paths
}

/// A shared folder with a device of its own, as a Linux guest on QEMU has: a 9p device per folder.
public struct SharedFolderDevice: Codable, Sendable, Hashable {
    /// The device's tag, which the guest mounts it by.
    public var tag: String
    /// The name the folder has in the guest.
    public var name: String
    public var readOnly: Bool

    public init(tag: String, name: String, readOnly: Bool) {
        self.tag = tag
        self.name = name
        self.readOnly = readOnly
    }
}

extension AgentMessage: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: MessageKey.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "hello":
            self = .hello(try AgentHello(from: decoder))
        case "addresses":
            self = .addresses(try container.decode([GuestInterface].self, forKey: .interfaces))
        case "result":
            self = .result(try GuestRequestResult(from: decoder))
        case "clipboard":
            self = .clipboard(text: try container.decode(String.self, forKey: .text))
        case "clipboard-files":
            self = .clipboardFiles(paths: try container.decode([String].self, forKey: .paths))
        case "dragged-files":
            self = .draggedFiles(id: try container.decode(Int.self, forKey: .id), paths: try container.decode([String].self, forKey: .paths))
        case "clipboard-request":
            self = .clipboardRequest
        case "setup":
            // A state that a later agent may know and this build doesn't is no news to it.
            self = (try? GuestSetupStatus(from: decoder)).map(AgentMessage.setup) ?? .unknown(type: type)
        case "windows":
            self = .windows(try GuestWindowList(from: decoder))
        case "hit":
            self = .hit(try GuestHit(from: decoder))
        case "cursor":
            // A shape, or none: the fields of one are all there or it isn't a shape this build can draw.
            self = .cursor(try? GuestCursor(from: decoder))
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: MessageKey.self)
        switch self {
        case .hello(let hello):
            try container.encode("hello", forKey: .type)
            try hello.encode(to: encoder)
        case .addresses(let interfaces):
            try container.encode("addresses", forKey: .type)
            try container.encode(interfaces, forKey: .interfaces)
        case .result(let result):
            try container.encode("result", forKey: .type)
            try result.encode(to: encoder)
        case .clipboard(let text):
            try container.encode("clipboard", forKey: .type)
            try container.encode(text, forKey: .text)
        case .draggedFiles(let id, let paths):
            try container.encode("dragged-files", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(paths, forKey: .paths)
        case .clipboardFiles(let paths):
            try container.encode("clipboard-files", forKey: .type)
            try container.encode(paths, forKey: .paths)
        case .clipboardRequest:
            try container.encode("clipboard-request", forKey: .type)
        case .setup(let status):
            try container.encode("setup", forKey: .type)
            try status.encode(to: encoder)
        case .windows(let list):
            try container.encode("windows", forKey: .type)
            try list.encode(to: encoder)
        case .hit(let hit):
            try container.encode("hit", forKey: .type)
            try hit.encode(to: encoder)
        case .cursor(let cursor):
            try container.encode("cursor", forKey: .type)
            try cursor?.encode(to: encoder)
        case .unknown(let type):
            try container.encode(type, forKey: .type)
        }
    }
}

extension HostMessage: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: MessageKey.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "hello":
            self = .hello(protocol: try container.decode(Int.self, forKey: .protocol))
        case "set-clock":
            self = .setClock(
                id: try container.decode(Int.self, forKey: .id),
                nanoseconds: try container.decode(Int64.self, forKey: .nanoseconds)
            )
        case "mount-shared-folders":
            self = .mountSharedFolders(
                id: try container.decode(Int.self, forKey: .id),
                tag: try container.decode(String.self, forKey: .tag),
                mountPoint: try container.decode(String.self, forKey: .mountPoint),
                folders: try container.decodeIfPresent([SharedFolderDevice].self, forKey: .folders) ?? []
            )
        case "shut-down":
            self = .shutDown(id: try container.decode(Int.self, forKey: .id))
        case "set-time-zone":
            self = .setTimeZone(
                id: try container.decode(Int.self, forKey: .id),
                identifier: try container.decode(String.self, forKey: .identifier)
            )
        case "clipboard":
            self = .clipboard(text: try container.decode(String.self, forKey: .text))
        case "clipboard-files":
            self = .clipboardFiles(
                copy: try container.decode(String.self, forKey: .copy),
                items: try container.decode([DroppedItem].self, forKey: .items)
            )
        case "display-size":
            self = .displaySize(
                width: try container.decode(Int.self, forKey: .width),
                height: try container.decode(Int.self, forKey: .height),
                scale: try container.decode(Double.self, forKey: .scale)
            )
        case "seamless":
            self = .seamless(enabled: try container.decode(Bool.self, forKey: .enabled))
        case "activate-window":
            self = .activateWindow(try container.decode(Int64.self, forKey: .window))
        case "hit-test":
            self = .hitTest(try GuestHitTest(from: decoder))
        case "pointer-handoff":
            self = .pointerHandoff(enabled: try container.decode(Bool.self, forKey: .enabled))
        case "move-window":
            self = .moveWindow(
                try container.decode(Int64.self, forKey: .window),
                x: try container.decode(Int.self, forKey: .x),
                y: try container.decode(Int.self, forKey: .y)
            )
        case "resize-window":
            self = .resizeWindow(
                try container.decode(Int64.self, forKey: .window),
                x: try container.decode(Int.self, forKey: .x),
                y: try container.decode(Int.self, forKey: .y),
                width: try container.decode(Int.self, forKey: .width),
                height: try container.decode(Int.self, forKey: .height)
            )
        case "lock":
            self = .lock(id: try container.decode(Int.self, forKey: .id))
        case "unlock":
            self = .unlock(
                id: try container.decode(Int.self, forKey: .id),
                user: try container.decodeIfPresent(String.self, forKey: .user),
                password: try container.decode(String.self, forKey: .password)
            )
        case "drop-files":
            self = .dropFiles(
                id: try container.decode(Int.self, forKey: .id),
                drop: try container.decode(String.self, forKey: .drop),
                items: try container.decode([DroppedItem].self, forKey: .items)
            )
        case "cancel-drop":
            self = .cancelDrop(id: try container.decode(Int.self, forKey: .id), drop: try container.decode(String.self, forKey: .drop))
        case "catch-drag":
            self = .catchDrag(id: try container.decode(Int.self, forKey: .id))
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: MessageKey.self)
        switch self {
        case .hello(let version):
            try container.encode("hello", forKey: .type)
            try container.encode(version, forKey: .protocol)
        case .setClock(let id, let nanoseconds):
            try container.encode("set-clock", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(nanoseconds, forKey: .nanoseconds)
        case .mountSharedFolders(let id, let tag, let mountPoint, let folders):
            try container.encode("mount-shared-folders", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(tag, forKey: .tag)
            try container.encode(mountPoint, forKey: .mountPoint)
            // An agent that knows nothing of devices per folder never sees the word.
            if !folders.isEmpty {
                try container.encode(folders, forKey: .folders)
            }
        case .shutDown(let id):
            try container.encode("shut-down", forKey: .type)
            try container.encode(id, forKey: .id)
        case .setTimeZone(let id, let identifier):
            try container.encode("set-time-zone", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(identifier, forKey: .identifier)
        case .clipboard(let text):
            try container.encode("clipboard", forKey: .type)
            try container.encode(text, forKey: .text)
        case .clipboardFiles(let copy, let items):
            try container.encode("clipboard-files", forKey: .type)
            try container.encode(copy, forKey: .copy)
            try container.encode(items, forKey: .items)
        case .displaySize(let width, let height, let scale):
            try container.encode("display-size", forKey: .type)
            try container.encode(width, forKey: .width)
            try container.encode(height, forKey: .height)
            try container.encode(scale, forKey: .scale)
        case .seamless(let enabled):
            try container.encode("seamless", forKey: .type)
            try container.encode(enabled, forKey: .enabled)
        case .activateWindow(let window):
            // Not `id`, which would make it a request that the agent answers.
            try container.encode("activate-window", forKey: .type)
            try container.encode(window, forKey: .window)
        case .hitTest(let test):
            try container.encode("hit-test", forKey: .type)
            try test.encode(to: encoder)
        case .pointerHandoff(let enabled):
            try container.encode("pointer-handoff", forKey: .type)
            try container.encode(enabled, forKey: .enabled)
        case .moveWindow(let window, let x, let y):
            try container.encode("move-window", forKey: .type)
            try container.encode(window, forKey: .window)
            try container.encode(x, forKey: .x)
            try container.encode(y, forKey: .y)
        case .resizeWindow(let window, let x, let y, let width, let height):
            try container.encode("resize-window", forKey: .type)
            try container.encode(window, forKey: .window)
            try container.encode(x, forKey: .x)
            try container.encode(y, forKey: .y)
            try container.encode(width, forKey: .width)
            try container.encode(height, forKey: .height)
        case .lock(let id):
            try container.encode("lock", forKey: .type)
            try container.encode(id, forKey: .id)
        case .unlock(let id, let user, let password):
            try container.encode("unlock", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encodeIfPresent(user, forKey: .user)
            try container.encode(password, forKey: .password)
        case .dropFiles(let id, let drop, let items):
            try container.encode("drop-files", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(drop, forKey: .drop)
            try container.encode(items, forKey: .items)
        case .cancelDrop(let id, let drop):
            try container.encode("cancel-drop", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(drop, forKey: .drop)
        case .catchDrag(let id):
            try container.encode("catch-drag", forKey: .type)
            try container.encode(id, forKey: .id)
        case .unknown(let type):
            try container.encode(type, forKey: .type)
        }
    }
}

extension HostMessage {
    /// The `id` an answer to this message has to carry, if it is a request.
    public var requestID: Int? {
        switch self {
        case .setClock(let id, _), .mountSharedFolders(let id, _, _, _), .shutDown(let id), .setTimeZone(let id, _),
             .lock(let id), .unlock(let id, _, _), .dropFiles(let id, _, _), .cancelDrop(let id, _), .catchDrag(let id):
            id
        case .hello, .clipboard, .clipboardFiles, .displaySize, .seamless, .activateWindow, .hitTest, .pointerHandoff,
             .moveWindow, .resizeWindow, .unknown:
            nil
        }
    }
}

// MARK: - Lines

/// Turns messages into the lines of the protocol and back.
public enum GuestMessageCoding {
    /// The line for `message`, with its line break.
    public static func line<Message: Encodable>(for message: Message) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // A message is made of strings and numbers; there is nothing in one that can't be encoded.
        var data = (try? encoder.encode(message)) ?? Data("{}".utf8)
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// The message on `line`, or `nil` if the line isn't one this side can read.
    public static func message<Message: Decodable>(_ type: Message.Type = Message.self, from line: Data) -> Message? {
        try? JSONDecoder().decode(type, from: line)
    }

    /// The line that carries copied text, made by `message`, or `nil` when the text is too long for
    /// one. Such text simply isn't shared.
    public static func clipboardLine<Message: Encodable>(_ text: String, as message: (String) -> Message) -> Data? {
        // Written down, text only gets longer: what is too long as it is needs no writing down to tell.
        guard text.utf8.count < GuestProtocol.maximumLineLength else { return nil }
        return boundedLine(for: message(text))
    }

    /// The line that carries `message`, or `nil` when it is longer than a line may be.
    public static func boundedLine<Message: Encodable>(for message: Message) -> Data? {
        let line = line(for: message)
        return line.count < GuestProtocol.maximumLineLength ? line : nil
    }
}

/// Cuts the bytes that arrive on a connection into the lines of the protocol.
public struct GuestMessageFramer: Sendable {
    public struct LineTooLong: Error {}

    private var pending = Data()

    public init() {}

    /// Takes in bytes as they arrive and returns the lines they complete, without their line breaks.
    /// Empty lines are left out.
    ///
    /// Throws when a line grows beyond ``GuestProtocol/maximumLineLength``. Whatever is at the other end
    /// isn't speaking the protocol then, and the connection is of no further use.
    public mutating func receive(_ bytes: Data) throws -> [Data] {
        pending.append(bytes)
        var lines: [Data] = []
        while let lineBreak = pending.firstIndex(of: UInt8(ascii: "\n")) {
            let line = pending[pending.startIndex..<lineBreak]
            guard line.count < GuestProtocol.maximumLineLength else { throw LineTooLong() }
            if !line.isEmpty {
                lines.append(Data(line))
            }
            // A fresh copy of the rest, so that what has been handed out isn't kept alive with it.
            pending = Data(pending[pending.index(after: lineBreak)...])
        }
        guard pending.count < GuestProtocol.maximumLineLength else { throw LineTooLong() }
        return lines
    }
}
