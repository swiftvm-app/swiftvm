# Technical guide

How SwiftVM is organized, built, and released.

The menu bar app and the `swiftvm` command share a daemon that manages the
machine library and runs the guests. macOS and Linux guests run with Apple's
Virtualization framework; Windows guests, and Linux guests with graphics
acceleration, run with the bundled QEMU engine.

Each machine is a `.swiftvm` package containing its configuration, disks,
firmware, and snapshots. Guest tools connect to the daemon for power,
clock synchronization, and automation.

- [Architecture](architecture.md): components, storage, and communication.
- [Daemon protocol](protocol.md) covers the control socket, state stream, display, and saved files.
- [Requirements and limitations](constraints.md): supported systems and feature
  restrictions.
- [Building](building.md): build and run a development copy.
- [Releasing](releasing.md): release channels, signing, and updates.
