# Architecture

The menu bar app and the `swiftvm` command are clients of the same daemon.
The daemon owns the machine library and runs the virtual machines. Both
clients start it on demand, and it can keep machines running after the app quits.

- Both clients send requests over `control.sock` in the data folder.
- The app and `swiftvm watch` each subscribe to a [state stream](protocol.md#state-stream) for an initial snapshot and subsequent changes.
- For each display, the app opens a separate [XPC connection](protocol.md#display-channel). The daemon shares frames as IOSurfaces and sends cursor changes. The app sends input and resize requests back.

## Programs

| Program | Where it runs | Role |
| --- | --- | --- |
| SwiftVM | Your Mac | Shows the menu bar panel, machine windows and settings |
| `swiftvm` | Your Mac | Sends commands to the daemon and serves MCP tools |
| `swiftvm daemon` | Your Mac | Manages machines, storage, networking, guest tools and display connections |
| `qemu-system-aarch64` | Your Mac | Runs Windows guests, and Linux guests with graphics acceleration |
| `swiftvm-agent` | macOS guests | Power, clock, clipboard, and what is on the screen |
| `swiftvm-agent.py` | Linux guests | Power, clock, shared-folder mounting, setup progress, commands, and what is on the screen |
| `swiftvm-agent.exe` | Windows guests | Power, clock, clipboard, display resizing, window lists for Seamless Mode, setup progress, commands, and what is on the screen |

The clients, daemon and virtualization engines run as the current Mac user.
The guest tools use system services inside each guest.

## Modules

The app in `App/` depends on `SwiftVMProtocol` and Sparkle. Its `ClientModel`
tracks the daemon's state. `Packages/SwiftVMProtocol` defines the shared
data types, messages, socket client and framing for both clients and the daemon.

`Packages/SwiftVMKit` builds the command-line tool, daemon and macOS guest tools.

| Module | Role |
| --- | --- |
| `SwiftVMCLI` | Command parsing, output, MCP server and the entry point for `swiftvm daemon` |
| `VMDaemon` | `MachineHost`, machine lifecycle, settings, control requests, state subscriptions and XPC displays |
| `VMControl` | Library lock, control server, launchd registration, daemon startup and upgrades |
| `VMCore` | Live machines, library, snapshots, templates and backend interfaces |
| `VZEngine` | macOS and Linux guests using Apple's Virtualization framework |
| `QEMUEngine` | Windows guests, and Linux guests with graphics acceleration, using QEMU, including display and input |
| `GuestDisplayBridge` | Connects the QEMU engine to CocoaSpice |
| `VMNetworking` | Shared NAT network, address reservations, and port forwarding |
| `DiskTools` | Disk creation, resizing, conversion, compression, and ISO images |
| `FileSharing` | WebDAV shared folders for Windows guests |
| `Installers` | Downloads, distribution catalog, setup scripts, and guest installation |
| `SSHIntegration` | SSH names, keys, and generated configuration |
| `GuestChannel` | Messages and streaming jobs between the daemon and guest tools |
| `AgentControl` | What `swiftvm control` and `swiftvm mcp` ask of a machine's desktop |
| `GuestAgentMac` | macOS guest tools |

`VMCore` defines the backend interface. `BackendRouter` selects `VZEngine` or
`QEMUEngine` from each machine's configuration.

## A machine on disk

A `.swiftvm` package contains the machine's files:

| File | Contents |
| --- | --- |
| `config.json` | Machine configuration |
| `package.lock` | Exclusive access to this machine, including across libraries |
| `disk.img`, `disk.asif`, or `disk.swiftvmdisk` | Raw, ASIF, or compressed disk |
| `efi-vars.fd` | Linux and Windows firmware variables |
| `tpm-state.bin` | Windows TPM state, from swtpm |
| `aux.img`, `hardware-model.bin`, `machine-identifier.bin` | macOS firmware and identity |
| `seed.iso` | Linux first-boot data or temporary Windows setup data |
| `state.vzvmsave` | Saved state while suspended |
| `snapshots/` | Snapshot files |
| `logs/console.log` | Serial console output |

`library.json` records each package's location. File bookmarks let SwiftVM
follow packages moved on the same disk and recognize disconnected disks.
Creation and moves use staging folders before updating the library.

See [Storage](../user-guide/settings.md#storage) for choosing folders and
[Files](../user-guide/settings.md#files) for default locations and backups.

## Starting a machine

1. The daemon claims the package and checks the configuration, saved state and
   file locks before constructing the backend.
2. The backend connects the machine to its shared or bridged network.
3. The backend boots the guest or restores its saved state.
4. The daemon connects to the guest tools, which report the guest's system,
   capabilities, and addresses.
5. The daemon synchronizes the clock and applies guest integrations.

## Package ownership

`PackageOwnership` locks `package.lock` without waiting. Existing packages get
this file on first use. Each clone has its own. The backend holds the lock
through teardown. QEMU and `swtpm` inherit copies of the descriptor, so neither
a crash nor a stale process ID lets another copy of SwiftVM take over a live
machine.

Editing settings, discarding memory, working with snapshots, cloning, moving
and deleting also require ownership. A fresh claim checks the saved settings
and file locks. A machine that another copy has suspended can't be started as
if it were shut down.

Restarts, snapshots and reverts keep the lock while the backend shuts down.
The engine can still hold a disk, firmware or TPM file after it reports a
stop. SwiftVM checks these files, settings and saved memory with
`O_EXLOCK | O_NONBLOCK`: a busy file never opens, so closing the probe can't
release this process's own record locks.

SwiftVM checks the identity and modification time of saved memory before it
resumes or discards it. EFI and TPM files may be absent before first use,
but a resume needs the firmware and TPM state the guest was using.

## The control socket

Before reading the machine and template indexes or removing unfinished work,
the daemon locks `library.lock` in its data folder. A second daemon using the same
folder stops there. The folder and lock file must belong to the current user.
Neither their permissions nor their access lists may grant others write access.

The lock lasts through shutdown. The server and any requests still in progress
also hold it. Exiting releases the lock even after a crash. The next copy
reuses the file and removes `control.sock` only if it is no longer in use.

The daemon listens on `control.sock` in its data folder. Only the current user
can connect. Each request and reply is one line of JSON. A reply contains
`ok`, a `machines` array and, on failure, an `error`. Console sessions and
guest jobs switch to streaming data after the daemon accepts the request.
See the [daemon protocol](protocol.md) for version negotiation, all requests
and replies, state events, and the XPC display channel.

The app runs its bundled `swiftvm daemon start` before subscribing. Both
installations of `swiftvm` resolve symlinks to find the executable in
`SwiftVM Host.app` and register it with launchd.

`SWIFTVM_HOME` can select a different data folder, as described in
[Building](building.md#the-development-copy). `library.lock` protects the data
folder and `package.lock` protects each machine. An older copy that doesn't
check these locks can still take over if started second.

### GitHub runners

`RunnerService` in `VMDaemon` serves each `swiftvm runner serve` for as long as
its connection is open, and the repositories in `runners.json` for as long as
the daemon runs. Their tokens are in the login keychain, under the daemon's
label with `.runners`. While there is one, the daemon doesn't exit when idle,
and `DaemonAgent` gives its launchd job `RunAtLoad` and `KeepAlive` after a
crash. The daemon rewrites that file and never reloads its own job, so a change
counts from the next login. Every 15 seconds it asks GitHub for waiting jobs, and it
runs at most one `RunnerCopy` per system.

1. It clones the template with copy-on-write and marks the clone `isRunnerCopy`.
2. It starts the clone, checks its clock, and copies GitHub's runner and
   SwiftVM's scripts into it over the guest tools.
3. It registers the runner with GitHub for a single job, and starts it.
4. A hook in the guest holds the job before its first step and reports the run's
   ID. `RunnerHold` asks GitHub about that run and applies the repository's
   settings. It trusts nothing else the guest says.
5. It cuts the clone's power and deletes it, whatever happened. A refused job
   ends here too: after a hook that fails, GitHub's runner still runs steps
   marked `if: always()`.

Only machines with the `isRunnerCopy` mark are deleted, never by name.
`VMLibrary` takes the mark off a machine that is added from elsewhere, was moved
or renamed on disk, or comes back with its disk. The next daemon deletes the
copies that a crash left behind. A quit or a signal deletes them instead of
suspending them. The runner's output is kept in `logs/runners` in the data folder.

`RunnerImages` builds the templates: it creates a machine with a random
password, has a `runner-image-*` script set it up as root, shuts it down, saves
it as a template and deletes it. The script closes every way to sign in to the
machine over the network, since each copy has the same password. An older
template goes only once the new one is saved. After a failure the machine
stays, unmarked, like one the person made.

### Client requests

Send `subscribe` on a separate connection for the initial snapshot and
changes to machines, creations and the host. A client sends actions on
another connection and uses the UUIDs in the snapshot. The JSON fixtures
in `Packages/SwiftVMProtocol/Tests/SwiftVMProtocolTests/Fixtures` show the
request and reply fields. The following names are socket operations.

| Request | What the client sends and receives |
| --- | --- |
| `configure` | Send a machine UUID and only the edited fields in `changes`. Shut down before editing CPU, memory, display, boot or network settings. Keyboard capture applies live. Sound settings can be saved during a run and take effect at the next boot. Linux on Apple virtualization must shut down to change clipboard sharing. An empty bridge identifier selects shared networking. |
| `start-recovery`, `restart-at-window-size` | Start a stopped macOS machine in Recovery or save the size requested by the window and ask Windows to restart. To return to a snapshot while active, send `revert` and then `start` once it succeeds. |
| `add-machine`, `forget-machine` | `location` is the absolute bundle path. Forgetting an unavailable machine removes only the library entry. |
| `dismiss-message`, `dismiss-creation` | Send `messageID` with the machine UUID, or omit the machine for host and template errors. Send `creationID` to cancel a creation or clear its failure. |
| `cancel-move`, `cancel-conversion`, `cancel-template-save` | Send the source machine UUID. The state stream reports when the operation finishes unwinding. |
| `share`, `unshare`, `eject`, `unforward` | Use `itemID` for the folder, drive or forward. For `share`, `isOn` sets read-only access. To add folders, send `folders` with paths and read-only flags. Existing shares keep their permissions. |
| `install-tools-automatically` | Start the menu's installation procedure. Follow progress, errors and instructions for installing from the disc in the machine's state. |
| `quit-decision` | Send `decision` after confirmation. `suspend` and `shutDown` cancel pending work and stop all guests using the app's quit policy. `leaveRunning` leaves guests and ongoing work alone. If a machine is starting or has a pending restart, wait for the state change and retry the stop decision. The daemon remains available. |
| `set-machines-directory`, `set-templates-directory`, `set-downloads-directory` | Send an absolute `location` or omit it to restore the default. |
| `set-deletes-machines-permanently`, `set-prefers-dxmt`, `set-ssh-include` | Send `isOn`. The host snapshot carries the saved settings. |
| `refresh-graphics`, `install-d3dmetal`, `remove-d3dmetal`, `install-rosetta` | Send the chosen D3DMetal source in `location`. For Rosetta the client asks for license consent first and sends `isOn` set to true only after acceptance. |

### Creation forms

`create-from-form` takes `create` parameters and returns the resulting
machine after creation and the requested start. Progress appears on the
subscription while the request runs. A failed creation keeps its row until
dismissed. Command-line creation reports failures to the caller.

| Request | Use in a form |
| --- | --- |
| `distributions` | List Linux images and installers. For a local Linux ISO use distribution `linux` and `installerPath`. For a download send the distribution ID and its exact `installerURL`. The host looks up the checksum. |
| `script-catalog` | Read setup requirements, the scripts folder, a new script template and the reasons files were skipped. |
| `read-setup-script`, `save-setup-script`, `make-scripts-directory` | Read a selected file by `location`, save a new file by `name` and `scriptSource`, or prepare the folder for Finder. |
| `validate-setup` | Send the distribution, sizes and ordered `scripts` in `create` to check constraints and find out whether there is a prepared image. For picked files include `scriptSources` keyed by path both here and at creation. Catalog entries are resolved by ID each time. |
| `restore-image` | Omit `location` for the latest supported macOS image or give a local IPSW path. The reply includes hardware requirements, provisioning support, cache state and the download size when known. |
| `detect-windows-iso`, `inspect-windows-iso` | Check the volume label of a dropped file or inspect the installer at `location` for Arm support and language. |
| `name-available`, `validate-account` | Check a candidate `name` or the account in `create`. Windows and macOS accept `fullName`. macOS also accepts `logsInAutomatically`. |

## The guest channel

The daemon connects to the guest tools through virtio sockets on Apple's
backend and a virtio serial channel on QEMU. Neither transport needs the
guest's network or SSH.

The control channel carries JSON messages for guest status, power, clock,
clipboard, setup progress, and the window list for Seamless Mode. Guest tools advertise their capabilities so
the daemon can support different installed versions.

The macOS agent has a root daemon for system operations and a login-session
process for clipboard and accessibility. The Windows agent similarly uses a
system service and a session process.

## Seamless Mode

In [Seamless Mode](../features/windows-guests.md#seamless-mode), the Windows
agent's session process lists the visible top-level windows, including the
shell's own such as Start, and sends their frames, front to back. Windows' event
hooks tell it when a window opens, closes, moves, or comes forward. It sends the
list at once, ahead of the picture with the change, and again once the desktop
has been composed with it. It checks every half second for anything the hooks
miss. The app sizes the guest's display to the
Mac's visible screen area. It shows each guest window in a borderless Mac window
that displays only that window's part of the display. Input in that window goes
to the guest's matching pixels. The app moves its windows when the display next
updates after a new list arrives, so that a window's frame and its picture
change together.

While the list is wanted, the agent hides the taskbar and the desktop and puts a
window of its own behind all others. It is a near black, red 1, green 0, and
blue 1, which pictures almost never have. The daemon's VNC client makes that
colour transparent. For SPICE, the app's Metal shader does it. Whatever
the display shows before the app has heard of a change, such as the place a
window has just left, is see-through rather than black. Windows' panels, such as
Start, Search, and menus, are larger than what they draw, which leaves room for
a shadow. Wherever the backdrop is behind such a panel, the agent finds the
panel's edges where black ends, along the middle of each side. It sends only
that part, so the Mac window holds just the panel. Where another window is
behind instead, it uses the edges it found before. If it has none, it puts the
backdrop right behind the panel for one composed frame to find them. The agent also turns
off Windows' animation effects, as **Settings > Accessibility > Visual effects**
does, so that panels and windows don't slide or fade where the Mac has no window
for them. When the list is no longer wanted, the agent restores the taskbar, the
desktop, and the animation settings. A session process that ends in Seamless
Mode does this when it starts again, and the service restarts one that ends
while its user is still logged in.

A press in a guest window waits for the agent to say whether it is on the
window's title bar, which the agent asks Windows with `WM_NCHITTEST`. On a title
bar, the app moves the Mac window with the pointer itself and has the agent move
the guest's window once it is dropped. Otherwise the press, and whatever the
mouse did while it waited, go to the guest.

The agent marks windows that have sizing borders as resizable. The app makes
the Mac window for each of these a few points larger on every side than the
guest's window. That band is see-through but takes clicks, and it shows the Mac's
resize pointers. A press in it, or just inside the edge, resizes the window on
the Mac. As the edge moves, the app shows that much more or less of the guest's
display and has the agent resize the guest's window to match, until it is let
go.

The daemon keeps the VNC or SPICE connection to QEMU. All the guest's windows
share one XPC display connection. The app crops each window from the same frame.

## Jobs in the guest

The daemon checks **Allow Automation** before accepting a job. Commands and file
copies use the guest tools, with a separate stream for each job's input,
output, and result. File copies use `tar` at both ends.

## Controlling a desktop

`swiftvm control` and `swiftvm mcp` send the daemon a list of steps, which
`MachineController` in the `AgentControl` module carries out. Steps run without a
process or a socket between them, and the outcome comes back as one document.

| Part | Where it happens |
| --- | --- |
| The screen, the mouse, the keyboard | The daemon uses a hidden display view on Apple's backend or the VNC or SPICE connection to QEMU |
| Reading text off the pixels | The daemon uses Apple's Vision framework |
| What is on the screen by its parts | The guest tools read the accessibility tree through macOS accessibility, AT-SPI on Linux or UI Automation on Windows. The daemon turns it into a list |
| Text the keyboard has no keys for | Guest tools |

The daemon keeps each machine's numbers between calls, by what an element is and what
it says, so they stay from look to look. A number from an earlier look is looked up
again before it is used if the screen may have changed. The AT-SPI helper on Linux
stays running with its libraries loaded, and answers each job from a fork of itself.

`swiftvm control <machine> allow` grants the macOS guest tools Accessibility,
screen recording and Full Disk Access through System Settings in the guest, using
the supplied administrator password. The commands they run inherit these.
See [Automation](../features/automation.md) for commands and requirements.

## Networking

Machines on the shared network use one NAT network managed by vmnet. The
daemon sets address reservations when it creates the network and releases
it when the last machine using it stops.

The daemon relays forwarded ports, allowing forwards to change while machines
run. It selects a private address range that is available on the Mac. See
[Networking](../features/networking.md).

## Creating machines

| Guest | Installation |
| --- | --- |
| Linux, Quick Create | Download and verify a cloud image, prepare its disk, and provide the account, SSH key, guest tools, and setup scripts through cloud-init |
| Linux, installer disc | Create an empty disk and attach the chosen ISO |
| macOS | Install an IPSW restore image; supported guests create an account on first start, with the SSH key and guest tools added when SSH setup is enabled |
| Windows | Install Windows 11 for Arm with an answer file, then add the account, drivers, and guest tools; optional SSH setup needs Windows Update access |

Linux [setup scripts](../features/setup-scripts.md) run in a systemd service
after cloud-init. The runner records completed scripts and reports progress
through the guest tools. Interrupted setup resumes with the unfinished script.

## Snapshots and templates

A snapshot copies a machine's disk, firmware, and any saved memory into its
package. A running machine is suspended for the copy and resumed afterwards.
APFS clones share unchanged disk blocks; other file systems use full copies.

A template is an independent `.swiftvmtemplate` package containing a disk,
firmware, and configuration. It excludes saved memory, snapshots, and logs.
Creating a machine from it copies those files and assigns a new identity.

See [Snapshots](../features/snapshots.md) and [Templates](../features/templates.md)
for usage and restrictions.
