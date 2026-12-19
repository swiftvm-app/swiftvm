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
New machines share the clipboard from the start, whether they are created in the
app or with `swiftvm create`. Machines created by an older version keep the
setting they had: turn it on with `swiftvm share-clipboard <machine> on` or
**Share Clipboard** in the machine's settings.

| Guest | Needs |
| --- | --- |
| macOS | The [guest tools](guest-tools.md) |
| Linux | Guest tools 1.9 or newer and a desktop. Wayland desktops share through `wl-clipboard` where the compositor offers data-control, such as KDE Plasma and Omarchy, and through XWayland otherwise, as GNOME does. X11 desktops share through X11, or through `spice-vdagent` without graphics acceleration |
| Windows | The [guest tools](guest-tools.md) |

- The guest tools share text up to about 250 kB; formatting and images aren't shared.
- An X11 desktop without graphics acceleration shares through `spice-vdagent`,
  with or without the guest tools. It shares text that has no formatting.
- With the guest tools, the clipboard follows the account logged in at the guest's
  screen. Linux sharing pauses while the session is locked or inactive.
- Turn it off for a guest that shouldn't see what you copy: **Share
  Clipboard** in the machine's settings, or
  `swiftvm share-clipboard <machine> off`.
- With the guest tools, turning sharing back on sends the current text from your
  Mac. When a paused guest resumes, it gets the latest text you copied while it
  was paused.
- Shut down a Linux machine without graphics acceleration before changing
  **Share Clipboard**. With acceleration, and on macOS and Windows, it can be
  changed while the machine runs.
