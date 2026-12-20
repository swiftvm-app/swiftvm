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
So can [files and folders](#files). New machines share the clipboard from the
start, whether they are created in the app or with `swiftvm create`. Machines
created by an older version keep the setting they had: turn it on with
`swiftvm share-clipboard <machine> on` or **Share Clipboard** in the machine's
settings.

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

### Files

Files and folders you copy in the Finder can be pasted in the guest, and
files copied in the guest's file manager can be pasted in the Finder.

| Guest | Needs |
| --- | --- |
| macOS | Guest tools 1.10 or newer |
| Linux | Guest tools 1.11 or newer, and a desktop that shares text |
| Windows | Guest tools 1.12 or newer |

- The files are copied over as soon as you copy them, to every running guest
  that shares the clipboard. They can be pasted once they have all arrived:
  pasting sooner pastes what was copied before.
- A copy of more than 1 GB isn't copied over. Files copied on your Mac then
  come as the text the Finder copies with them, their names, and files copied
  in a guest as their paths.
- Copying files needs **Allow Automation**, as commands do. Without it, files
  come as text, as above.
- A Linux guest without graphics acceleration takes files from your Mac, but
  files copied there come to your Mac as their paths, as text: `spice-vdagent`
  shares the guest's text too, and its text would take their place.
- In the guest, the files wait in a folder of the guest user's own until the
  next files from your Mac arrive: `~/Library/Caches/SwiftVM/Clipboard` on
  macOS, `~/.cache/swiftvm/clipboard` on Linux and
  `%LOCALAPPDATA%\SwiftVM\Clipboard` on Windows. On your Mac, files from a
  guest wait in a temporary folder until the next ones come.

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
- To bring files out of a guest, [drag them out](#dragging-files-out) of its
  window, or [copy them](#files) in the guest and paste them on your Mac.

## Dragging files out

Drag files or folders in a guest, in its window or in a Seamless window, and
carry on out of the window onto your Mac: the Finder, the Desktop, or an app.
As the pointer leaves the guest, your Mac takes over the drag and shows the
files under the pointer, each with its name. The guest keeps its files: what
you drop on your Mac are copies.

| Guest | Needs |
| --- | --- |
| macOS | Guest tools 1.11 or newer, and someone logged in at the guest's screen |
| Linux | Guest tools 1.12 or newer in an X11 desktop, or 1.13 or newer in a Wayland desktop with XWayland, and Python 3.9 or newer |
| Windows | Guest tools 1.13 or newer, and someone logged in at the guest's screen |

- Each file is copied out of the guest as soon as the drag leaves its window,
  whatever its size, four at a time. A drag that ends with nothing dropped
  stops its copies and deletes them.
- A file or folder that is, or holds, a link to something outside what you
  dragged isn't copied: on your Mac, the link would lead to your Mac's own
  files.
- The Finder, the Desktop and web pages in Safari take a file however far its
  copy has got: it appears once it has all arrived. Other apps read the file
  where its copy arrives, so drop there once it has: until then its name under
  the pointer says "copying…", and such an app gets an empty file.
- While you drag in a guest, it watches the very edges of its screen. A drag
  of files that reaches an edge as the pointer leaves the window becomes your
  Mac's at once, and the drag in the guest ends as if you had let go over a
  place that takes nothing. Going back into the window before that keeps the
  drag in the guest.
- Letting go on the outermost pixel of a guest's screen drops nothing there,
  while the button is held for a drag.
- Linux guests catch the drag with X11's drag and drop, which GNOME passes
  their Wayland apps' drags on to.
- Dragging files out needs **Allow Automation**, as commands do. Without it,
  the drag stays in the guest.
