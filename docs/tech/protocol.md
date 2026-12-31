# Daemon protocol

The daemon serves requests and state on `control.sock`. The SwiftVM app
also uses a separate XPC connection for each display.
Use [hello](#version-and-features) to discover what the host provides.

## Control socket

Connect to the Unix stream socket `control.sock` in the data folder.

| Copy | Data folder |
| --- | --- |
| Release or unbundled tool | `~/Library/Application Support/SwiftVM` |
| Development bundle | `~/Library/Application Support/SwiftVM-Dev` |
| Either with a nonempty `SWIFTVM_HOME` | The standardized path of that directory |

The host holds an exclusive lock on `library.lock`. The user must own the
directory and lock file, and neither mode bits nor ACLs may give others
write access. The host creates the directory with mode `0700` and sets
the socket to `0600`.

Send one UTF-8 JSON object per line, terminated by LF. The host answers
in order, one line per request. A connection accepts more requests until
a successful [stream request](#streams) takes it over. Keep any bytes
after the reply's LF. They belong to the stream.

Every request has a `command` string. Every reply has `ok bool` and
`machines [MachineSummary]`, empty unless specified. `note string?` carries
instructions or warnings. On failure, `ok` is false and `error string`
explains why. An unknown command or malformed request gets a failure reply.

Missing arguments, inaccessible files, unavailable guests, unsupported
operations and busy machines can all fail. Read the resulting state before
retrying a change. A failure or lost reply can follow a completed action.

### Reading the tables

- `field type` is required for the indicated request or result. `?` marks an optional value. Omit absent fields. Readers ignore unknown fields.
- `[T]` is an array and `map<T>` is an object with string keys and values of type `T`. `int` is a signed 64-bit integer, `u16`, `u32` and `u64` are unsigned integers of the given width, and `double` is a finite number. Preserve integer precision.
- `uuid` is a hyphenated UUID string. `path` is an absolute Mac path string. `url` is a URL string, including the scheme. Socket dates are seconds since 2001-01-01 00:00:00 UTC, with fractions allowed. Sizes are bytes unless indicated. Fields ending in `Gigabytes` count GiB.
- `machine string` selects by UUID, then name, then SSH alias, ignoring case. `machine uuid` requires a library UUID. Use UUIDs from the state stream for edits. `snapshot string` and `template string` accept a UUID or a unique case-insensitive name.
- **Summary** means one entry in `machines`. **Details** adds its `details` object. **Ack** means success with an empty `machines` array. Other results name the reply fields.

## Requests

### Version and features

| Command | Request fields | Result |
| --- | --- | --- |
| `hello` | `protocolVersion int`, `name string`, `features [string]?` | `hello Hello`. Supply a positive major version and a nonblank client name. |

`hello` is optional for clients. When checking an existing host for an
upgrade, the CLI sends `hello` to a daemon to learn its version. It skips
this check and sends the command directly only for an older in-app host.
A negotiating client can send the following line and receive the second
line from a host offering three features.

```jsonl
{"command":"hello","name":"SwiftVM","protocolVersion":1}
{"ok":true,"machines":[],"hello":{"protocolVersion":1,"oldestClientVersion":1,"programVersion":"0.1.0","features":["subscribe","display","configure"]}}
```

| Hello field | Meaning |
| --- | --- |
| `protocolVersion int` | Highest major version the host speaks, currently 1 |
| `oldestClientVersion int` | Lowest client version served, currently 1 |
| `programVersion string` | Host bundle's short version, or `development` without one |
| `features [string]` | Supported command names other than `hello`, plus `interactive` for [interactive requests](#actions-from-the-state-stream) and `display` when the host serves XPC displays |

A host reports its range even to a newer client. Check that the client's
version falls within it, inclusive, and that each feature is listed before
using it. Ignore unfamiliar features. An advertised command can still
require specific hardware, permissions or guest tools.

`ProtocolHello.currentVersion` in `SwiftVMProtocol` applies to both channels.
Additional fields, requests and events keep the version. Only a change
that an existing reader would misinterpret calls for a new major version.

### Actions from the state stream

When `hello` offers `interactive`, set `"interactive":true` for a request
sent on behalf of a person acting in a client that follows the state stream.
Omit it or send `false` for the ordinary command-line behavior below.
Read `ok` and `error` on every reply. Validation and operations that throw
still fail the request. An accepted action can report a later failure in
the machine's `message`. Dismiss it by ID with `dismiss-message`.

| Command | What changes when interactive |
| --- | --- |
| All non-stream requests with `machine` | Require the library UUID. Receiving a request leaves `lastError` alone, even if the client hasn't seen it yet. The host doesn't turn that error into a failure reply or clear it on reply. |
| `revert`, `delete-snapshot`, `rename-snapshot`, `save-template` | A supplied `snapshot` must be a UUID on that machine. |
| `delete-template`, `rename-template` | Require the template UUID. |
| `usb-attach`, `usb-detach` | Require the decimal device ID as a string. A missing ID never selects another device by serial number or name. |
| `delete` | Send `deletePermanently bool` with the value the person confirmed. A missing value or a mismatch with `settings.deletesMachinesPermanently` prevents deletion. Use `dismiss-creation` for a creation. |
| `stop`, `restart` | Reply with Summary after asking the guest. Follow `state`, `isRestartPending` and `message` for the outcome. A power-button prompt sets `shutdownConfirmation.interactive` to true. |
| `start`, `start-recovery`, `force-stop`, `pause`, `resume`, `suspend`, `discard-state`, `revert` | Read machine errors from `message` on the stream. |
| `share` and `unshare` by path, `plug`, `unplug`, `share-clipboard`, `automation` | Read configuration errors from `message`. With a pending error, `share-clipboard` and `automation` return Summary only. |
| `snapshot` | If saving succeeds but resuming fails, the reply includes the saved snapshot. Read the resume error from `message`. |
| `forward` | Reply after saving the rule. Follow `portForwardStatuses` for the bind result. |
| `create-from-form` | Select templates by UUID. After acceptance, success returns the machine. Failure or cancellation returns Ack. Follow `creation` and `creationRemoved` for the outcome. |
| `validate-account` | Omit `password` for macOS or Windows to check just the account name. |
| `compression`, `save-template`, `move` | Cancellation returns success with Summary, the template list or Ack, respectively. |

### Machines and power

| Command | Request fields | Result |
| --- | --- | --- |
| `list` | `machine string?` | Summary if selected. Otherwise all machines in library order and `creations [CreationSummary]`, including failures. |
| `info` | `machine string` | Details. |
| `add-machine` | `location path` | Summary of the imported `.swiftvm` package. |
| `forget-machine` | `location path` | Ack. Remove an unavailable package's library entry, leaving its files alone. |
| `delete` | `machine string` | Pre-deletion summary. Refuses active machines. For a creation, cancel it or clear its failure and return `note string`. |
| `open` | `machine string` | Summary. Show the machine window. Requires a subscriber offering `openWindow`. |
| `start` | `machine string` | Summary. Boot or restore suspended memory. |
| `start-recovery` | `machine uuid` | Ack. Boot an idle, stopped macOS machine in Recovery. |
| `stop` | `machine string` | Summary after shutdown. Fails if the guest stays up. |
| `shutdown-once` | `machine string`, `shutdownMechanism string`, `timeout double?` | Summary and `shutdown Shutdown`. Choose `agent` or `power-button`. Observe for up to 30 seconds by default, greater than 0 and at most 86400. No retry or fallback. |
| `force-stop` | `machine string` | Summary. Stop immediately. Unsaved data can be lost. |
| `pause` | `machine string` | Summary. Keep memory on the Mac. |
| `resume` | `machine string` | Summary. Continue a paused guest. |
| `suspend` | `machine string` | Summary. Save guest state to disk. |
| `discard-state` | `machine string` | Summary. Discard suspended memory so the next start boots fresh. |
| `restart` | `machine string` | Summary. Ask a running guest to shut down and wait for the next run. |
| `restart-at-window-size` | `machine uuid` | Ack. Save the pending window size and request restart. Requires a running, idle machine that sets its display size at startup. |
| `wait` | `machine string`, `timeout double?` | Summary when creation, setup and guest readiness checks finish. The default is 300 seconds, clamped to 0–86400. A stopped guest or expired wait fails. |
| `dismiss-message` | `messageID uuid`, `machine uuid?` | Ack. Clear only the matching machine message, or a host or template error if the machine is omitted. |
| `dismiss-creation` | `creationID uuid` | Ack. Cancel the matching creation or clear its failure. |

`Shutdown` separates delivery from the observed outcome. `ok` means the
host can report the result. Check `delivery string` (`accepted`, `rejected`,
`unknown`, `unsupported`, `already-stopped` or `busy`), `observedState string`,
`timedOut bool` and `requestError string?` before assuming the guest stopped.

### Storage, snapshots and templates

| Command | Request fields | Result |
| --- | --- | --- |
| `clone` | `machine string`, `name string?` | Summary of the new machine. Copy a stopped machine, allowing a full copy. |
| `clone-cow` | `machine string`, `name string?` | Summary of the copy. Fail if native copy-on-write cloning is unavailable. |
| `move` | `machine string`, `location path` | Details after moving a stopped machine into the folder. |
| `cancel-move` | `machine uuid` | Ack. Request cancellation of the move. |
| `resize` | `machine string`, `diskGigabytes int` | Summary. Grow the stopped machine's disk to the given size. Shrinking fails. |
| `compression` | `machine string`, `isOn bool` | Summary. Convert a supported, stopped machine's disk to or from compressed storage. |
| `cancel-conversion` | `machine uuid` | Ack. Request cancellation of the conversion. |
| `snapshot` | `machine string`, `name string?` | Summary and `snapshots [SnapshotSummary]` after saving. A failed resume can report an error after the snapshot is saved. |
| `snapshots` | `machine string` | Summary and `snapshots [SnapshotSummary]`, oldest first. |
| `revert` | `machine string`, `snapshot string` | Summary. Restore the selected snapshot. Send `start` separately to run it. |
| `delete-snapshot` | `machine string`, `snapshot string` | Summary and remaining `snapshots [SnapshotSummary]`. |
| `rename-snapshot` | `machine string`, `snapshot string`, `name string` | Summary and updated `snapshots [SnapshotSummary]`. The new name must be nonblank. |
| `templates` | — | `templates [TemplateSummary]` after rereading the templates folder. Check `note` for a missing folder. |
| `save-template` | `machine string`, `name string?`, `snapshot string?` | `templates [TemplateSummary]` after saving the selected snapshot or a stopped machine. |
| `cancel-template-save` | `machine uuid` | Ack. Request cancellation using the source machine's ID. |
| `delete-template` | `template string` | `templates [TemplateSummary]` after moving the package to the Trash. |
| `rename-template` | `template string`, `name string` | `templates [TemplateSummary]` after assigning a nonblank name. |

### Devices, networking and guest access

`Share` and `Drive` each have `path path` and `readOnly bool`. For ejection,
`path` can also be a unique filename. `Forward` has `hostPort u16`,
`guestPort u16?` (defaults to the host port), `udp bool` (false for TCP)
and `allowsOtherDevices bool` (false for host-only access).

| Command | Request fields | Result |
| --- | --- | --- |
| `share` | `machine string`, `share Share` | Summary. Add a directory or update access at its path. |
| `share` | `machine uuid`, either `folders [Share]` or `itemID uuid` with `isOn bool` | Ack. Add only unshared directories, or set read-only access on the selected share. |
| `unshare` | `machine string`, `share Share` | Summary. Remove by path. |
| `attach` | `machine string`, `drive Drive` | Details. Attach an image as a removable drive. |
| `eject` | `machine string`, `drive Drive` | Details. Eject by path or filename. Ambiguous names fail. |
| `network-interfaces` | — | `networkInterfaces [Interface]`. Check `note` for missing bridging entitlement. |
| `network` | `machine string`, `networkMode string`, `bridgedInterfaceIdentifier string?`, `macAddress string?` | Details. A stopped machine takes `shared` alone, `bridged` with an interface identifier, or `mac` with an address. |
| `plug` | `machine string` | Summary. Connect the first interface. Missing interfaces and transitions fail. |
| `unplug` | `machine string` | Summary. Disconnect the first interface under the same conditions. |
| `forward` | `machine string`, `forward Forward` | Details. Add a port forward. A bind error can leave the rule saved and retrying. |
| `unforward` | `machine string`, `forward Forward` | Details. Remove by host port and transport. |
| `usb-list` | — | `usbDevices [USBDeviceSummary]`. Fails if passthrough is unavailable. |
| `usb-attach` | `machine string`, `usbDevice string` | Details. Attach a present device to a running guest. |
| `usb-detach` | `machine string`, `usbDevice string` | Details. Return an attached device to the Mac. |
| `usb-auto` | `machine string`, `usbDevice string`, `isOn bool` | Details. Add or remove a rule by device make. A saved rule can be removed with the device absent. |
| `install-tools` | `machine string`, `usesDisc bool?`, `password string?` | Details. Set `usesDisc` to attach the disc for manual installation. Otherwise install through the guest tools or SSH. Read `note` for next steps. |
| `install-tools-automatically` | `machine uuid` | Ack. Begin installation if available. Follow progress and instructions on the state stream. |
| `share-clipboard` | `machine string`, `isOn bool` | Details. Linux on Apple virtualization requires shutdown to change sharing. |
| `automation` | `machine string`, `isOn bool` | Details. Allow or deny automation from the Mac. |
| `lock` | `machine string`, `isOn bool`, `password string?` | Details. Lock the guest against the Mac. Unlocking requires an administrator password. |
| `allow-accessibility` | `machine string`, `password string` | Details. Authorize the guest tools on macOS to read the desktop, record the screen and open every file, with the account password. |

For `unshare`, `eject` and `unforward`, `machine uuid` with `itemID uuid`
replaces the path or port parameters and returns Ack. Use the ID from the
configuration so a reused path or port cannot select a different item.

A USB selector is a decimal device ID, `vendor:product` in hexadecimal,
a serial number or a name. Use the ID to resolve ambiguity.

Connected tools can reinstall themselves if they offer `exec` and the
machine allows automation. Otherwise macOS and Linux use SSH, and Windows
needs the disc. A macOS password also requests those permissions.

### Creation and setup

| Command | Request fields | Result |
| --- | --- | --- |
| `create` | `create Create` | Summary after creation and the requested start. |
| `create-with-ssh-identity` | `create Create` | Same as `create` with an explicit SSH identity. Requires one identity selection. |
| `create-from-form` | `create Create` | Summary. Requires a name and reports start errors on the machine. Failed creations remain until dismissed. |
| `distributions` | — | `distributions [Distribution]` with Linux cloud image availability and installers. |
| `scripts` | `system string?` | `setupScripts [SetupScriptSummary]` and `note string` with folder and skipped files. An optional Linux cloud image ID filters the list. An unknown ID fails. |
| `script-catalog` | — | `setupScripts [SetupScriptSummary]` with chooser metadata, `scriptsDirectory path` and `scriptCatalog ScriptCatalog`. |
| `read-setup-script` | `location path`, `create Create?` | `scriptSource string` and `setupScripts [SetupScriptSummary]` for the selected file. Rejects invalid files and files with the same contents as a catalog script selected in `create.scripts`. |
| `save-setup-script` | `name string`, `scriptSource string` | `setupScripts [SetupScriptSummary]` for the new file in the user's scripts directory. |
| `make-scripts-directory` | — | `scriptsDirectory path` after ensuring the directory exists. |
| `validate-setup` | `create Create` | `usesPreparedImage bool`. Requires a Linux cloud image ID, memory and disk sizes. Checks script compatibility, order and resource requirements. |
| `restore-image` | `location path?` | `restoreImage RestoreImage` for a local IPSW or the latest supported macOS image. |
| `detect-windows-iso` | `location path` | `looksLikeWindows bool` based on the volume label. |
| `inspect-windows-iso` | `location path` | `windowsLanguage string` from the installer. Invalid or incompatible media fail. |
| `name-available` | `name string` | `nameAvailable bool`. Blank and taken names return false. |
| `validate-account` | `create Create` | Ack if `user` and the password or SSH choice meet the selected system's account rules. |

`Create` always includes `distribution string` and `start bool`, even for
validation. `start` asks the host to start the created machine. Choose
`macos`, `windows`, a catalog ID, `linux` for a local Linux ISO, or an
empty string when supplying a template.

| Other Create fields | Use |
| --- | --- |
| `name string?`, `location path?` | Unique machine name and destination directory. Omit for an automatic name and the configured machines directory. |
| `cpuCount int?`, `memoryGigabytes int?`, `diskGigabytes int?` | Override recommended sizes. Windows needs at least 4 GiB of memory and a 64 GiB disk. |
| `template string?` | Template name or UUID. Inherit system and account. Only name, location, CPU, memory, disk growth and start choice apply. |
| `user string?`, `password string?`, `installsSSHKey bool?` | Guest account. SSH key installation defaults to true. Windows and provisioned macOS require a password. Linux cloud images need one without a key or when a script requires one. |
| `sshIdentityPath path?`, `usesManagedSSHKey bool?` | Only for `create-with-ssh-identity`. Select an unencrypted private key with matching adjacent `.pub`, or set the managed flag to true. Requires key installation and a new account. |
| `restoreImagePath path?`, `installerPath path?` | Local macOS IPSW or Windows ISO instead of a download. A form also accepts a Linux ISO. |
| `installerURL url?` | Form only. Exact installer URL for the selected Linux catalog ID. Choose one source. Linux installers set up their own accounts and software. |
| `scripts [string]?`, `scriptSources map<string>?` | Ordered Linux cloud setup script IDs or absolute paths. For files picked in a form, include the source by path in both validation and creation. |
| `fullName string?`, `logsInAutomatically bool?` | Forms and account checks. macOS and Windows accept a full name. macOS automatic login defaults to true. |
| `windowsDisplay DisplayPixels?` | Form only. Windows initial size, 1–8192 per axis, scale 1–4. |
| `rosetta bool?`, `nestedVirtualization bool?` | Linux on Apple virtualization. Require host support. Rosetta applies to cloud images. Both default to false. |
| `compressed bool?`, `acceleratesGraphics bool?` | Compressed storage and QEMU GPU acceleration for Linux or Windows. Both default to false. Acceleration excludes Rosetta and nesting. |

### Configuration and host actions

| Command | Request fields | Result |
| --- | --- | --- |
| `configure` | `machine uuid`, `changes Changes` | Ack. Apply only the fields supplied. Invalid combinations fail. |
| `set-machines-directory` | `location path?` | Ack. Set the directory for new machines or omit to reset. |
| `set-templates-directory` | `location path?` | Ack. Select the templates directory or omit to reset. Refused during template saves. |
| `set-downloads-directory` | `location path?` | Ack. Select the download cache or omit to reset. |
| `set-deletes-machines-permanently` | `isOn bool` | Ack. True bypasses the Trash when deleting machines. |
| `set-prefers-dxmt` | `isOn bool` | Ack. Set the Windows graphics preference. |
| `set-ssh-include` | `isOn bool` | Ack. Add or remove the SwiftVM include in the user's SSH configuration. |
| `refresh-graphics` | — | Ack. Refresh graphics availability in host state. |
| `install-d3dmetal` | `location path` | Ack. Install D3DMetal from the selected source. |
| `remove-d3dmetal` | — | Ack. Remove the host's D3DMetal installation. |
| `install-rosetta` | `isOn bool` | Ack. Requires true after the user accepts Apple's license. |
| `add-runner` | `runner RunnerRequest` with one repository | Ack with a `note`. Checks the token with GitHub, then runs the repository's [jobs](#github-runners) in the background, also after the next login. Repeat it to replace the settings. |
| `remove-runner` | `runner RunnerRequest` with one repository, of which only `name` counts | Ack with a `note` if a job is still running, which finishes. Deletes the token. |
| `make-runner-image` | `runner.image RunnerImageRequest` | Ack at once. Builds the template `runner-<system>`, whose progress is in the [host state](#github-runners). Fails when there is one and `replaces` isn't true |
| `quit` | `cancelsCreations bool?`, `daemonOnly bool?` | Ack before host exit. `daemonOnly` skips the apps and their dialogs. Active guests, file operations and open dialogs block quit. Work in progress on new machines requires explicit cancellation. |
| `quit-decision` | `decision string` | Ack. `leaveRunning` leaves work alone. After user confirmation, `suspend` or `shutDown` cancels pending work and stops guests, forcing a stop if needed. Retry after transitions or pending restarts. The daemon stays available. |

| Changes fields | Rules |
| --- | --- |
| `name string?`, `sshAlias string?`, `sshUser string?`, `sshPort u16?` | Ignore blank names and aliases. The alias must be available and the port positive. |
| `cpuCount int?`, `memoryGigabytes int?` | Shut down first. Use positive values within the host limits. |
| `widthInPixels int?`, `heightInPixels int?`, `automaticallyResizes bool?` | Shut down first. Set both dimensions together, each 1–8192. |
| `tpm bool?`, `secureBoot bool?`, `rosetta bool?`, `nestedVirtualization bool?` | Shut down first. TPM is for Windows. The other three require Linux on Apple virtualization. |
| `bridgedInterfaceIdentifier string?`, `macAddress string?` | Shut down first. An empty identifier selects shared networking. |
| `outputEnabled bool?`, `inputEnabled bool?` | Speaker and microphone settings apply on the next boot. |
| `capturesSystemKeys bool?`, `allowsAutomation bool?`, `sharesClipboard bool?` | Keyboard capture and automation apply live. Linux on Apple virtualization must shut down for clipboard changes. |
| `usbDevice string?`, `connectsAutomatically bool?` | Supply both. Use a present device's decimal ID or a saved `vendor:product` to remove a rule. |

### Streams

| Command | Request fields | Result after the reply |
| --- | --- | --- |
| `console` | `machine string` | Summary, then raw serial bytes both ways. The host adds connection notices and keeps the console across guest restarts. A backlog over 4 MiB ends the session. |
| `vsock` | `machine string`, `port u32` | Summary, then raw bytes both ways to the guest socket. Ports 0, 717 and 718 are reserved. An unreachable port fails before upgrade. |
| `job` | `machine string`, `job Job` | Summary, then [job frames](#job-frames). Requires connected guest tools offering that operation. |
| `control` | `machine string`, `control ControlCall` | Summary, then a [desktop outcome](#desktop-control) in job frames. Send nothing after the request. |
| `subscribe` | — | Ack, then one [state event](#state-stream) per line. Use a separate connection for commands. |
| `serve-runners` | `runner RunnerRequest` | Ack, then one [runner event](#github-runners) per line. Send `{"finish":true}` as a line to take no new jobs. Closing the connection ends running jobs. |

Both `job` and `control` require a running, unlocked guest with automation
allowed. Closing the connection requests cancellation. A stream failure
after acceptance cannot change the initial reply.

## Response objects

### Machine summaries

| Object | Fields |
| --- | --- |
| MachineSummary | `id uuid`, `name string`, `state string`, `system string`, `family string?`, `address string?`, `sshAlias string?`, `cpuCount int`, `memorySize u64`, `diskAllocated u64`, `diskCapacity u64`, `details MachineDetails?`, `usage Usage?` |
| Usage | `cpuPercent double` (100 per busy core), `memoryBytes u64` (host process footprint) |
| CreationSummary | `name string`, `system string`, `status string`, `fraction double?` (0–1 for the current step), `error string?` |
| SnapshotSummary | `id uuid`, `name string`, `createdAt date`, `includesMemory bool` (resumes saved memory) |
| TemplateSummary | `id uuid`, `name string`, `createdAt date`, `system string`, `cpuCount int`, `memorySize u64`, `diskAllocated u64`, `diskCapacity u64` |
| USBDeviceSummary | `id u64` (valid until unplugged), `name string`, `identifier string` (`vendor:product`), `manufacturer string?`, `serialNumber string?`, `machine string?` (holder's name) |
| Interface | `identifier string` (host interface ID), `name string` (display name) |

`state` and `observedState` use `stopped`, `starting`, `running`, `paused`,
`suspending`, `suspended`, `restoring` or `stopping`. `system` is the OS
description. `family` is `macOS`, `linux` or `windows`. Disk allocation
measures space used on the host. Capacity is the virtual size.

| MachineDetails fields | Meaning |
| --- | --- |
| `location path`, `snapshotCount int` | Bundle and saved snapshot count |
| `macAddress string?`, `networkMode string?`, `bridgedInterfaceIdentifier string?` | First interface address, `shared` or `bridged`, and bridge selection |
| `drives [Drive]`, `sharedFolders [Folder]` | Attached images and shares. A Folder adds `name string` to Share. |
| `forwards [ForwardStatus]?` | Forward fields with `guestPort u16` required and `status string?` set to `starting`, `listening` or a failure reason when known |
| `guestTools GuestTools?`, `sharesClipboard bool?` | GuestTools has `version string?` and `kernel string?`. Sharing is the configured clipboard policy. |
| `usbDevices [USBDeviceSummary]?`, `usbAutoConnect [string]?` | Attached devices and automatic rules rendered as names with identifiers |
| `setup Setup?` | `name string?`, `state string` (`pending`, `running`, `finished` or `failed`), `step string?` |
| `automation Automation?`, `locked bool?` | Automation has `isAllowed bool` and `features [string]` for guest jobs. Lock state requires tools that report it. |

### Creation choices

| Object | Fields |
| --- | --- |
| Distribution | `id string` (catalog selection), `distribution string` (Linux distribution), `name string`, `summary string`, `hasCloudImage bool`, `installers [Installer]` |
| Installer | `name string`, `url url` |
| SetupScriptSummary | `id string`, `name string`, `summary string?`, `category string?`, `systems [string]` (empty for any), `minimumMemoryGigabytes int?`, `minimumDiskGigabytes int?`, `isBuiltIn bool`, `isDesktop bool?`, `requiresPassword bool?`, `restartsWhenDone bool?`, `recommendsGraphicsAcceleration bool?` |
| ScriptCatalog | `skipped [Skipped]`, `newScriptTemplate string`, `maximumPerMachine int`. Each Skipped has `fileName string` and `reason string`. |
| RestoreImage | `os GuestOS`, `majorVersion int`, `supportsProvisioning bool`, `minimumProvisioningVersion int?`, `minimumCPUCount int?`, `minimumMemorySize u64?`, `isCached bool`, `downloadSize int?`. Missing minimums mean this Mac cannot run the image. |
| GuestOS | `family string`, `distribution string?`, `productName string?`, `build string?` |
| DisplayPixels | `width int`, `height int` in pixels, `scale double` in pixels per point |

## Job frames

Each frame is a one-byte kind, a four-byte unsigned big-endian payload
length, then exactly that many bytes. Split writes at 65536 bytes.
Skip unknown kinds by length. Reject truncated frames and lengths over
1048576 bytes.

| Kind | Direction | Payload |
| --- | --- | --- |
| 0 | Client to host | `exec` stdin bytes. An empty frame ends input without closing the connection. |
| 1 | Host to client | Standard output or result bytes. Concatenate frames of this kind. |
| 2 | Host to client | Standard error bytes |
| 3 | Host to client | Final JSON object with `status int?` (exit code), `signal int?` and `error string?`. Both numbers are signed 32-bit. |

Read through kind 3 before closing. A missing end frame leaves the result
unknown. Treat guest output as untrusted data.

### Guest jobs

`Job` has `type string` and the fields for that type in the same object.
The encoded job line must be shorter than 256 KiB. The daemon checks the
guest's features separately from the control handshake.

| Type | Fields | Operation |
| --- | --- | --- |
| `exec` | `arguments [string]`, `user string?`, `directory string?`, `environment map<string>?` | Run the argument vector directly. The account defaults to the machine's SSH user, then the logged-in user. |
| `keys` | `text string?`, `keys [string]?` | Type literal text or key chords such as `ctrl+c`. |
| `tree` | `application string?`, `depth int?`, `all bool?`, `front bool?` | Read the accessibility tree. Filter by application, limit depth, include containers or expand only the front application. |
| `element` | `element string`, `action string`, `text string?`, `actionName string?` | Use a tree part's ID to `press` an optional named action, `set` text or `focus`. |
| `permission` | `action string`, `access string?` | `check`, `ask` for an access or `finish` the interaction. `access` is `accessibility` (the default), `screenRecording` or `fullDiskAccess`. Send the last two only to an agent that offers `full-access`. |

`tree` outputs JSON with `applications [Part]` and `truncated bool?`.
Each Part has `id string`, `role string`, `identifier string?`, `name string?`,
`description string?`, `value` (optional string or number), `states [string]?`,
`actions [string]?`, `bounds [int]?` and `children [Part]?`.

`permission` outputs JSON with `isAllowed bool`, `scale double` (pixels per
point), `settings [int]?` and `sheet [int]?`. These rectangles and tree
bounds give left, top, width and height in display pixels.

## GitHub runners

RunnerRequest has `repositories [Repository]` and `token string?`, a GitHub
token. For `serve-runners` the daemon keeps it in memory only. For `add-runner`
it goes into the login keychain, and can be left out for a repository that is
added already.

| Repository field | Contents |
| --- | --- |
| `name string` | `owner/repo` on github.com |
| `templates map<string>` | A template's name or UUID by system: `linux`, `macOS` or `windows` |
| `allowsForks bool?` | Run jobs from forks and from events outsiders can influence. Default false |
| `workflows [string]?` | Run only these workflow files, such as `.github/workflows/ci.yml`. Default all |

A `make-runner-image` request has no repositories, but an `image`:

| RunnerImageRequest field | Contents |
| --- | --- |
| `system string` | `linux`, `macOS` or `windows` |
| `replaces bool?` | Build a new template although there is one, which goes once the new one is saved. Default false |
| `xcodePath string?` | For macOS: absolute path of the Xcode to copy into it. Default Apple's Command Line Tools |
| `includesBuildTools bool?` | For Windows: add Visual Studio Build Tools, whose licence the client's user accepts by this. Default false |

An event has `date date`, `message string`, `isProblem bool?` and
`ended int32?`. Only the last event has `ended`, the status for the client to
exit with. What keeps the daemon from starting comes as such an event too, not
in the reply. Messages can contain names from the repository.

The repositories that were added are in `runners` of the
[host state](#host-state), a RunnerSnapshot.

| Object | Fields |
| --- | --- |
| RunnerSnapshot | `repositories [ServedRepository]`, `images [Image]` (templates that are being built, or couldn't be; one is gone once its template is there), `problem string?` (why the list couldn't be read) |
| Image | `system string`, `machine string` (the machine it is made in, whose creation tells more while there is one), `step string`, `problem string?` (it came to nothing) |
| ServedRepository | `settings Repository`, `jobs [Job]` (those that have a copy), `queuedJobs int`, `waiting [string]` (why the next job of a system can't start yet), `problems [string]`, `heldBack HeldBack?` (the last job that a setting kept from running), `isRemoved bool` (it is here only until its last job is over) |
| Job | `name string`, `copy string` (its machine's name), `isRunning bool` |
| HeldBack | `date date`, `job string`, `reason string`, `option string` (what would let it run: `--allow-forks` or `--workflow`) |

## Desktop control

`ControlCall` has a nonempty `steps [Step]`. Each Step has `action string`.
The host performs steps in order through the first failure.

A Target is one of `{"number":{"_0":7}}` (element number from a look),
`{"text":{"_0":"Save"}}`, `{"id":{"_0":"saveButton"}}` (author ID) or
`{"point":{"x":80,"y":40}}`. Numbers and coordinates are integers in
the look's coordinate space. Buttons are `left` (default), `right` or `middle`.

| Action | Fields | Meaning |
| --- | --- | --- |
| `look` | `image bool?`, `region [int]?`, `all bool?`, `application string?`, `ocr bool?`, `changes bool?` | Inspect the front app, all apps or a named app. Optionally add a JPEG, crop it to left, top, width, height, read pixels or limit the list to changes. |
| `click` | `target Target`, `button string?`, `count int?` | Click 1–3 times, once by default. |
| `move` | `target Target` | Move the pointer. |
| `drag` | `target Target`, `to Target`, `button string?` | Drag between targets. |
| `scroll` | `target Target?`, `direction string?`, `amount int?` | Scroll `up`, `down`, `left` or `right` by 1–100 notches. Defaults to three down at screen center. |
| `type` | `text string` | Type text. |
| `key` | `keys [string]` | Press a nonempty sequence of key chords. |
| `set` | `target Target`, `text string` | Replace the target's text. |
| `focus` | `target Target` | Give the target keyboard focus. |
| `wait` | `text string?`, `gone string?`, `id string?`, `idGone string?`, `timeout double?` | Choose one text or ID to appear or disappear, or none for a settled screen. Defaults to 30 seconds or 10 for settling, limited to 0–600. |
| `screenshot` | — | Capture the full display as PNG. |
| `open` | `text string` | Open an application, file or URL in the guest. |
| `clipboard` | `text string?` | Set guest clipboard text or omit to read it into `note`. |

Concatenate output frames and decode one JSON object with `results [Result]`.
A successful end frame reports delivery. Inspect the last result for a step error.

| Object | Fields |
| --- | --- |
| Result | `action string`, `error string?`, `timedOut bool?`, `note string?`, `look Look?`, `image string?` (base64), `milliseconds int?` |
| Look | `machine string`, `system string?`, `width int`, `height int`, `scale double` (display pixels per look pixel), `sequence int`, `applications [string]` (front first), `front string?`, `elements [Element]`, `removed [Element]?`, `changed [int]?` (element numbers), `omitted int?` (count), `notes [string]?` |
| Element | `number int`, `role string`, `name string?`, `value string?`, `states [string]?`, `frame [int]?` (left, top, width, height), `depth int`, `id string?` (author ID) |

## State stream

After the `subscribe` reply, read one JSON object per line with `event string`
and a `payload` where listed. Send nothing. Further input or EOF ends the subscription.

| Event | Payload | Apply in receive order |
| --- | --- | --- |
| `snapshot` | Object with `machines [MachineSnapshot]`, `creations [CreationSnapshot]` and `host HostSnapshot` | Always first. Replace all state and take library order from the arrays. |
| `machine` | MachineSnapshot | Add or replace the whole machine by ID. |
| `machineRemoved` | UUID string | Remove that machine. |
| `creation` | CreationSnapshot | Add or replace the whole creation by ID. |
| `creationRemoved` | UUID string | Remove that creation. |
| `host` | HostSnapshot | Replace the whole host, including settings, templates and unavailable machines. |
| `openWindow` | UUID string | Show that machine for `open`. Only subscribers that offered `openWindow` in `hello.features` on this connection receive it. |
| `appQuit` | Deadline in uptime nanoseconds (DispatchTime) | Only subscribers that offered `appQuit` in `hello.features` receive it after quit checks. Quit without prompting before the two-second deadline. After that the daemon refuses quit and the app ignores the event. |

The first change opens a 100 ms window. Each changed entity contributes
at most its latest value or removal. Unchanged values drop out. Different
entities in a batch have no defined relative order. A short-lived entity
can disappear between reports.

Skip an unknown event kind, including its payload. A malformed known
event breaks the stream. If eight batches are pending, the next batch
closes the connection. On loss, subscribe again for a fresh snapshot.

### Machine and creation state

`CreationSnapshot` has `id uuid`, `name string`, `os GuestOS`, `status string`,
`fraction double?`, `errorMessage string?` and `machineID uuid?`. The last
field links a successful creation to the machine, which has its own ID.

| MachineSnapshot fields | Meaning |
| --- | --- |
| `id uuid`, `bundlePath path`, `configuration VMConfiguration`, `state string` | Machine identity and current settings. The name is in the configuration. |
| `activity string?`, `activityProgress double?` | `takingSnapshot`, `reverting`, `duplicating`, `resizingDisk`, `convertingDisk`, `moving` or `savingTemplate`, with progress when known |
| `snapshots [VMSnapshot]`, `usage Usage?`, `allocatedDiskSize u64`, `diskGrowthNote string` | Saved states, host footprint, disk allocation and guest growth instructions |
| `setupTitle string?`, `setupActivity string?`, `address string?`, `sshCommand string?` | Setup progress and guest access |
| `message Message?`, `lastError Message?`, `notice Message?` | Current message, error and notice. A Message has `id uuid`, `title string`, `message string`, `copyableText string?`. |
| `canSuspend bool`, `isRestartPending bool` | Available power actions and pending start |
| `shutdownConfirmation ShutdownConfirmation?` | The guest is waiting for someone to confirm shutdown on its screen. |
| `hasDisplay bool`, `displaySize DisplayPixels?`, `wantedDisplaySize DisplayPixels?`, `hasStartingDisplaySize bool`, `startsAtDisplaySize bool`, `isDisplaySharp bool` | Display presence, actual and requested sizes, startup sizing and sharpness |
| `offersGuestTools bool`, `isInstallingGuestTools bool`, `guestToolsProgress GuestToolsProgress?`, `guestToolsActionTitle string`, `guestToolsVersion string?` | Installation availability, progress (`status string`, `fraction double?`), action label and connected version |
| `fileTransfer FileTransferProgress?` | Active drag-and-drop transfer (`direction` `toGuest` or `fromGuest`, `itemCount int`, `completedItems int`, `itemName string?`, `bytesTransferred u64`, `totalBytes u64?`) |
| `isLocked bool`, `offersLock bool`, `hasAgentMountedSharedFolders bool`, `canShowGuestWindows bool` | Guest access, shared folders and Seamless availability |
| `usbDevices [USBDevice]`, `portForwardStatuses map<Relay>` | Attached devices and relays keyed by forward UUID. Each Relay has `status string` (`starting`, `listening` or `failed`) and `reason string` on failure. |

`ShutdownConfirmation` has `id uuid` and `interactive bool`. A `stop` or
`restart` that reaches macOS through the power button sets it until the
guest stops, the request expires or a forced stop begins. An agent shutdown
doesn't set it. Show the machine window once per new ID, including on an
initial snapshot. Bring the app forward only when `interactive` is true.

### Host state

| HostSnapshot fields | Meaning |
| --- | --- |
| `settings Settings` | `downloadsDirectory url`, `deletesMachinesPermanently bool`, `prefersDXMT bool` |
| `machinesDirectory url`, `defaultMachinesDirectory url`, `templatesDirectory url`, `defaultTemplatesDirectory url`, `isTemplatesDirectoryMissing bool`, `defaultDownloadsDirectory url`, `isUsingDefaultDownloadsDirectory bool` | Effective folders, reset destinations and availability |
| `isSSHIncludeInstalled bool`, `subnet string?`, `hostAddress string?`, `isBridgingEntitled bool`, `bridgedInterfaces [Interface]` | SSH include, shared network and bridge choices |
| `usb USB` | `availability string` (`starting`, `available`, `notSigned` or `failed`), `failure string?`, `devices [USBDevice]`, `holders map<uuid>` keyed by decimal device ID, `rules map<[DeviceRule]>` keyed by machine UUID |
| `qemu QEMU` | `isAvailable bool`, `canAccelerateGraphics bool`, `canAccelerateWindowsGraphics bool`, `canUseD3DMetal bool` |
| `windowsGraphics WindowsGraphics` | `d3dMetal url?`, `d3dMetalVersion string?`, `hasRosetta bool`, `directXBackend string?` (`dxmt` or `d3dMetal`) |
| `isNestedVirtualizationSupported bool`, `isLinuxRosettaInstalled bool`, `cpuCount int`, `maximumGuestMemorySize u64`, `maximumDiskGigabytes int` | Host capabilities and limits |
| `recommendations [Recommendation]` | Each has `family string`, `cpuCount int`, `memorySize u64`, `diskCapacity u64` and a suggested `userName string?`. |
| `generalError Message?`, `templateProblem Message?` | Host and template errors |
| `unavailableMachines [UnavailableMachine]` | Each has `url url`, `name string`, `sshAlias string?`, `ipv4Addresses [string]` and `reason`. Its `kind string` is `diskNotConnected` with `volumeName string?` or `unreadable` with `message string`. |
| `templates [Template]` | Each has `template VMTemplate`, `url url?` and `diskGrowthNote string`. |
| `runners RunnerSnapshot?` | The [repositories whose jobs run in the background](#github-runners). Missing from an older daemon. |

`DeviceRule` has `vendorID u16`, `productID u16` and `name string`.
`USBDevice` adds `id u64`, `manufacturer string?` and `serialNumber string?`.

## Display channel

Check for `display` in the hello reply. A foreground daemon without a
registered Mach service cannot offer it. Connect to the launchd service
in the user's GUI session. Only the SwiftVM app can attach. The daemon
checks the peer's effective UID on connection and on each message. XPC
requires a valid signature with the matching app identifier (`com.swiftvm.app`
or `com.swiftvm.app.dev`) and the daemon's own Apple Team ID. Only a
development daemon signed ad hoc accepts a valid signature with the
development identifier alone. This checks no team identity.

1. Start with `com.swiftvm.app.host` or `com.swiftvm.app.dev.host` for a development bundle.
2. With a nonempty `SWIFTVM_HOME`, append `.home-` and the first four bytes of SHA-256 of the standardized data directory path in UTF-8, as eight lowercase hex digits. Use Foundation's `standardizedFileURL.path`. For example, `/private/tmp/test` becomes `/tmp/test`.
3. Append `.display`. For example, the default development service is `com.swiftvm.app.dev.host.display`.

Use one connection per primary display. Each message is an XPC dictionary
with `what string` equal to the message name. Here `int` means XPC signed
Int64, `double` means XPC double, `bool` means XPC Boolean and `data` means
XPC binary data. Objects are dictionaries and lists are XPC arrays.

### Attachment and frames

| Message | Sender | Additional keys and meaning |
| --- | --- | --- |
| `attach` | Client | `machineID uuid`, `protocolVersion int`. Send first, using the client's control version. An unsupported version returns `detach` with a reason. |
| `detach` | Either | The daemon can supply `reason string?`. Ends this attachment. |
| `surface` | Daemon | `slot int`, `surface` (IOSurface XPC object), `width int`, `height int`, `scale double`, `format string` (`bgra8`, `rgba8` or `rgba16Float`), `orientation string` (`topDown` or `bottomUp`), `alpha string` (`opaque`, `premultiplied` or `backdropKey`), `visibleRect Rect?` |
| `frame-ready` | Daemon | `slot int`, `sequence int`, `damage Rect?`. Present the named surface. |
| `release` | Client | `sequence int`. Return that frame after the last GPU read. |
| `cursor` | Daemon | `visible bool`, `mode string` (`absolute` or `relative`). A shape supplies `image data?`, `width int?`, `height int?`, `hotspotX double?`, `hotspotY double?`. Pixels are tightly packed premultiplied BGRA, with hotspot in image pixels. |

The app acts as the person's screen, mouse and keyboard, including when
the guest is locked against automation or waiting for shutdown confirmation.
The CLI uses `control.sock` for screenshots and input, subject to lock and
automation checks. There is no separate attach acknowledgment. The end
of the run or a broken connection releases held input and ends the attachment.

A `Rect` contains `x double`, `y double`, `width int` and `height int` in
pixels. Missing visible or damage rectangles mean the full surface.
`scale` is backing pixels per point. For `opaque`, ignore stored alpha.
For `backdropKey`, make RGB (1, 0, 1) transparent.

For HDR displays, `rgba16Float` carries four half-float components in
extended linear sRGB, eight bytes per pixel. Values above 1 represent
highlights above reference white. Screenshots still use sRGB PNG.

The daemon declares a slot before using it. Import the `surface` with
`IOSurfaceLookupFromXPCObject`. Cache it by connection and slot (0–2)
until replaced or detached. Its contents are stable for the frame only.

One frame is in flight per attachment. Release it within two seconds or
the daemon detaches. Stale releases have no effect. The daemon retains the
newest pending frame and unions missed damage. A full redraw takes precedence.

### Input and sizing

Map client coordinates back through scaling and cropping to the full guest
display. The origin is top left, x increases right and y increases down.
Use finite doubles for positions. `modifiers` uses raw AppKit modifier
flags including side bits. Gesture phases use raw AppKit phase values.

| Message from client | Additional keys and meaning |
| --- | --- |
| `key` | `action string` (`down`, `up`, `flagsChanged`), `keyCode int` (Mac virtual key, 0–65535), `modifiers int`, `repeat bool`, `characters string?`, `charactersIgnoringModifiers string?` |
| `pointer` | `action string` (`enter`, `exit`, `move`, `drag`, `down`, `up`), `x double`, `y double`, `modifiers int`, `buttons int` (held mask), `button int?` (changed bit), `clickCount int?`. Left is 1, middle 2 and right 4. |
| `scroll` | `x double`, `y double`, `deltaX double`, `deltaY double` in AppKit's direction, `precise bool` (precise deltas versus lines), `phase int`, `momentumPhase int`, `modifiers int` |
| `magnify` | `x double`, `y double`, `magnification double` (change), `phase int`, `modifiers int`. Applies to Apple virtualization. |
| `focusLost` | No other keys. Release held keys, modifiers and buttons. |
| `resize` | `width int`, `height int` in pixels (1–16384), `scale double` positive and at most 16 for QEMU. QEMU waits 300 ms after the last request and rounds dimensions down to even numbers. |
| `drop` | `action string` (`enter`, `move`, `perform`, `exit`), `x double`, `y double`. `enter` adds `paths [string]`: absolute paths of the files dragged in. The daemon copies them into the guest and drags them there with the guest's pointer, which takes no other input until the drop is over. |

The daemon answers a drop that the guest can't take with `drop-refused`,
which has no other keys: show that the files can't be dropped there.

Send `enter` and `exit` to bound cursor tracking. The daemon sends absolute
cursor mode. `dx double` and `dy double` describe relative motion and do
not replace the required absolute pointer coordinates.

### Seamless windows

Use one attachment for all crops. The daemon sends the whole display.
A `Region` is a Rect with `windowID int`, a signed guest window identifier.
Positions refer to the guest desktop, including for hit testing.

| Message | Sender | Additional keys and meaning |
| --- | --- | --- |
| `windows` | Client | `enabled bool` starts or stops window reporting when `canShowGuestWindows` is true. |
| `windows` | Daemon | `width int`, `height int` for the screen, `windows [Window]` front to back. Each Window adds `title string`, `focused bool`, `popup bool`, `maximized bool` and `resizable bool` to Region. Treat titles as untrusted text. |
| `regions` | Client | `regions [Region]` with up to 64 crops. A nonempty array enables backdrop transparency. An empty array restores opaque rendering. |
| `activate-window` | Client | `windowID int` brings a known window forward. |
| `move-window` | Client | `windowID int`, `x double`, `y double` set the top left. |
| `resize-window` | Client | `windowID int`, `x double`, `y double`, `width int`, `height int` set the frame. |
| `hit-test` | Client | `request int`, `windowID int`, `x double`, `y double` ask whether a point is on the title bar. |
| `hit` | Daemon | `request int` echoes the request number. `titleBar bool` gives the answer. |

## Saved files

Packages and indexes are part of the compatibility contract. Keep filenames,
keys and values stable. Read missing fields with the defaults in their
decoders. Memory resumes only with the virtual hardware it was saved with.

The model types live in `Packages/SwiftVMProtocol/Sources/SwiftVMProtocol`.
`VMCore` and `VMDaemon` below are under `Packages/SwiftVMKit/Sources`.
`VMCore/VMBundle.swift` uses ISO 8601 date strings for package files.
The same objects on the socket use numeric dates.

| File | Type and contents |
| --- | --- |
| `<machine>.swiftvm/config.json` | `VMConfiguration` in `VMConfiguration.swift`. The machine and its virtual hardware. |
| `<machine>.swiftvm/snapshots/<uuid>/snapshot.json` | `VMSnapshot` in `VMSnapshot.swift`. SnapshotSummary fields plus `configuration VMConfiguration`. `VMCore/VMSnapshot.swift` manages the files. |
| `<name>.swiftvmtemplate/template.json` | `VMTemplate` in `VMTemplate.swift`. `id uuid`, `name string`, `createdAt date`, `configuration VMConfiguration`. |
| `library.json` in the data folder | `VMLibrary.Index` in `VMCore/VMLibrary.swift`. Ordered `bundles [path]`, `details map<Details>?` keyed by path, `machinesDirectory path?`, `stagedBundles [path]?`. `Entry.Details` holds `id uuid`, `name string`, `sshAlias string?`, `ipv4Addresses [string]?` and `bookmark string?` (base64). |
| `templates.json` in the data folder | `VMTemplateLibrary.Settings` in `VMCore/VMTemplate.swift`. `directory path?` and `unfinished [path]?`. The host scans the selected directory for packages. |
| `settings.json` in the data folder | `HostSettings.Values` in `VMDaemon/HostSettings.swift`. `downloadsDirectory path?`, `deletesMachinesPermanently bool?` and the literal key `windowsGraphics.prefersDXMT bool?`. Missing values fall back to app preferences, then defaults. |
| `runners.json` in the data folder | `RunnerSettings` in `VMControl/RunnerSettings.swift`. `repositories [Repository]`, with the [fields of a request](#github-runners). A repository without `templates` uses those called `runner-linux`, `runner-macos` and `runner-windows`. Tokens are in the login keychain, never here. |

### Machine configuration

These are the fields written in a current `VMConfiguration`. State events
omit `ssh.identityFile` even in snapshots and templates. Apply edits through
`configure` to preserve fields the client cannot see.

| Fields | Contents |
| --- | --- |
| `schemaVersion int`, `id uuid`, `name string`, `os GuestOS`, `engine string`, `createdAt date` | Schema 1, machine identity, guest system, `virtualization` or `qemu`, and creation time |
| `cpuCount int`, `memorySize u64`, `disks [Disk]` | Each Disk has `id uuid`, `fileName string`, `capacity u64`, `bus string` (`virtio`, `nvme` or `usb`), `format string` (`asif`, `raw` or `compressed`) and `readOnly bool`. |
| `removableImages [Image]`, `sharedFolders [SharedFolder]` | Drive and Folder fields respectively, each with `id uuid` |
| `display Display` | `widthInPixels int`, `heightInPixels int`, `pixelsPerInch int`, `automaticallyResizes bool`, `adapter string?` (`framebuffer`, `virtioGPU` or `virtioGPU3D`), `acceleratesGraphics bool` |
| `keyboard Keyboard`, `audio Audio` | Keyboard has `capturesSystemKeys bool`. Audio has `outputEnabled bool` and `inputEnabled bool`. |
| `networkInterfaces [NetworkInterface]` | Each has `id uuid`, `networkID string`, `bridgedInterfaceIdentifier string?`, `macAddress string`, `ipv4Address string?`, `isConnected bool`, `portForwards [PortForward]`. |
| PortForward | `id uuid`, `transport string` (`tcp` or `udp`), `hostPort u16`, `guestPort u16`, `allowsOtherDevices bool` |
| `clipboard Clipboard`, `automation AutomationConfiguration` | Clipboard has `isShared bool` and `includesAcceleratedLinux bool`. AutomationConfiguration has `isAllowed bool`. |
| `boot Boot`, `usb USBConfiguration` | Boot has `secureBoot bool`, `rosetta bool`, `nestedVirtualization bool`, `tpm bool`. USBConfiguration has `autoConnect [DeviceRule]`. |
| `ssh SSH` | `alias string`, `user string`, `port u16`, `identityFile path?` |
| `isRunnerCopy bool` | Default false. The machine was made for a GitHub job. The daemon deletes it after the job, or when it next starts. A clone has false, and so do a machine made from a template of it and one that was moved or added from elsewhere. |
| `installation Installation` | `attachesSeedImage bool`, `isProvisioned bool`, `hasHostTimeZone bool`, `hasReportedSetupFailure bool`, `hasDisplayDriver bool`, `hasAcceleratedDisplayDriver bool`, `setupMedia [uuid]` |

## Conformance fixtures

`Packages/SwiftVMProtocol/Tests/SwiftVMProtocolTests/Fixtures` is the
conformance suite for every implementation. Decode the JSON files and
compare encoded values, ignoring whitespace and object key order. Preserve
array order. `HelloRequest.json` and `HelloResponse.json` show negotiation.
Read `StateStream.jsonl` line by line and skip unknown event kinds.

Run `swift test --package-path Packages/SwiftVMProtocol` from the repository
root to check the Swift implementation and command coverage on this page.
