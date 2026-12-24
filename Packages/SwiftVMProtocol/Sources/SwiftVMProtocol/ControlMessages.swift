import Foundation

/// A request sent to the running app over its control socket (one JSON document per line).
public struct ControlRequest: Codable, Sendable, Equatable {
    public enum Command: String, Codable, Sendable, CaseIterable {
        case hello
        case list
        /// Follow the initial library snapshot with one StateEvent per line.
        case subscribe
        case start
        /// Ask the guest to shut down. Only a noninteractive request waits for it to stop.
        case stop
        /// One selected graceful request, without fallback or repetition. Older apps must reject it.
        case shutdownOnce = "shutdown-once"
        case forceStop = "force-stop"
        case suspend
        case pause
        case resume
        case restart
        /// Show the machine's window.
        case open
        case create
        /// Creation with an explicit SSH identity. Older apps must reject instead of selecting their
        /// usual identity after ignoring the new parameters.
        case createWithSSHIdentity = "create-with-ssh-identity"
        case delete
        /// Quit the app. Refused while a machine is running, and while one is being created unless
        /// ``ControlRequest/cancelsCreations`` is set.
        case quit
        /// Throw away a suspended machine's saved memory, so that it starts up fresh.
        case discardState = "discard-state"
        /// Share a host folder with the machine (applies to a running guest immediately).
        case share
        case unshare
        /// Everything the app knows about one machine.
        case info
        /// Plug a disc or disk image in as a USB drive (applies to a running guest immediately).
        case attach
        case eject
        /// Grow the machine's disk.
        case resize
        /// Keep the disk of a machine that is shut down compressed or not, as ``ControlRequest/isOn`` says.
        case compression
        /// Make a copy of a machine that is shut down.
        case clone
        /// Require native copy-on-write cloning. A distinct command makes older apps refuse instead
        /// of ignoring a new request field and falling back to a full copy.
        case cloneCopyOnWrite = "clone-cow"
        /// Move a machine that is shut down into the folder ``ControlRequest/location``, which may be on
        /// another disk.
        case move
        case snapshot
        case snapshots
        case revert
        case deleteSnapshot = "delete-snapshot"
        /// Give a snapshot the name in ``ControlRequest/name``.
        case renameSnapshot = "rename-snapshot"
        /// The templates there are to make a machine from.
        case templates
        /// Save a machine as a template, under the name in ``ControlRequest/name``: as it is now, for
        /// which it has to be shut down, or as it was at ``ControlRequest/snapshot``.
        case saveTemplate = "save-template"
        case deleteTemplate = "delete-template"
        /// Give a template the name in ``ControlRequest/name``.
        case renameTemplate = "rename-template"
        /// Forward a port on this Mac to a port in the machine.
        case forward
        case unforward
        /// Attach to the machine's serial console. After the answer, the connection carries the console's
        /// bytes in both directions until either side closes it.
        case console
        /// Connect to ``ControlRequest/port`` in the guest over the machine's socket device (virtio-vsock),
        /// which needs no network. After the answer, the connection carries that conversation.
        case vsock
        /// Plug the machine's network cable in, or pull it.
        case plug
        case unplug
        /// List the host interfaces available for bridged networking.
        case networkInterfaces = "network-interfaces"
        /// Select `shared` or `bridged` networking, or set the MAC address, for a stopped machine.
        case network
        /// Install the guest tools in a running guest: over SSH, or with ``ControlRequest/usesDisc`` by
        /// plugging in the guest tools disc for someone to install from inside the guest.
        case installTools = "install-tools"
        /// Turn sharing the clipboard with the machine on or off, as ``ControlRequest/isOn`` says.
        case shareClipboard = "share-clipboard"
        /// The USB devices this Mac has given the app, and which machine has each.
        case usbList = "usb-list"
        /// Hand the USB device named by ``ControlRequest/usbDevice`` to a running machine.
        case usbAttach = "usb-attach"
        /// Give it back to this Mac.
        case usbDetach = "usb-detach"
        /// Have a machine take that USB device by itself whenever both are there, or stop, as
        /// ``ControlRequest/isOn`` says.
        case usbAuto = "usb-auto"
        /// The setup scripts a new Linux machine can be made with, the app's and the user's, or with
        /// ``ControlRequest/system`` only those written for that system.
        case scripts
        /// Wait until the machine's guest tools answer, which is when it can be given jobs. For at most
        /// ``ControlRequest/timeout`` seconds.
        case wait
        /// Have the guest tools do ``ControlRequest/job`` in the guest: run a command, or read and act on
        /// what is on the screen. After the answer, the connection carries the job's frames.
        case job
        /// Do ``ControlRequest/control`` on the machine's desktop. After the answer, the connection carries
        /// a ``ControlOutcome`` in frames.
        case control
        /// Let the machine be given jobs or be controlled or not, as ``ControlRequest/isOn`` says.
        case automation
        /// Lock the machine's guest against this Mac, or unlock it with ``ControlRequest/password``, as
        /// ``ControlRequest/isOn`` says.
        case lock
        /// Have a macOS guest let its guest tools read the screen, by answering its question with
        /// ``ControlRequest/password``.
        case allowAccessibility = "allow-accessibility"
        /// Run the GitHub Actions jobs of the repositories in ``ControlRequest/runner``. After the answer,
        /// the connection carries a ``RunnerEvent`` per line, and ``RunnerInstruction``s back. Hanging up
        /// ends the jobs.
        case serveRunners = "serve-runners"
        /// Run the jobs of the repository in ``ControlRequest/runner`` in the background from now on, or
        /// give the one that is added these settings.
        case addRunner = "add-runner"
        /// Stop doing so. A job that is running finishes.
        case removeRunner = "remove-runner"
        /// Start building the template that ``RunnerRequest/image`` asks for. How that goes is in the host's
        /// state.
        case makeRunnerImage = "make-runner-image"

        case createFromForm = "create-from-form"
        case distributions
        case scriptCatalog = "script-catalog"
        case readSetupScript = "read-setup-script"
        case saveSetupScript = "save-setup-script"
        case makeScriptsDirectory = "make-scripts-directory"
        case validateSetup = "validate-setup"
        case restoreImage = "restore-image"
        case detectWindowsISO = "detect-windows-iso"
        case inspectWindowsISO = "inspect-windows-iso"
        case nameAvailable = "name-available"
        case validateAccount = "validate-account"
        case configure
        case startRecovery = "start-recovery"
        case restartAtWindowSize = "restart-at-window-size"
        case addMachine = "add-machine"
        case forgetMachine = "forget-machine"
        case dismissMessage = "dismiss-message"
        case dismissCreation = "dismiss-creation"
        case cancelMove = "cancel-move"
        case cancelConversion = "cancel-conversion"
        case cancelTemplateSave = "cancel-template-save"
        case installToolsAutomatically = "install-tools-automatically"
        case quitDecision = "quit-decision"
        case setMachinesDirectory = "set-machines-directory"
        case setTemplatesDirectory = "set-templates-directory"
        case setDownloadsDirectory = "set-downloads-directory"
        case setDeletesMachinesPermanently = "set-deletes-machines-permanently"
        case setPrefersDXMT = "set-prefers-dxmt"
        case setSSHInclude = "set-ssh-include"
        case refreshGraphics = "refresh-graphics"
        case installD3DMetal = "install-d3dmetal"
        case removeD3DMetal = "remove-d3dmetal"
        case installRosetta = "install-rosetta"
    }

    public struct ForwardParameters: Codable, Sendable, Equatable {
        public var hostPort: UInt16
        /// `nil` means the same port as on the host.
        public var guestPort: UInt16?
        public var udp: Bool
        /// Accept connections from other devices on the network, not only from this Mac.
        public var allowsOtherDevices: Bool

        public init(hostPort: UInt16, guestPort: UInt16? = nil, udp: Bool = false, allowsOtherDevices: Bool = false) {
            self.hostPort = hostPort
            self.guestPort = guestPort
            self.udp = udp
            self.allowsOtherDevices = allowsOtherDevices
        }
    }

    public struct DriveParameters: Codable, Sendable, Equatable {
        /// Absolute host path of the image. For `eject`, a file name is enough.
        public var path: String
        public var readOnly: Bool

        public init(path: String, readOnly: Bool = false) {
            self.path = path
            self.readOnly = readOnly
        }
    }

    public struct ShareParameters: Codable, Sendable, Equatable {
        /// Absolute host path of the folder.
        public var path: String
        public var readOnly: Bool

        public init(path: String, readOnly: Bool = false) {
            self.path = path
            self.readOnly = readOnly
        }
    }

    public struct CreateParameters: Codable, Sendable, Equatable {
        /// What to install: `macos`, `windows`, or a Linux catalog identifier such as `ubuntu-26.04`.
        /// Empty for a machine that is made from a ``template``.
        public var distribution: String
        public var name: String?
        public var cpuCount: Int?
        public var memoryGigabytes: Int?
        public var diskGigabytes: Int?
        public var user: String?
        public var password: String?
        /// macOS: absolute path of a restore image (IPSW) to install instead of downloading the latest.
        public var restoreImagePath: String?
        /// An absolute path to a Windows ISO or, for create-from-form, a Linux installer ISO.
        public var installerPath: String?
        /// Only a URL listed for this distribution in the host's installer catalog is accepted.
        public var installerURL: String?
        public var fullName: String?
        public var logsInAutomatically: Bool?
        public var windowsDisplay: DisplayPixels?
        /// The contents of files picked for one machine, keyed by their absolute paths in scripts.
        public var scriptSources: [String: String]?
        /// Linux: the setup scripts to run on the first start, in this order. Each is a name from the
        /// list of `scripts`, or the absolute path of a file: what starts with a `/`.
        public var scripts: [String]?
        /// Absolute path of the folder to keep the machine in. `nil` is the folder for new machines.
        public var location: String?
        /// Linux: let the guest run x86-64 programs with Rosetta. `nil` is no.
        public var rosetta: Bool?
        /// Linux: let the guest run virtual machines of its own, with KVM. `nil` is no.
        public var nestedVirtualization: Bool?
        /// Linux: keep the machine's disk compressed from the start. `nil` is no.
        public var compressed: Bool?
        /// Linux and Windows: draw with the Mac's GPU, on QEMU. `nil` is no.
        public var acceleratesGraphics: Bool?
        /// Whether this Mac's SSH key lets into the account. `nil` is yes.
        public var installsSSHKey: Bool?
        /// Existing unencrypted private key with an adjacent matching .pub file; absolute host path.
        public var sshIdentityPath: String?
        /// Use a dedicated identity in this SwiftVM data folder, instead of selecting a personal key.
        public var usesManagedSSHKey: Bool?
        /// Name or UUID of the template to make the machine from, instead of installing a system. It
        /// brings its system, its account and whatever was set up in it, so of the above only the name,
        /// the processors, the memory, the disk size and the folder are for such a machine.
        public var template: String?
        public var start: Bool

        /// The `distribution` value that installs macOS.
        public static let macOS = "macos"
        /// The `distribution` value that installs Windows.
        public static let windows = "windows"

        public init(
            distribution: String, name: String? = nil, cpuCount: Int? = nil, memoryGigabytes: Int? = nil,
            diskGigabytes: Int? = nil, user: String? = nil, password: String? = nil, restoreImagePath: String? = nil,
            installerPath: String? = nil,
            scripts: [String]? = nil, location: String? = nil, rosetta: Bool? = nil, nestedVirtualization: Bool? = nil,
            compressed: Bool? = nil, acceleratesGraphics: Bool? = nil, installsSSHKey: Bool? = nil,
            sshIdentityPath: String? = nil, usesManagedSSHKey: Bool? = nil, template: String? = nil, start: Bool = true,
            installerURL: String? = nil, fullName: String? = nil, logsInAutomatically: Bool? = nil,
            windowsDisplay: DisplayPixels? = nil, scriptSources: [String: String]? = nil
        ) {
            self.distribution = distribution
            self.name = name
            self.cpuCount = cpuCount
            self.memoryGigabytes = memoryGigabytes
            self.diskGigabytes = diskGigabytes
            self.user = user
            self.password = password
            self.restoreImagePath = restoreImagePath
            self.installerPath = installerPath
            self.installerURL = installerURL
            self.fullName = fullName
            self.logsInAutomatically = logsInAutomatically
            self.windowsDisplay = windowsDisplay
            self.scriptSources = scriptSources
            self.scripts = scripts
            self.location = location
            self.rosetta = rosetta
            self.nestedVirtualization = nestedVirtualization
            self.compressed = compressed
            self.acceleratesGraphics = acceleratesGraphics
            self.installsSSHKey = installsSSHKey
            self.sshIdentityPath = sshIdentityPath
            self.usesManagedSSHKey = usesManagedSSHKey
            self.template = template
            self.start = start
        }

        public var hasExplicitSSHIdentity: Bool { sshIdentityPath != nil || usesManagedSSHKey == true }

        /// Shared argument rules, applied before the CLI dispatches and before the app provisions.
        public var sshIdentityProblem: String? {
            guard hasExplicitSSHIdentity else { return nil }
            if sshIdentityPath != nil, usesManagedSSHKey == true { return "Use --ssh-identity or --managed-ssh-key, not both." }
            if installsSSHKey == false { return "An explicit SSH identity cannot be combined with --no-ssh-key." }
            if template != nil { return "An SSH identity is for a new account, not a machine made from a template." }
            if let path = sshIdentityPath {
                guard path.hasPrefix("/"), !path.hasSuffix("/") else {
                    return "The SSH identity needs an absolute path to a private key file."
                }
                let unsafe = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "\"'\\%$#"))
                if path.rangeOfCharacter(from: unsafe) != nil {
                    return "SSH identity paths cannot contain control characters, quotes, backslashes, #, $, or %."
                }
            }
            return nil
        }
    }

    /// True for a request sent on behalf of a person acting in a client that follows the state stream.
    /// Check for the `interactive` feature first. Omitted or false means ordinary command-line behavior.
    /// Validation and thrown errors still fail the request.
    ///
    /// | Command | What changes when interactive |
    /// | --- | --- |
    /// | All non-stream requests with `machine` | Require a library UUID. Receiving the request leaves `lastError` alone. |
    /// | `revert`, `delete-snapshot`, `rename-snapshot`, `save-template` | Select a snapshot only by UUID when supplied. |
    /// | `delete-template`, `rename-template` | Select the template only by UUID. |
    /// | `usb-attach`, `usb-detach` | Require the decimal device ID. |
    /// | `delete` | Require `deletePermanently` to match the current setting. |
    /// | `stop`, `restart` | Reply after asking the guest. Follow its state, message and `shutdownConfirmation`. |
    /// | `start`, `start-recovery`, `force-stop`, `pause`, `resume`, `suspend`, `discard-state`, `revert` | Read machine errors from `message` on the stream. |
    /// | `share` and `unshare` by path, `plug`, `unplug`, `share-clipboard`, `automation` | Read configuration errors from `message` on the stream. |
    /// | `snapshot` | A failed resume leaves the snapshot in the reply and the error on the stream. |
    /// | `forward` | Reply after saving. Read the bind result from `portForwardStatuses`. |
    /// | `create-from-form` | Select templates by UUID. After acceptance, success returns the machine. Failure or cancellation returns Ack. Follow `creation` and `creationRemoved` for the outcome. |
    /// | `validate-account` | Omit `password` for macOS or Windows to check just the account name. |
    /// | `compression`, `save-template`, `move` | Cancellation returns success. |
    public var interactive: Bool?
    /// For delete, the setting shown when the user confirmed removal.
    public var deletePermanently: Bool?
    public var scriptSource: String?
    /// The folder, drive or port forward in a machine snapshot. A path or port can have a new owner.
    public var itemID: UUID?
    /// For share: add only folders that aren't already shared, keeping existing permissions.
    public var folders: [ShareParameters]?
    public var changes: ConfigurationChanges?
    public var messageID: UUID?
    public var creationID: UUID?
    public var decision: QuitDecision?
    public var command: Command
    /// For hello, the client's protocol version. The client identifies itself in `name`.
    public var protocolVersion: Int?
    /// Features offered by the client in hello for subsequent requests on this connection.
    public var features: [String]?
    /// Name, SSH alias or UUID of the machine the command applies to.
    public var machine: String?
    public var create: CreateParameters?
    public var share: ShareParameters?
    public var drive: DriveParameters?
    /// The name for a copy of a machine, for a new snapshot or for a new template, or the new name of an
    /// existing snapshot or template.
    public var name: String?
    /// Name or UUID of the snapshot the command applies to.
    public var snapshot: String?
    /// Name or UUID of the template the command applies to.
    public var template: String?
    /// The disk size to grow to, in GB.
    public var diskGigabytes: Int?
    public var forward: ForwardParameters?
    /// For `quit`: give up the machines that are still being created instead of refusing to quit.
    public var cancelsCreations: Bool?
    /// For daemon stop, leave any subscribed apps open.
    public var daemonOnly: Bool?
    /// For `vsock`: the port in the guest to connect to.
    public var port: UInt32?
    /// For `install-tools`: plug in the guest tools disc instead of installing over SSH.
    public var usesDisc: Bool?
    /// For `install-tools` over SSH and for `control <machine> allow`: the guest account's password, which
    /// macOS wants before it lets anything be installed, or allowed. For `lock` off: the password of an
    /// account that administers the guest.
    public var password: String?
    /// For `share-clipboard`, `usb-auto`, `automation` and `lock`: whether it is to be on.
    public var isOn: Bool?
    /// For the `usb-` commands that deal with one device: its number in the list, its `vendor:product`,
    /// its serial number or its name.
    public var usbDevice: String?
    /// For `scripts`: the Linux image to list them for, by its catalog identifier.
    public var system: String?
    /// For `job`: what the guest tools are to do.
    public var job: JSONValue?
    /// For `control`: what to do on the machine's desktop.
    public var control: ControlCall?
    /// For `serve-runners`, `add-runner` and `remove-runner`: the repositories, and how to sign in to GitHub.
    /// For `make-runner-image`: the image.
    public var runner: RunnerRequest?
    /// For `wait` and `shutdown-once`: how many seconds to wait at most.
    public var timeout: Double?
    /// For `shutdown-once`: `agent` or `power-button`, with no fallback to another mechanism.
    public var shutdownMechanism: String?
    /// For `move`: absolute path of the folder the machine is to be kept in.
    public var location: String?

    public var networkMode: String?
    public var bridgedInterfaceIdentifier: String?
    /// For `network` with mode `mac`: the network card's new address.
    public var macAddress: String?

    public init(
        command: Command, machine: String? = nil, create: CreateParameters? = nil, share: ShareParameters? = nil,
        drive: DriveParameters? = nil, name: String? = nil, snapshot: String? = nil, diskGigabytes: Int? = nil,
        forward: ForwardParameters? = nil, cancelsCreations: Bool? = nil, port: UInt32? = nil, usesDisc: Bool? = nil,
        password: String? = nil, isOn: Bool? = nil, usbDevice: String? = nil, system: String? = nil, job: JSONValue? = nil,
        control: ControlCall? = nil, timeout: Double? = nil, location: String? = nil, template: String? = nil,
        networkMode: String? = nil, bridgedInterfaceIdentifier: String? = nil, macAddress: String? = nil,
        shutdownMechanism: String? = nil, changes: ConfigurationChanges? = nil, messageID: UUID? = nil,
        creationID: UUID? = nil, decision: QuitDecision? = nil, scriptSource: String? = nil,
        itemID: UUID? = nil, folders: [ShareParameters]? = nil, interactive: Bool? = nil, deletePermanently: Bool? = nil,
        runner: RunnerRequest? = nil
    ) {
        self.runner = runner
        self.interactive = interactive
        self.deletePermanently = deletePermanently
        self.itemID = itemID
        self.folders = folders
        self.scriptSource = scriptSource
        self.changes = changes
        self.messageID = messageID
        self.creationID = creationID
        self.decision = decision
        self.command = command
        self.machine = machine
        self.create = create
        self.share = share
        self.drive = drive
        self.name = name
        self.snapshot = snapshot
        self.diskGigabytes = diskGigabytes
        self.forward = forward
        self.cancelsCreations = cancelsCreations
        self.port = port
        self.usesDisc = usesDisc
        self.password = password
        self.isOn = isOn
        self.usbDevice = usbDevice
        self.system = system
        self.job = job
        self.control = control
        self.timeout = timeout
        self.location = location
        self.template = template
        self.networkMode = networkMode
        self.bridgedInterfaceIdentifier = bridgedInterfaceIdentifier
        self.macAddress = macAddress
        self.shutdownMechanism = shutdownMechanism
    }
}

extension ControlRequest {
    /// The longest `wait` or `shutdown-once` waits: a day.
    public static let longestWait: Double = 86_400
    public static let defaultShutdownTimeout: Double = 30

    /// Never submit a shutdown when the requested observation would round down to no time at all.
    public static func isValidShutdownTimeout(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds > 0 && seconds <= longestWait && Duration.seconds(seconds) > .zero
    }

    /// How long `wait` waits at most: what was asked for, within what can be counted to. A tool can
    /// send any number, and one that isn't a time must not be the app's undoing.
    public var waitTimeout: Duration {
        guard let timeout, timeout.isFinite else { return .seconds(300) }
        return .seconds(min(max(timeout, 0), Self.longestWait))
    }
}

extension ControlRequest.Command {
    /// Whether a successful answer is followed by a byte stream instead of further requests.
    public var opensStream: Bool {
        self == .subscribe || self == .console || self == .vsock || self == .job || self == .control || self == .serveRunners
    }
}

/// What the app knows about one machine.
public struct MachineSummary: Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var state: String
    public var system: String
    /// The kind of system: `macOS`, `linux` or `windows`. Missing from an app older than this.
    public var family: String?
    public var address: String?
    public var sshAlias: String?
    public var cpuCount: Int
    public var memorySize: UInt64
    public var diskAllocated: UInt64
    public var diskCapacity: UInt64
    /// Only filled in for `info`.
    public var details: MachineDetails?
    /// What it takes of this Mac right now. `nil` while it isn't running, for a moment after it has
    /// started, and from an app older than this.
    public var usage: MachineUsage?

    public init(
        id: UUID, name: String, state: String, system: String, family: String? = nil, address: String?, sshAlias: String?,
        cpuCount: Int, memorySize: UInt64, diskAllocated: UInt64, diskCapacity: UInt64, details: MachineDetails? = nil,
        usage: MachineUsage? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.system = system
        self.family = family
        self.address = address
        self.sshAlias = sshAlias
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskAllocated = diskAllocated
        self.diskCapacity = diskCapacity
        self.details = details
        self.usage = usage
    }
}

/// What a running machine takes of this Mac: of the process the app runs it in.
public struct MachineUsage: Codable, Sendable, Equatable {
    /// Processor time, in percent of one of this Mac's cores, as Activity Monitor counts it: a guest
    /// that keeps two cores busy is at 200.
    public var cpuPercent: Double
    /// This Mac's memory that the process holds, in bytes.
    public var memoryBytes: UInt64

    public init(cpuPercent: Double, memoryBytes: UInt64) {
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
    }

    /// `23.4%`: one decimal, as Activity Monitor shows it.
    public static func percent(_ value: Double) -> String {
        guard value.isFinite else { return "-" }
        return String(format: "%.1f%%", max(value, 0))
    }
}

/// A machine the app is still creating, or failed to create, which holds its name until it is done or
/// deleted.
public struct CreationSummary: Codable, Sendable, Equatable {
    /// Also what `swiftvm wait` and `swiftvm delete` take for it.
    public var name: String
    public var system: String
    /// What it is busy with, such as downloading.
    public var status: String
    /// How far along the current step is, from 0 to 1, when that can be told.
    public var fraction: Double?
    /// Why it couldn't be created. `nil` while it is still being created.
    public var error: String?

    public init(name: String, system: String, status: String, fraction: Double?, error: String?) {
        self.name = name
        self.system = system
        self.status = status
        self.fraction = fraction
        self.error = error
    }
}

/// The parts of a machine that don't fit in a table row.
public struct MachineDetails: Codable, Sendable, Equatable {
    public struct Drive: Codable, Sendable, Equatable {
        public var path: String
        public var readOnly: Bool

        public init(path: String, readOnly: Bool) {
            self.path = path
            self.readOnly = readOnly
        }
    }

    public struct Folder: Codable, Sendable, Equatable {
        public var name: String
        public var path: String
        public var readOnly: Bool

        public init(name: String, path: String, readOnly: Bool) {
            self.name = name
            self.path = path
            self.readOnly = readOnly
        }
    }

    public struct Forward: Codable, Sendable, Equatable {
        public var hostPort: UInt16
        public var guestPort: UInt16
        public var udp: Bool
        public var allowsOtherDevices: Bool
        /// `listening`, `starting`, the reason the port couldn't be opened, or `nil` while the machine isn't running.
        public var status: String?

        public init(hostPort: UInt16, guestPort: UInt16, udp: Bool, allowsOtherDevices: Bool, status: String?) {
            self.hostPort = hostPort
            self.guestPort = guestPort
            self.udp = udp
            self.allowsOtherDevices = allowsOtherDevices
            self.status = status
        }
    }

    /// Where the machine's bundle is on the host.
    public var location: String
    public var macAddress: String?
    public var networkMode: String?
    public var bridgedInterfaceIdentifier: String?
    public var drives: [Drive]
    public var sharedFolders: [Folder]
    public var forwards: [Forward]?
    public var snapshotCount: Int
    /// What is known of the guest tools, for guests that can have them.
    public var guestTools: GuestTools?
    /// Whether the clipboard is shared with the machine. `nil` from an app that doesn't say.
    public var sharesClipboard: Bool?
    /// The USB devices of this Mac that the machine's guest has right now.
    public var usbDevices: [USBDeviceSummary]?
    /// The devices the machine takes by itself whenever they are there, each as its name and
    /// `vendor:product`.
    public var usbAutoConnect: [String]?
    /// How the machine's setup script is doing, as the guest tools report it. `nil` for a machine
    /// without one, and while the guest isn't up to say.
    public var setup: Setup?
    /// Whether the machine can be given jobs, and which. `nil` from an app that doesn't say.
    public var automation: Automation?
    /// Whether the guest is locked against this Mac. `nil` while no guest tools that can lock it are
    /// connected, and from an app that doesn't say.
    public var locked: Bool?

    public struct Automation: Codable, Sendable, Equatable {
        public var isAllowed: Bool
        /// What the connected guest tools do: `exec`, `screen`, `input`, `accessibility`. Empty while
        /// none are connected.
        public var features: [String]

        public init(isAllowed: Bool, features: [String]) {
            self.isAllowed = isAllowed
            self.features = features
        }
    }

    public struct Setup: Codable, Sendable, Equatable {
        /// What the script sets up.
        public var name: String?
        /// `pending`, `running`, `finished` or `failed`.
        public var state: String
        /// The step the script is at, or failed at.
        public var step: String?

        public init(name: String?, state: String, step: String?) {
            self.name = name
            self.state = state
            self.step = step
        }
    }

    public struct GuestTools: Codable, Sendable, Equatable {
        /// The version of the agent that is connected. `nil` while none is.
        public var version: String?
        /// The guest's kernel, as its agent reports it.
        public var kernel: String?

        public init(version: String?, kernel: String?) {
            self.version = version
            self.kernel = kernel
        }
    }

    public init(
        location: String, macAddress: String?, drives: [Drive], sharedFolders: [Folder], forwards: [Forward]? = nil,
        snapshotCount: Int, guestTools: GuestTools? = nil, sharesClipboard: Bool? = nil,
        usbDevices: [USBDeviceSummary]? = nil, usbAutoConnect: [String]? = nil, setup: Setup? = nil,
        automation: Automation? = nil, locked: Bool? = nil, networkMode: String? = nil, bridgedInterfaceIdentifier: String? = nil
    ) {
        self.location = location
        self.macAddress = macAddress
        self.drives = drives
        self.sharedFolders = sharedFolders
        self.forwards = forwards
        self.snapshotCount = snapshotCount
        self.guestTools = guestTools
        self.sharesClipboard = sharesClipboard
        self.usbDevices = usbDevices
        self.usbAutoConnect = usbAutoConnect
        self.setup = setup
        self.automation = automation
        self.locked = locked
        self.networkMode = networkMode
        self.bridgedInterfaceIdentifier = bridgedInterfaceIdentifier
    }
}

/// A setup script: something a new Linux machine can be set up with, such as a desktop.
public struct SetupScriptSummary: Codable, Sendable, Equatable {
    /// What the script is asked for by.
    public var id: String
    public var name: String
    public var summary: String?
    /// The kind of thing it sets up, such as `desktop`.
    public var category: String?
    /// The distributions it is written for. Empty means any.
    public var systems: [String]
    public var minimumMemoryGigabytes: Int?
    public var minimumDiskGigabytes: Int?
    /// Whether the app brings it. Otherwise it is from the user's folder of scripts.
    public var isBuiltIn: Bool
    /// Additional metadata for the setup chooser. The command-line listing omits it.
    public var isDesktop: Bool?
    public var requiresPassword: Bool?
    public var restartsWhenDone: Bool?
    public var recommendsGraphicsAcceleration: Bool?

    public init(
        id: String, name: String, summary: String? = nil, category: String? = nil, systems: [String] = [],
        minimumMemoryGigabytes: Int? = nil, minimumDiskGigabytes: Int? = nil, isBuiltIn: Bool = true
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.category = category
        self.systems = systems
        self.minimumMemoryGigabytes = minimumMemoryGigabytes
        self.minimumDiskGigabytes = minimumDiskGigabytes
        self.isBuiltIn = isBuiltIn
    }
}

/// A USB device that this Mac has given the app.
public struct USBDeviceSummary: Codable, Sendable, Equatable {
    /// The device's number for as long as it stays plugged in. The next time it has another.
    public var id: UInt64
    public var name: String
    /// Vendor and product, as in `0781:5581`.
    public var identifier: String
    public var manufacturer: String?
    public var serialNumber: String?
    /// The machine whose guest has the device, if one does.
    public var machine: String?

    public init(id: UInt64, name: String, identifier: String, manufacturer: String? = nil, serialNumber: String? = nil, machine: String? = nil) {
        self.id = id
        self.name = name
        self.identifier = identifier
        self.manufacturer = manufacturer
        self.serialNumber = serialNumber
        self.machine = machine
    }
}

/// One snapshot of a machine.
public struct SnapshotSummary: Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    /// Going back to it resumes the guest where it was instead of booting it.
    public var includesMemory: Bool

    public init(id: UUID, name: String, createdAt: Date, includesMemory: Bool) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.includesMemory = includesMemory
    }
}

/// One template: a machine as it was saved, to make new machines from.
public struct TemplateSummary: Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var system: String
    public var cpuCount: Int
    public var memorySize: UInt64
    public var diskAllocated: UInt64
    public var diskCapacity: UInt64

    public init(
        id: UUID, name: String, createdAt: Date, system: String, cpuCount: Int, memorySize: UInt64,
        diskAllocated: UInt64, diskCapacity: UInt64
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.system = system
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.diskAllocated = diskAllocated
        self.diskCapacity = diskCapacity
    }
}

public struct ControlResponse: Codable, Sendable, Equatable {
    public struct Shutdown: Codable, Sendable, Equatable {
        public var delivery: String
        public var observedState: String
        public var timedOut: Bool
        public var requestError: String?

        public init(delivery: String, observedState: String, timedOut: Bool, requestError: String? = nil) {
            self.delivery = delivery
            self.observedState = observedState
            self.timedOut = timedOut
            self.requestError = requestError
        }
    }

    public struct NetworkInterface: Codable, Sendable, Equatable {
        public var identifier: String
        public var name: String

        public init(identifier: String, name: String) {
            self.identifier = identifier
            self.name = name
        }
    }

    public var ok: Bool
    public var error: String?
    public var hello: ProtocolHello?
    /// The machines the command touched, or all of them for `list`.
    public var machines: [MachineSummary]
    /// The machine's snapshots, for the commands that deal with them.
    public var snapshots: [SnapshotSummary]?
    /// The USB devices this Mac has given the app, for `usb-list`.
    public var usbDevices: [USBDeviceSummary]?
    /// Something for the person at the terminal to read once the command has done its part, such as
    /// what is left for them to do.
    public var note: String?
    /// The setup scripts there are to make a machine with, for `scripts`.
    public var setupScripts: [SetupScriptSummary]?
    /// The templates, for the commands that deal with them.
    public var templates: [TemplateSummary]?
    /// The machines still being created, or that failed to be, for `list`. Missing from an app older
    /// than this.
    public var creations: [CreationSummary]?
    public var networkInterfaces: [NetworkInterface]?
    /// The selected request's delivery, separately from what the app observed afterwards.
    public var shutdown: Shutdown?
    public var distributions: [Distribution]?
    public var scriptCatalog: ScriptCatalog?
    public var scriptSource: String?
    public var scriptsDirectory: String?
    public var usesPreparedImage: Bool?
    public var restoreImage: RestoreImage?
    public var looksLikeWindows: Bool?
    public var windowsLanguage: String?
    public var nameAvailable: Bool?

    public init(
        ok: Bool, error: String? = nil, machines: [MachineSummary] = [], snapshots: [SnapshotSummary]? = nil, note: String? = nil,
        usbDevices: [USBDeviceSummary]? = nil, setupScripts: [SetupScriptSummary]? = nil, templates: [TemplateSummary]? = nil,
        creations: [CreationSummary]? = nil, networkInterfaces: [NetworkInterface]? = nil, shutdown: Shutdown? = nil
    ) {
        self.ok = ok
        self.error = error
        self.machines = machines
        self.snapshots = snapshots
        self.note = note
        self.usbDevices = usbDevices
        self.setupScripts = setupScripts
        self.templates = templates
        self.creations = creations
        self.networkInterfaces = networkInterfaces
        self.shutdown = shutdown
    }

    public static func failure(_ message: String) -> ControlResponse {
        ControlResponse(ok: false, error: message)
    }
}

/// Where the app listens and where its generated files live.
public enum ControlPaths {
    /// Environment variable that points the app and the `swiftvm` tool at another data directory, for
    /// a copy with machines of its own.
    public static let homeEnvironmentKey = "SWIFTVM_HOME"

    /// The data directory of the copy of SwiftVM that this program is part of. The app keeps its
    /// machines there and listens there, and the `swiftvm` tool looks for the app there.
    public static var applicationSupport: URL {
        applicationSupport(for: .current, environment: ProcessInfo.processInfo.environment)
    }

    /// `SWIFTVM_HOME` goes first. Without it the app and its development copy each have a folder of
    /// their own in Application Support.
    public static func applicationSupport(for identity: AppIdentity, environment: [String: String]) -> URL {
        if let override = environment[homeEnvironmentKey], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        }
        return URL.applicationSupportDirectory.appending(path: identity.dataDirectoryName, directoryHint: .isDirectory)
    }

    public static var socket: URL { applicationSupport.appending(path: "control.sock") }
    public static var sshConfig: URL { applicationSupport.appending(path: "ssh_config") }
}
