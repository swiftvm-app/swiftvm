# Getting Started

## Requirements

| | |
| --- | --- |
| Mac | Apple silicon |
| macOS | 27 or newer |
| Disk space | Room for installer downloads, guest disks, snapshots, and saved memory. Needs vary by guest and workload. |

## Install

You can [install `swiftvm` without the app](../features/command-line.md#install).
To install the app with [Homebrew](https://brew.sh), run

```bash
brew install --cask swiftvm-app/tap/swiftvm
```

Or download it yourself:

1. From the [latest release](https://github.com/swiftvm-app/swiftvm/releases/latest),
   download `SwiftVM-<version>.dmg`.
2. Drag **SwiftVM** to `/Applications` and open it.

The app updates itself, also when installed with Homebrew. See
[Updates](settings.md#updates).

To build it from source instead, see [Building](../tech/building.md).

## The menu bar

Click SwiftVM in the menu bar to see your machines, start or stop them, and
open settings. Each machine's display opens in its own window.

## Your first virtual machine

A Linux machine is the quickest start:

1. Choose **New Virtual Machine** in the panel, or press `Cmd+N`. Keep
   **Linux** in the **Type** dropdown, then **Quick Create** under **Setup**.
2. Pick a distribution. For a desktop, choose **Add…** next to **Setup
   Scripts**, click one, and set a password. Without a script you get a server.
3. Choose **Create**. SwiftVM downloads the image, sets up your account and SSH
   key, and starts the machine. A desktop installs itself in about ten minutes
   and the machine restarts into it.

For another system, see [macOS guests](../features/macos-guests.md) or
[Windows guests](../features/windows-guests.md).

## Connect

- **Use the display.** Choose **Open Window** on the machine in the panel.
- **Use SSH.** Choose **Open in Terminal**, or run `swiftvm ssh <machine>`.
  To use plain `ssh <machine>`, turn on **Add machines to ~/.ssh/config** in
  Settings. See [SSH](../features/ssh.md).

## The `swiftvm` command

Homebrew puts `swiftvm` on your `PATH`. If you installed from the DMG, choose
**Settings… → Command Line → Install Command Line Tool…**, which links
`/usr/local/bin/swiftvm`.

```bash
swiftvm create ubuntu-26.04 --name "Web Server"
swiftvm wait web-server
swiftvm ssh web-server
```

The command starts the daemon as needed. When you quit the app, choose
**Leave Running** to keep using your machines from the [command line](../features/command-line.md).

## Beta

Beta builds get new features first. Download one from the newest
`v<version>-beta.<N>` pre-release on the
[releases page](https://github.com/swiftvm-app/swiftvm/releases). A beta build
updates to each new beta.

## Next

- [Virtual machines](../features/virtual-machines.md): the panel, power, and
  hardware.
- [Linux guests](../features/linux-guests.md),
  [macOS guests](../features/macos-guests.md), and
  [Windows guests](../features/windows-guests.md).
- [Networking](../features/networking.md), [SSH](../features/ssh.md), and
  [Shared folders and clipboard](../features/sharing.md).
- [Snapshots](../features/snapshots.md) and
  [Templates](../features/templates.md).
- [Settings](settings.md) and [Troubleshooting](troubleshooting.md).
