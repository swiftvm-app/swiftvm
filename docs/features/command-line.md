# Command Line

`swiftvm` runs macOS, Linux and Windows virtual machines on your Mac with
or without the SwiftVM app. Both use the same machines. The separate
[`svm` command](../svm/README.md) is retired.

## Install

The [app](../user-guide/getting-started.md#install) includes `swiftvm` at
`SwiftVM.app/Contents/Helpers/swiftvm`. Homebrew links it for you. If you
installed from the DMG, choose **Settings… → Command Line → Install Command
Line Tool…** to link it at `/usr/local/bin/swiftvm`.

For the command line alone, use the SwiftVM Homebrew tap. The `swiftvm-cli`
and `swiftvm` casks conflict because both install the same command.

```bash
brew tap swiftvm-app/tap
brew install --cask swiftvm-cli
```

Upgrading or reinstalling either cask suspends running machines (or shuts
down those that can't suspend) and cancels unfinished creations, so start
the machines and retry the creations afterwards.

Or download `swiftvm-cli-<version>-macos-arm64.tar.gz` and its `.sha256` file
from the [release](https://github.com/swiftvm-app/swiftvm/releases/latest).
Put both files where you want to keep **SwiftVM Host.app** and run these
commands there. Replace `<version>` and use an existing directory on your
`PATH` in place of `~/.local/bin`.

```bash
archive="swiftvm-cli-<version>-macos-arm64.tar.gz"
shasum -a 256 -c "$archive.sha256" &&
  tar -xzf "$archive" &&
  ln -s "$PWD/SwiftVM Host.app/Contents/MacOS/swiftvm" "$HOME/.local/bin/swiftvm"
```

## Basics

```bash
swiftvm help                 # overview
swiftvm help create          # one command
swiftvm help all             # every command and option
swiftvm list                 # your machines
swiftvm info web-server      # one machine in detail
swiftvm stats                # CPU and memory of the running machines
```

`<machine>` is a machine's name, its [SSH name](ssh.md), or its UUID.

## The daemon

The app and `swiftvm` start the same daemon on demand. It runs your machines
and exits after five minutes with no active machines, creations, file
operations or control connections. While a repository is
[served in the background](github-runners.md#in-the-background), it keeps
running.

| Command | What it does |
| --- | --- |
| `swiftvm daemon status` | Show whether the daemon is running, its process ID, program, data folder and launchd label |
| `swiftvm daemon start` | Start the daemon in the background if needed and wait until it's ready |
| `swiftvm daemon stop` | Stop just the daemon. Stop or suspend machines and finish any creations or file operations first. An open app restarts the daemon |
| `swiftvm daemon` | Run the daemon in this terminal |

The background daemon logs to `<data folder>/logs/daemon.log`. The default
data folder is `~/Library/Application Support/SwiftVM`.

The app and CLI replace an older daemon when it's idle. While it's busy,
commands use the compatible daemon and `swiftvm daemon status` reports the
pending upgrade on stderr. An older CLI keeps a newer daemon.

## Machines

| Command | What it does |
| --- | --- |
| `list [--json]` | List machines, including creations in progress and failed attempts. With `--json`, print them [as JSON](#json-for-scripts) |
| `watch [--json]` | Show current state and changes until Ctrl-C. With `--json`, read one snapshot followed by one JSON event per line |
| `info <machine> [--json]` | Show one machine in detail. With `--json`, print it [as JSON](#json-for-scripts) |
| `stats [<machine>]` | Show how much CPU and memory the running machines use on your Mac, or one machine |
| `create <system> [options]` | Create a machine and start it, unless `--no-start` is given |
| `create --template <template> [options]` | Create a machine from a [template](templates.md#creating-a-machine-from-one) |
| `clone <machine> [name] [--require-cow]` | Copy a shut-down machine. Use [`--require-cow`](disks.md#copies-and-snapshots) to fail rather than make a full copy |
| `move <machine> <folder>` | Move a machine that is shut down to [another folder or disk](virtual-machines.md#where-machines-are-kept), and wait until it is there |
| `resize <machine> <GB>` | Grow the disk of a machine that is shut down |
| `compression <machine> on\|off` | Enable or disable [disk compression](disks.md#keeping-the-disk-compressed) for a shut-down Linux or Windows machine |
| `open <machine>` | Show the machine's window. Requires the SwiftVM app to be open and connected |
| `delete <machine>` | Move a stopped machine to the Trash, or delete it permanently if set in Settings. Cancelling a creation or clearing a failed one frees its name |

`<system>` is `macos`, `windows`, or a Linux image: `ubuntu-26.04`,
`ubuntu-24.04`, `debian-13`, `fedora-45`, or `arch`.

By default, `create` returns after the machine starts. Use `swiftvm wait <machine>` to
wait for setup inside the guest to finish before using `exec`, `cp` or
`control`. You can also use `wait` while creation is still in progress.

If you press Ctrl-C during `create`, the daemon continues creating the
machine. Use `swiftvm list` to check progress or `swiftvm delete <machine>`
to cancel.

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

`swiftvm scripts [<system>]` lists the [built-in setup scripts](setup-scripts.md#built-in-scripts)
and [your own](setup-scripts.md#your-own-scripts) for `--script`.
Use `swiftvm scripts debian-13` to list only those for Debian 13.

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
| `--ssh-identity <private-key>` | Choose an [unencrypted SSH key](ssh.md#choose-a-key-for-a-new-machine) with a matching `.pub` file beside it |
| `--managed-ssh-key` | Create or reuse a key in this SwiftVM data folder instead of using a personal key |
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

### JSON for scripts

Add `--json` at the end of `list` or `info` to get one line of JSON:

```bash
swiftvm list --json | jq -r '.machines[] | select(.state == "running") | .name'
swiftvm info web-server --json | jq -r .address
```

`list` prints an object with two arrays, `machines` and `creations`. `info` prints one
machine with the fields it has in `machines`, and `details`:

```json
{"address":"192.168.64.5","cpuCount":2,"details":{"location":"/Users/me/VMs/Web Server.swiftvm","snapshotCount":1},"diskAllocated":4831838208,"diskCapacity":34359738368,"family":"linux","id":"6F0C1B52-3D0A-4E57-9C39-0B7E5C1D2A44","memorySize":4294967296,"name":"Web Server","sshAlias":"web-server","state":"running","system":"Ubuntu 26.04 LTS","usage":{"cpuPercent":3.5,"memoryBytes":2147483648}}
```

`details` is shortened here. It has what `info` shows, such as `networkMode`, `drives`,
`sharedFolders`, `forwards` and `guestTools`.

- Sizes are in bytes. `usage.cpuPercent` counts one of your Mac's cores as 100.
- `id` stays the same when a machine is renamed or moved.
- `state` is `stopped`, `starting`, `running`, `paused`, `suspending`, `suspended`,
  `restoring` or `stopping`. A stopped machine can have an `address` too, the one kept for it.
- `family` is `macOS`, `linux` or `windows`.
- A creation has a `name`, `system` and `status`, a `fraction` from 0 to 1 when progress is
  known, and an `error` once it has failed.
- A field without a value is left out. Later versions can add fields.
- `system` and a creation's `status` and `error` are texts for people. Their wording can change.

The exit status is 0 when the JSON was printed. Otherwise it is 1, with the reason on
stderr and nothing on stdout.

After `start`, `stop` or `network`, check the exit status, then read `info --json`.

## Power

| Command | What it does |
| --- | --- |
| `start <machine>` | Start, or resume a suspended machine |
| `stop <machine>` | Shut down and wait. May retry, switch methods or force-stop |
| `shutdown-once <machine> --via agent\|power-button [--timeout <seconds>]` | Ask once, without retrying, switching methods or forcing a stop |
| `restart <machine>` | Shut down and start again |
| `suspend <machine>` | Save the machine's state to disk |
| `pause <machine>`, `resume <machine>` | Freeze the machine in memory, and continue |
| `force-stop <machine>` | Stop immediately |
| `discard-state <machine>` | Throw away a suspended machine's saved state |

### Ask once and wait

Use `shutdown-once` when a script must leave a machine alone if it doesn't shut down.
Older tools and apps reject the command rather than running `stop`.

```bash
swiftvm shutdown-once web-server --via agent --timeout 10
```

Choose `--via agent` to ask the [guest tools](guest-tools.md) with automation enabled,
or `--via power-button` to press the virtual power button once. The timeout covers
the request and the wait: 30 seconds by default, more than zero and at most 86400.

The command reports the request separately from the machine's state:

- `accepted` or `rejected`: the agent answered. An acknowledgment doesn't mean the machine stopped.
- `unknown`: the agent didn't answer, or you chose the power button, which has no acknowledgment.
- `unsupported`, `busy` or `already-stopped`: SwiftVM sent no request.

Exit status 0 means SwiftVM observed `stopped`, not that every resource has been released.
Status 124 means the wait timed out. If the daemon doesn't reply within another 250 ms,
the tool reports that delivery and state are unknown. Other failures exit with 1.

A timeout or disconnect ends the wait, not a shutdown already underway. SwiftVM keeps
existing errors. Check `swiftvm info web-server` before trying again: each invocation
can send another request.

## Connecting

| Command | What it does |
| --- | --- |
| `ssh <machine> [--vsock] [ssh arguments]` | Open a shell or run a command in the guest. See [SSH](ssh.md) |
| `ip <machine>` | Print the machine's IP address |
| `console <machine> [--wait <seconds>]` | Connect to a Linux guest's [serial console](linux-guests.md#serial-console). `Ctrl+]` leaves |
| `vsock <machine> <port>` | Connect input and output to a port in the guest over its socket device |
| `network-interfaces` | List Mac interfaces available for [bridged networking](networking.md#bridged-networking) |
| `network <machine> shared` | Use SwiftVM's shared NAT network. Shut down the machine first |
| `network <machine> bridged <interface>` | Connect a shut-down machine to your LAN through a listed interface |
| `network <machine> mac <address>` | Set a shut-down machine's [MAC address](networking.md#mac-addresses) |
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
| `install-tools <machine> [--disc] [--password <password>]` | Install or reinstall the [guest tools](guest-tools.md) in a running machine. Connected tools replace themselves. Otherwise use SSH (macOS needs a password) or insert the tools disc with `--disc` |

## Automation

See [Automation](automation.md#what-works-where) for guest requirements.

| Command | What it does |
| --- | --- |
| `wait <machine> [--timeout <seconds>]` | Wait for [setup](automation.md#getting-ready), including restarts and automatic login, and for the guest tools to answer. Reports setup failures. The default timeout is 300 seconds |
| `control <machine> <action> [arguments] [--then <action> [arguments]]... [--json]` | [See and work the guest's desktop](automation.md#the-desktop), even at a login screen. Join steps with `--then` to run them in one go. `swiftvm help control` lists all actions and options |
| `exec <machine> [options] [--] <command> [arguments]` | [Run a command](automation.md#commands) in the guest and return its exit status. Use `--root` or `--user <name>` to choose an account. Other options include `--cwd <folder>`, `--env <name>=<value>`, `--timeout <seconds>` and `--result-fd <descriptor>` |
| `cp [--root \| --user <name>] <from> <to>` | [Copy a file or a folder](automation.md#files) into the guest or out of it. The guest's side is `<machine>:<path>` |
| `control <machine> allow --password <password>` | Have a macOS guest [let the guest tools read its screen](automation.md#macos-guests), once. Quick Create does it by itself |
| `automation <machine> on\|off` | Enable or disable `exec`, `cp`, and `control`. See [Automation](automation.md#turning-it-off) |
| `lock <machine> on\|off` | Lock a macOS guest against your Mac, or unlock it with `--password <password>` or `--password-stdin`. See [Locking a machine](automation.md#locking-a-machine) |
| `runner add <owner/repo> --linux <template>` | Run a repository's [GitHub Actions jobs](github-runners.md) in copies of a template from now on, in the background |
| `runner remove <owner/repo>` | Stop that. A running job finishes first |
| `runner status` | Show those repositories, their jobs, and what is wrong |
| `runner image linux\|macos\|windows [--replace] [--xcode <Xcode.app>] [--build-tools]` | Build the [template](github-runners.md#images) `runner-<system>` for such jobs |
| `runner serve <owner/repo>... --linux <template>` | Run such jobs until Ctrl-C |
| `mcp` | Serve all of this to AI agents as a [Model Context Protocol server](automation.md#mcp) |
| `skill [install [--to <folder>]]` | Print [what an AI agent needs to know](automation.md#for-ai-agents), or install it as a skill |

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

When you [quit the app](virtual-machines.md#quitting), choose **Leave Running**
to keep your machines running in the daemon. You can still use `swiftvm`.
Reopen the app to see their windows.

`swiftvm quit` quits the connected apps and the daemon. It never asks anything, so it refuses while a
machine is running. While one is being created it refuses too, unless you add
`--cancel-creations`.

It also refuses while machine files are being moved, copied, resized, or
converted, or a dialog is open. Finish or cancel that work first.

Ctrl-C in the daemon's terminal or SIGTERM gives it up to 55 seconds to
suspend machines where possible and shut down the rest.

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
