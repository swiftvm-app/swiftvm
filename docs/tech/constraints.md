# Requirements and limitations

## Platforms

| Part | Requirement |
| --- | --- |
| SwiftVM and `swiftvm` | macOS 26 or newer on Apple silicon |
| USB devices and Secure Boot | macOS 27 or newer on the Mac |
| macOS guest setup and tools | macOS 27 or newer in the guest |
| Linux guests | ARM64; Quick Create offers Ubuntu 26.04, Ubuntu 24.04, Debian 13, Fedora 45, and Arch Linux ARM |
| Nested virtualization | An M3 or later, for Linux guests on Apple's virtualization (not with graphics acceleration) |
| Linux guest tools | systemd and Python 3; automation requires Python 3.9 or newer |
| Windows guests | Windows 11 for Arm |

Intel Macs and Intel/AMD guest operating systems are unsupported. Linux
[Rosetta](../features/linux-guests.md#rosetta) can run x86-64 applications
inside an ARM64 guest.

## Networking

SwiftVM provides one shared NAT network and one network card per machine.
Bridged, host-only, and isolated networks are unavailable.

Address reservations apply when the network starts, with up to 64 to spare for
machines that are added while others are running. Deleted machines free theirs.
A machine without one, such as one whose MAC address changed since, may use a
temporary address until all machines stop and the network is recreated. macOS
remembers every address it hands out. Once it has hardly any unused ones left, a
machine without a reservation starts while others run only if macOS has an
address on record for it that none of them has. Force-quitting the daemon with
machines running can leave the address range temporarily unavailable.

See [Networking](../features/networking.md) for addresses and port forwarding.

## Storage and saved state

- Disks can grow but cannot shrink. A macOS guest's startup volume cannot
  expand into the new space. See [Growing the disk](../features/disks.md#growing-the-disk).
- Disk compression is available for Linux and Windows. It saves space but
  slows writes; a host crash can lose recent writes. See
  [disk compression](../features/disks.md#keeping-the-disk-compressed).
- APFS copies share unchanged blocks. Copies across volumes or on other file
  systems need the space and time for a full copy.
- Saved memory belongs to the original machine. Duplicates and templates
  require a shut-down state.
- A suspended guest cannot resume while the Mac is locked.
- Live snapshots require attached physical USB devices and writable disk
  images to be removed first. See [Snapshots](../features/snapshots.md).

## Guest features

- Linux and Windows guests with graphics acceleration cannot suspend or take
  live snapshots. Windows acceleration is experimental and off by default
  for new guests; graphics load can cause rendering failures or Windows crashes.
  Windows has Direct3D 11 through DXMT. Direct3D 12, and OpenGL on top of it,
  require Apple's D3DMetal from the Game Porting Toolkit, which you install
  yourself, and Rosetta: D3DMetal is x86-64 code, which runs under Rosetta.
  OpenGL comes from Microsoft's compatibility pack, which needs the Microsoft
  Store, and is version 4.2 with D3DMetal from Game Porting Toolkit 4.0 beta 3;
  without Direct3D 12, apps get only Windows' OpenGL 1.1, in software. macOS
  27 warns that the part of SwiftVM that runs D3DMetal won't open in macOS 28.
  Shut accelerated guests down before taking a snapshot. You can leave them
  running when you quit the app.
  See [Linux graphics](../features/linux-guests.md#graphics-acceleration)
  and [Windows graphics](../features/windows-guests.md#graphics-acceleration).
- macOS needs the guest tools for unattended shutdown. Without them, confirm
  shutdown in the guest's window.
- Linux clipboard sharing needs guest tools 1.9 or newer, Python 3.9 or newer, and a
  desktop: `wl-clipboard` in a Wayland desktop whose compositor offers data-control,
  and X11 or XWayland otherwise. An X11 desktop on Apple's backend shares through
  `spice-vdagent` instead, which shares only text without formatting. Clipboard
  sharing supports text and files, not formatting or images.
- Copying files through the clipboard needs **Allow Automation** and guest tools
  1.10 on macOS, 1.11 on Linux and 1.12 on Windows. A copy of more than 1 GB goes
  as text. Files copied in a Linux guest without graphics acceleration reach the
  Mac as their paths in text: `spice-vdagent` shares the guest's text there as
  well, and would race them to the Mac's clipboard.
- Dropping files from the Mac needs **Allow Automation**, a logged-in desktop and
  guest tools 1.9 on macOS, 1.10 on Linux and 1.11 on Windows. Linux drags with
  X11's drag and drop, in X11 or XWayland: a Wayland app gets the drag only where
  the desktop passes it on, as GNOME does.
- Dragging files out of a guest needs **Allow Automation**, a logged-in desktop
  and guest tools 1.11 on macOS, 1.12 on Linux (1.13 in a Wayland desktop) and
  1.13 on Windows. Files are
  copied out as the drag leaves the guest. The Finder and Safari's web pages
  wait for a copy; other apps read it as soon as it is dropped, and get an
  empty file if it hasn't arrived. Linux catches the drag with X11's drag and
  drop, in X11 or XWayland, and asks the kernel whether the mouse button is still
  held: XWayland doesn't see a Wayland app's drag.
- The accessibility tree requires a logged-in desktop session. Linux needs
  `python3-gi` and `gir1.2-atspi-2.0`; macOS requires permission in the guest.
  Windows does not support this feature.
- Windows does not support microphone input or Secure Boot. Its TPM is swtpm,
  which runs next to QEMU, as the CRB device Windows on Arm drives
  (`Native/QEMU/qemu-tpm-crb.patch`). It has no endorsement key certificate, and
  BitLocker can't use it without Secure Boot.
- Physical USB devices reach guests on QEMU through its `usb-host` and libusb,
  patched to open only the device that was handed over
  (`Native/QEMU/qemu-usb-host-exact.patch`). Others get them from Apple's
  virtualization.
- On macOS 27, QEMU can't reset a device that was given to the app. The app does
  so once QEMU has let go of it, and the device comes back as a new one. A drive
  that was cut off while it was written to answers nothing until then.
  See [Windows limitations](../features/windows-guests.md#limitations).

See [Guest tools](../features/guest-tools.md) and
[Automation](../features/automation.md) for the features available in each guest.

## Building and signing

Local builds can run machines without an Apple Developer account. Physical
USB passthrough requires a provisioning profile with the **Claim USB
Accessory** capability; see [Building](building.md#usb-devices).

Build the app and command-line tool in separate build folders: `SwiftVM` and
`swiftvm` are the same filename on a case-insensitive file system. The build
scripts handle this automatically.
