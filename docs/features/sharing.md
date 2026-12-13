# Shared Folders and Clipboard

## Shared folders

A shared folder is a folder of your Mac that the guest can open.

Open **Shared Folders** in the machine's toolbar or settings. Click **Add Folder…**
and choose one or more folders. By default, the guest can change their contents.

To prevent writes from the start, select **Read Only** before clicking **Share**.
This applies to every new folder you selected. To change an existing share,
use **Read Only** next to that folder in the list.

On an external drive, share the folders you need separately. If you also share
an enclosing folder or the whole drive with write access, the guest can still
change the files through that share.

From the command line:

```bash
swiftvm share web-server ~/Projects
swiftvm share web-server ~/Reference --read-only
swiftvm unshare web-server ~/Projects
```

You can change shared folders while the machine runs. On Linux with
[graphics acceleration](linux-guests.md#graphics-acceleration), restart the
machine for changes to take effect.

| Guest | Where folders appear |
| --- | --- |
| macOS | **My Shared Files** in the Finder sidebar, at `/Volumes/My Shared Files` |
| Linux | `/mnt/shared`, one folder each |
| Windows | Drive **Z:**, one folder each, with the [guest tools](guest-tools.md) |

Windows shared folders require a connection to SwiftVM's virtual network.
See [Windows guests](windows-guests.md#shared-folders).

### Linux guests you installed yourself

Guests that SwiftVM didn't set up don't mount shared folders by themselves.
Install the [guest tools](guest-tools.md) and they are mounted whenever the
machine runs.

Without the guest tools, mount them in the guest:

```bash
sudo mkdir -p /mnt/shared && sudo mount -t virtiofs swiftvm /mnt/shared
```

To mount them at every start, also run this once:

```bash
echo 'swiftvm /mnt/shared virtiofs rw,nofail 0 0' | sudo tee -a /etc/fstab
```

## Clipboard

Text you copy on your Mac can be pasted in the guest, and the other way round.
Machines created in the app share the clipboard from the start. Machines created
with `swiftvm create`, often worked by scripts and AI agents, don't: turn it on with
`swiftvm share-clipboard <machine> on` or **Share Clipboard** in the machine's settings.

| Guest | Needs |
| --- | --- |
| macOS | The [guest tools](guest-tools.md) |
| Linux, without graphics acceleration | A desktop that runs `spice-vdagent` |
| Linux, with graphics acceleration | Guest tools 1.4 or newer, `wl-clipboard`, and a Wayland desktop with data-control support, such as Omarchy |
| Windows | The [guest tools](guest-tools.md) |

- The guest tools share text up to about 250 kB; formatting and images aren't shared.
  Linux without graphics acceleration uses `spice-vdagent` instead.
- With the guest tools, the clipboard follows the account logged in at the guest's
  screen. Linux sharing pauses while the session is locked or inactive.
- Accelerated Linux machines start with sharing off, including machines created
  before this support was added. Enable **Share Clipboard** in settings or run
  `swiftvm share-clipboard <machine> on` to opt in.
- Turn it off for a guest that shouldn't see what you copy: **Share
  Clipboard** in the machine's settings, or
  `swiftvm share-clipboard <machine> off`.
- With the guest tools, turning sharing back on sends the current text from your
  Mac. When a paused guest resumes, it gets the latest text you copied while it
  was paused.
- Shut down a Linux machine without graphics acceleration before changing
  **Share Clipboard**. With acceleration, and on macOS and Windows, it can be
  changed while the machine runs.
