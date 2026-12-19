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

## Dropping files

Drag files or folders from the Finder onto a guest's window, and drop them
wherever you would in the guest: on its desktop, in a folder, or in an app.
As the files come onto the window, the guest takes over the drag. It shows
them under the pointer, and the place you let go of decides where they go,
as if the drag had begun in the guest.

| Guest | Needs |
| --- | --- |
| macOS | Guest tools 1.9 or newer, and someone logged in at the guest's screen |
| Linux | Guest tools 1.10 or newer, Python 3.9 or newer, and a desktop with X11 or XWayland |
| Windows | Guest tools 1.11 or newer, and someone logged in at the guest's screen |

- The files are copied in while you drag. Letting go of the mouse drops them
  once they have all arrived, so a large drop can take a moment to land.
- Dragging back out of the window, or pressing Escape on your Mac, calls the
  drag off. Nothing is dropped.
- The files are copied first into a folder of the guest user's own:
  `~/Library/Caches/SwiftVM/Drops` on macOS, `~/.cache/swiftvm/drops` on Linux
  and `%LOCALAPPDATA%\SwiftVM\Drops` on Windows. Dropped in a folder, they are
  moved from there on macOS and Windows, and copied on Linux. Dropped on an
  app, they are opened from there. What is left there is deleted by a later
  drop, once it is a day old.
- As with a drag made in the guest, a place that takes no files, such as a
  document's icon or GNOME's bare desktop, drops nothing.
- Linux guests drag with X11's drag and drop, which GNOME passes on to its
  Wayland apps too. Files let go of where no window takes drags at all land in
  the guest's Desktop folder.
- Dropping files needs **Allow Automation**, as commands do. Turn it off for a
  guest that shouldn't take files from your Mac.
- Only dragging from your Mac into a guest is supported, not out of it.
