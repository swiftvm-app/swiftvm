# SSH

Every machine gets an SSH name made from its name: `Web Server` becomes
`web-server`. Use it to connect from your Mac without looking up addresses.

The SSH name stays when you rename the machine. To change it, set **Name** in the
**SSH** pane of the machine's settings. A Linux guest keeps the
host name it was created with.

## Connecting

```bash
swiftvm ssh web-server            # a shell in the guest
swiftvm ssh web-server uname -a   # or one command
```

From the app, choose **Open in Terminal** or **Copy SSH Command** in the
machine's menu.

### Plain `ssh`

Turn on **Settings → Network → Add machines to ~/.ssh/config** to connect with
just `ssh web-server`. It also makes `scp`, `rsync`, and editors that work over
SSH find your machines.

SwiftVM adds one `Include` line to your SSH configuration and changes nothing
else in the file. The machines themselves are listed in a file SwiftVM keeps
up to date.

## Keys

- SwiftVM uses the key you already have (`id_ed25519`, `id_ecdsa`, or
  `id_rsa` in `~/.ssh`). If you have none, it makes `~/.ssh/swiftvm_ed25519`.
- With **Sign in over SSH with my key** on, the key is installed in guests that
  SwiftVM sets up: [Quick Create](linux-guests.md#quick-create) Linux machines,
  [macOS](macos-guests.md) 27 or newer, and [Windows](windows-guests.md) when
  SSH installation succeeds.
- The guests' host keys are kept apart from your own `known_hosts`. A guest's
  key is accepted the first time you connect and checked from then on.
- A [locked](automation.md#locking-a-machine) macOS guest asks for the
  account's password, with your key too.

### Choose a key for a new machine

To use an existing key pair for the new account, give the private key's path:

```bash
swiftvm create debian-13 --ssh-identity "$HOME/.ssh/project_ed25519"
```

To keep personal keys out of setup, let SwiftVM create a key pair without a
passphrase in `SSH Identity` in its data folder. It reuses that pair for every
machine you create with this option:

```bash
swiftvm create debian-13 --managed-ssh-key
```

Only the public key goes into the guest. The private key stays on your Mac.
SwiftVM uses it for setup and lists it in the SSH configuration with
`IdentitiesOnly yes`. If the pair is missing, incomplete, unsafe or mismatched,
SwiftVM stops instead of switching keys or replacing files.

- Choose one option. Neither works with `--no-ssh-key` or a template, which
  keeps its own account. A macOS image must support account setup with
  Remote Login, as macOS 27 does.
- `--ssh-identity` takes an unencrypted private key with a matching `.pub` file
  beside it. SwiftVM rejects encrypted keys without prompting, even if an SSH
  agent has them loaded. Relative paths start in your current directory.
- You must own both files and their folder. Neither file may have other links.
  The files and folder must not be symbolic links. Other users must not have
  access to the private key or write access to the public key or folder.
- Paths can contain spaces. Avoid control characters, quotes, backslashes,
  `#`, `$` and `%`: SwiftVM rejects them because SSH can interpret them.

Without either option, SwiftVM chooses a key as above. An older app rejects
both options rather than choosing a different key.

## Guests you installed yourself

A guest installed from a disc may have no SSH server. Install one in the
guest, add your public key to the account, and set **User** in the
**SSH** pane of the machine's settings. If the server listens on
another port than 22, set **Port** there too.

## Without a network

`--vsock` connects through the machine's own socket device, not its network.
It still works when the guest's network is down or its cable is pulled.

```bash
swiftvm ssh web-server --vsock
```

- It is for Linux guests. Ubuntu 26.04, Debian 13, Fedora 45, and Arch Linux ARM support it as they come;
  older systems such as Ubuntu 24.04 need the [guest tools](guest-tools.md).
- To use it from your own SSH configuration, for `scp`, `rsync`, or an editor:

```
Host web-server-vsock
    User user
    IdentityFile ~/.ssh/swiftvm_ed25519
    ProxyCommand swiftvm vsock web-server 22
```

Replace `user` and the key path with the guest's account and your SSH key.
`swiftvm ssh --vsock` uses the machine's configured account and key for you.
