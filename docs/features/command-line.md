# Command Line

`swiftvm` does from a terminal what the app does from the menu bar. It drives
the running app, so SwiftVM must be open.

To run Linux machines without the app, on a Mac or on a Linux server, or from
your own app, use [`svm`](../svm/README.md), a separate command line that needs
nothing else.

## Install

Homebrew puts `swiftvm` on your `PATH`. Otherwise choose **Settings… → Command
Line → Install Command Line Tool…**, which links `/usr/local/bin/swiftvm`. The
tool itself is inside the app, at `SwiftVM.app/Contents/Helpers/swiftvm`.

## Basics

```bash
swiftvm help                 # every command
swiftvm list                 # your machines
swiftvm info web-server      # one machine in detail
swiftvm stats                # CPU and memory of the running machines
```

`<machine>` is a machine's name, its [SSH name](ssh.md), or its UUID.

## Machines

| Command | What it does |
| --- | --- |
| `list` | List virtual machines, and those still being created or that failed to be |
| `info <machine>` | Show one machine in detail |
| `stats [<machine>]` | Show how much CPU and memory the running machines use on your Mac, or one machine |
| `create <system> [options]` | Create a machine and start it, unless `--no-start` is given |
| `create --template <template> [options]` | Create a machine from a [template](templates.md#creating-a-machine-from-one) |
| `clone <machine> [name]` | Copy a machine that is shut down |
| `move <machine> <folder>` | Move a machine that is shut down to [another folder or disk](virtual-machines.md#where-machines-are-kept), and wait until it is there |
| `resize <machine> <GB>` | Grow the disk of a machine that is shut down |
| `compression <machine> on\|off` | Enable or disable [disk compression](disks.md#keeping-the-disk-compressed) for a shut-down Linux or Windows machine |
| `open <machine>` | Show the machine's window |
| `delete <machine>` | Move a stopped machine to the Trash, or delete it for good if set so in Settings. A machine still being created is cancelled, and one that failed to be is cleared, which frees its name |

`<system>` is `macos`, `windows`, or a Linux image: `ubuntu-26.04`,
`ubuntu-24.04`, `debian-13`, or `arch`.

`create` waits for the machine to be created and started, not for setup inside
the guest to finish. `swiftvm wait <machine>` waits for that: until the machine is
ready for `exec`, `cp` and `desktop`. It also waits for a machine that is still being
created, so it can follow a `create` that was interrupted or run in the background.

Stopping `create` with Ctrl-C doesn't stop the creation: the app goes on with it,
and `create` says so as it stops. `swiftvm list` shows the machines still being created,
and `swiftvm delete <machine>` cancels one, which frees its name.

To keep the password out of the command line and shell history, pipe it to
`create` or redirect a file. `--password-stdin` refuses to read from a terminal
because it can show what you type.

```bash
swiftvm create debian-13 --name web-server --user username --password-stdin < /secure/guest-password
```

`--password-stdin` reads until EOF, so close the pipe after writing. Give it
one nonempty UTF-8 line of up to 4096 bytes. It removes one optional final LF
or CRLF, which doesn't count toward the limit, and keeps spaces and tabs.
NUL and other line breaks, including Unicode separators, are rejected before
creation starts. Use either `--password-stdin` or `--password <password>` once,
not both.

`swiftvm scripts` lists the [setup scripts](setup-scripts.md) for `--script`:
SwiftVM's [built-in scripts](setup-scripts.md#built-in-scripts), and
[your own](setup-scripts.md#your-own-scripts). With a Linux image, as in
`swiftvm scripts debian-13`, it lists those for that image.

| `create` option | What it sets |
| --- | --- |
| `--name <name>` | The machine's name |
| `--cpus <n>` | Processors |
| `--memory <GB>` | Memory |
| `--disk <GB>` | Disk size |
| `--user <name>` | The account's name |
| `--password <password>` | Give the account's password on the command line. Automatic macOS setup, Windows, and Linux desktop scripts need a password |
| `--password-stdin` | Read the account's password from a file or pipe instead |
| `--location <folder>` | Keep the machine in this folder instead of the one for new machines |
| `--no-ssh-key` | Don't install your SSH key in the account. Linux then needs a password; macOS leaves Remote Login off |
| `--rosetta` | Linux: run x86-64 programs with [Rosetta](linux-guests.md#rosetta), using Apple's backend without GPU acceleration; can't be combined with `--gpu` |
| `--nested-virt` | Linux: let the guest run virtual machines of its own with KVM ([nested virtualization](linux-guests.md#nested-virtualization)). Needs an M3 or later; can't be combined with `--gpu` |
| `--gpu` | Linux: enable [graphics acceleration](linux-guests.md#graphics-acceleration). Windows: install the experimental [3D driver](windows-guests.md#graphics-acceleration). Off by default for both, including Omarchy |
| `--no-gpu` | Linux: use Apple's backend without GPU acceleration, with suspend support. Windows: install the display-only driver, which stays sharp at any window size |
| `--compressed` | Linux and Windows: keep the disk [compressed](disks.md#keeping-the-disk-compressed) from the start |
| `--ipsw <file>` | macOS: install this restore image instead of downloading the latest |
| `--iso <file>` | Windows: install this Windows 11 Arm64 ISO instead of downloading |
| `--script <name>` | Linux: run a [setup script](setup-scripts.md) on the first start, by its name in `swiftvm scripts`. A desktop needs a password |
| `--script <file>` | The same with a file, by its path: `./mine.sh` |
| `--script … --script …` | Several, which run in that order |
| `--no-start` | Don't start the machine when it is ready |

With `--template`, the machine keeps the template's system and account, and
only `--name`, `--cpus`, `--memory`, `--disk`, `--location`, and `--no-start`
apply. `--disk` then grows the disk beyond the template's.

## Power

For scripts, [structured output](#structured-output) is available for the power commands below and for `list`, `info`, `wait`, and `network`.

| Command | What it does |
| --- | --- |
| `start <machine>` | Start, or resume a suspended machine |
| `stop <machine>` | Shut down and wait |
| `restart <machine>` | Shut down and start again |
| `suspend <machine>` | Save the machine's state to disk |
| `pause <machine>`, `resume <machine>` | Freeze the machine in memory, and continue |
| `force-stop <machine>` | Stop immediately |
| `discard-state <machine>` | Throw away a suspended machine's saved state |

## Structured output

Add `--json` once, at the end of `list` (or `ls`), `info`, `start`, `stop`, `restart`, `suspend`, `pause`, `resume`, `force-stop`, `discard-state`, `wait`, or `network`:

```sh
swiftvm list --json
swiftvm info <UUID> --json
swiftvm stop <UUID> --json
swiftvm wait <UUID> --timeout 60 --json
swiftvm network <UUID> shared --json
```

These commands emit one compact UTF-8 JSON document followed by a newline on stdout, with no table or progress text. Exit status is `0` for success and `1` for failure. Argument errors, an unavailable app/socket or invalid control response, and server refusals use the same result format. Error messages are for people; branch on `error.kind`. Normal failures do not also print to stderr. If stdout itself cannot be written, the tool reports that on stderr and exits `1`.

The version 1 result has these fields. Optional fields are omitted when unavailable; readers should tolerate additional fields.

| Field | Meaning |
| --- | --- |
| `schemaVersion` | `1` |
| `command` | The CLI command; `ls` is reported as `list` |
| `ok` | Whether the command succeeded |
| `machines` | The affected machines, or the complete list; always an array, including on failure |
| `creations` | Optional array of unfinished or failed creations from `list`: `name`, `system`, `status`, optional `fraction` from 0 to 1, and optional `error` message |
| `note` | Optional explanation or remaining action from the app |
| `error` | Present on failure: `kind` is `arguments`, `connection`, or `server`, and `message` explains why |

Each machine contains its canonical UUID in `id`, plus `name`, `state`, `system`, `cpuCount`, `memorySize`, `diskAllocated`, and `diskCapacity`. Memory and disk values are integer bytes. `family`, `address`, and `sshAlias` are optional. Use the UUID for later requests rather than relying on a display name. An empty library produces `"machines":[]`.

`info` and `network` can also include `details`, the app's structured information: `location` (the bundle path), `snapshotCount`, `drives` (`path`, `readOnly`), `sharedFolders` (`name`, `path`, `readOnly`), and optional network, forwarding, guest-tools, clipboard, USB, setup, and automation fields. It contains the reported configuration and capabilities, not a credential-bearing creation request. Older apps can omit fields they do not report.

```json
{"command":"info","error":{"kind":"server","message":"The virtual machine was not found."},"machines":[],"ok":false,"schemaVersion":1}
```

JSON changes rendering only. `stop` still waits for shutdown, `wait` still waits for guest readiness, and `start` still permits saved-state resume; successful startup is not a readiness guarantee. Unsupported control commands reject `--json` on stderr before dispatch rather than treating it as a name or path. Creation keeps its own option/value parser. `exec`, `cp`, and `ssh` payloads are unchanged, and a guest command's `--json` is passed through. Desktop `control --json` uses its existing separate format. Without `--json`, human-readable output remains unchanged.

## Connecting

| Command | What it does |
| --- | --- |
| `ssh <machine> [--vsock] [ssh arguments]` | Open a shell or run a command in the guest. See [SSH](ssh.md) |
| `ip <machine>` | Print the machine's IP address |
| `console <machine> [--wait <seconds>]` | Connect to a Linux guest's [serial console](linux-guests.md#serial-console). `Ctrl+]` leaves |
| `vsock <machine> <port>` | Connect input and output to a port in the guest over its socket device |
| `plug <machine>`, `unplug <machine>` | Plug in the network cable, or pull it |
| `forward <machine> <port>[:<guest port>]` | [Forward a port](networking.md#port-forwarding). `--udp`, `--allow-others` |
| `unforward <machine> <port>` | Stop forwarding it. `--udp` |

## Sharing and devices

| Command | What it does |
| --- | --- |
| `share <machine> <folder>` | [Share a folder](sharing.md). `--read-only` |
| `unshare <machine> <folder>` | Stop sharing it |
| `share-clipboard <machine> on\|off` | Share the clipboard, or stop |
| `attach <machine> <image>` | Plug in a [disc or disk image](disks.md#disc-and-disk-images). `--read-only` |
| `eject <machine> <image>` | Unplug it |
| `usb` | List the [USB devices](usb-devices.md) SwiftVM has |
| `usb attach <machine> <device>` | Hand a USB device to a running machine |
| `usb detach <machine> <device>` | Give it back to your Mac |
| `usb auto <machine> <device> on\|off` | Attach it whenever it is plugged in, or stop |
| `install-tools <machine>` | Install or reinstall the [guest tools](guest-tools.md). Connected tools replace themselves; otherwise use SSH or `--disc`. `--password <password>` supplies macOS sudo over SSH |

## Automation

These work inside a running guest. Requirements vary by guest and command;
see [Automation](automation.md#what-works-where).

| Command | What it does |
| --- | --- |
| `wait <machine>` | Wait until the machine is [ready](automation.md#getting-ready): created, its guest tools answering, its setup done, restarts included, and a desktop that logs in by itself logged in. A setup that failed is reported. `--timeout <seconds>`, 300 by default |
| `control <machine> <action>` | [See and work the guest's desktop](automation.md#the-desktop), on any system and at a login screen: `look`, `click`, `type`, `key`, `set`, `scroll`, `drag`, `wait`, `open`, `clipboard`, `screenshot`. Steps joined with `--then` run in one go. `swiftvm help control` has all of it |
| `exec <machine> [--] <command>` | [Run a command](automation.md#commands) in the guest, and end with its exit status. `--root`, `--user <name>`, `--cwd <folder>`, `--env <name>=<value>`, `--timeout <seconds>` |
| `cp <from> <to>` | [Copy a file or a folder](automation.md#files) into the guest or out of it. The guest's side is `<machine>:<path>`. `--root`, `--user <name>` |
| `control <machine> allow --password <password>` | Have a macOS guest [let the guest tools read its screen](automation.md#macos-guests), once. Quick Create does it by itself |
| `automation <machine> on\|off` | Enable or disable `exec`, `cp`, and `control`. See [Automation](automation.md#turning-it-off) |
| `mcp` | Serve all of this to AI agents as a [Model Context Protocol server](automation.md#mcp) |
| `skill [install]` | Print [what an AI agent needs to know](automation.md#for-ai-agents), or install it as a skill |

## Snapshots

| Command | What it does |
| --- | --- |
| `snapshot <machine> [name]` | Take a [snapshot](snapshots.md) |
| `snapshots <machine>` | List snapshots |
| `revert <machine> <snapshot>` | Go back to a snapshot |
| `rename-snapshot <machine> <snapshot> <new name>` | Rename one |
| `delete-snapshot <machine> <snapshot>` | Delete one |

## Templates

| Command | What it does |
| --- | --- |
| `templates` | List [templates](templates.md) |
| `save-template <machine> [name]` | Save a machine that is shut down as a template. `--snapshot <snapshot>` saves it as it was at a snapshot taken while it was shut down |
| `create --template <template> [options]` | Create a machine from a template |
| `rename-template <template> <new name>` | Rename one |
| `delete-template <template>` | Move one to the Trash. Machines made from it stay as they are |

`<template>` is a template's name, or its ID from `swiftvm templates`.

## Quitting

`swiftvm quit` quits the app. It never asks anything, so it refuses while a
machine is running. While one is being created it refuses too, unless you add
`--cancel-creations`.

It also refuses while machine files are being moved, copied, resized, or
converted, or a dialog is open. Finish or cancel that work first.

## Example

```bash
swiftvm create ubuntu-26.04 --name "Web Server" --cpus 2 --memory 4 --disk 32
swiftvm wait web-server
swiftvm exec web-server --root -- sh -c 'apt-get update && apt-get install -y nginx'
swiftvm share web-server ~/Projects
swiftvm forward web-server 8080:80
swiftvm snapshot web-server "Before upgrade"
swiftvm stop web-server
swiftvm save-template web-server "Web Base"
swiftvm create --template "Web Base" --name "Web 2"
swiftvm start web-server
swiftvm suspend web-server
swiftvm start web-server
```
