# GitHub Runners

Run a repository's GitHub Actions jobs on your Mac. Each job gets a new copy
of a [template](templates.md), which is deleted afterwards.

```bash
swiftvm runner image linux
swiftvm runner add owner/repo
swiftvm runner status
```

The repository is now served [in the background](#in-the-background). The same
is in the app under **Settings → GitHub Runners**.

A workflow asks for a copy by its label:

```yaml
jobs:
  build:
    runs-on: swiftvm-linux
```

Read [Safety](#safety) before you serve a repository that others can push to
or open pull requests in.

## Getting ready

**A template.** SwiftVM [builds one](#images), or you make your own: create a
machine, install what your jobs need, shut it down and save it. For Linux with
Docker:

```bash
swiftvm create ubuntu-24.04 --name "CI Linux" --script docker
swiftvm wait "CI Linux"
swiftvm stop "CI Linux"
swiftvm save-template "CI Linux"
```

- It needs the [guest tools](guest-tools.md), with **Allow Automation** on.
- It has to be on the same APFS disk as the folder for new machines, so that a
  copy takes no time and no space.
- A copy has the template's processors, memory and disk size.
- Jobs run as the account in the machine's SSH settings. In Windows, that has
  to be the account that logs in by itself.

You don't install GitHub's runner. SwiftVM downloads the current one and
checks it against the checksum that GitHub lists.

**A sign-in.** SwiftVM uses `GH_TOKEN`, or else the account that the
[GitHub CLI](https://cli.github.com) is signed in with (`gh auth login`). The
token needs **Administration** (write) and **Actions** (read) on the
repository. For a classic token that is `repo`. It never enters a guest. In the
app you paste a token instead.

## Images

SwiftVM can build a template for each system, which jobs then use when you name
no other. The app has the same under **Settings → GitHub Runners**.

```bash
swiftvm runner image linux
swiftvm runner image macos --xcode /Applications/Xcode.app
swiftvm runner image windows --build-tools
```

| Template | What is in it | Size |
| --- | --- | --- |
| `runner-linux` | Ubuntu 24.04 with Docker, build-essential, Git, curl, jq, zip and Python 3 | 3 GB |
| `runner-macos` | The latest macOS with Homebrew and Apple's Command Line Tools. Needs macOS 27 on your Mac | 33 GB, or 36 GB with Xcode |
| `runner-windows` | Windows 11 with Git and its bash, and PowerShell 7 | 13 GB, or 20 GB with Build Tools |

| Option | Meaning |
| --- | --- |
| `--replace` | Build a new one although there is one, to bring it up to date. Jobs go on in the old one until the new one is saved. The old one then goes to the Trash, unless you delete machines permanently |
| `--xcode <Xcode.app>` | Copy this Xcode into `runner-macos`, in place of the Command Line Tools. Simulators don't come with it: a job gets them with `xcodebuild -downloadPlatform iOS` |
| `--build-tools` | Add Visual Studio Build Tools with C++ for ARM64 and x64 to `runner-windows`. By asking for them you accept [their licence](https://visualstudio.microsoft.com/license-terms/) |

- Each is made in a machine such as `runner-linux-image`, which is deleted
  afterwards. Ctrl-C leaves the build running. To call it off, stop and delete
  that machine.
- When a step fails, the machine stays for you to look into, and nothing is
  saved. Delete it before you build again. If only the deleting at the end
  fails, the message says that the template is ready.
- The systems in them don't update themselves.
- Jobs run as the account `runner`. In Linux and macOS it can use `sudo`, in
  Windows it has an administrator's rights. Nobody can sign in to a copy over
  the network.

`runner add` picks the templates there are at that time. Repeat it after you
have built one for another system. One that you build again is used as it is.

To add tools of your own, make a machine from the template, install them, and
save it under another name.

## In the background

| Command | What it does |
| --- | --- |
| `swiftvm runner add <owner/repo> [options]` | Serve the repository from now on, with [options](#options) of its own. Repeat it to replace the options and the token |
| `swiftvm runner remove <owner/repo>` | Stop serving it. A running job finishes first |
| `swiftvm runner status` | Show each repository, its jobs, the last job that was [held back](#jobs-that-are-held-back), and what is wrong |

While a repository is added, SwiftVM starts when you log in and comes back
after a crash. This takes effect the next time you log in. If you turned
SwiftVM off under **Login Items** in System Settings, it serves once you open
the app or run `swiftvm`.

The token is kept in your login keychain until you remove the repository. When
GitHub refuses it, SwiftVM takes no new jobs and asks again every five minutes.
After the third refusal in a row it stops asking, until you add the repository
again or give it a new token in the app.

A changed option also counts for a copy that is still waiting for its job. A
job that is running goes on.

A repository is served by its name. After you rename or transfer it on GitHub,
remove it here and add it again with the same options. `swiftvm runner remove`
forgets them, so note them first.

`swiftvm quit` and `swiftvm daemon stop` are refused while a job runs. Serving
goes on when SwiftVM starts again.

## In a terminal

`swiftvm runner serve` runs jobs for as long as the command does, and says what
happens. It keeps the token in memory only.

```bash
swiftvm runner serve owner/repo --linux "CI Linux"
```

```text
14:02:03  Serving owner/repo: swiftvm-linux. Press Ctrl-C to stop
14:02:11  build: starting swiftvm-linux-7f3a9c
14:02:49  build: running in swiftvm-linux-7f3a9c
14:06:20  build: finished. swiftvm-linux-7f3a9c is deleted
```

You can name several repositories, which all get the same options. One that is
served in the background can't be served here too.

The first Ctrl-C takes no new jobs and waits for the running ones. The second
ends them, and so does closing the terminal.

| Exit status | Meaning |
| --- | --- |
| 0 | Stopped with one Ctrl-C |
| 130 | Stopped with a second one |
| 1 | It couldn't start or go on. The last line says why |

## Options

| Option | Meaning |
| --- | --- |
| `--linux <template>`, `--macos <template>`, `--windows <template>` | The template for that system's jobs, by name or UUID. Without any, the templates called `runner-linux`, `runner-macos` and `runner-windows` are used |
| `--allow-forks` | Also run [jobs from outside](#whose-jobs-run) |
| `--workflow <file>` | Run only the jobs of this workflow file, such as `ci.yml`. Repeat it for more files |

### Labels

`runs-on` takes `swiftvm-linux`, `swiftvm-macos` or `swiftvm-windows` alone.
Copies have no other label, so that jobs which only ask for `self-hosted` don't
end up in them. A job that asks for more, such as
`[self-hosted, swiftvm-linux]`, isn't taken and stays queued.

## Limits

- Each system runs one job at a time. The others wait on GitHub, for up to
  24 hours.
- macOS runs at most two macOS guests at once, yours included. Each Windows
  guest needs a licence.
- A copy starts only when there is enough memory next to your running
  machines, and 30 GB free on the disk. Below 5 GB, running jobs are ended.
- Quitting the SwiftVM app with **Suspend** or **Shut Down** ends running jobs.
  GitHub notices about ten minutes later, and then shows such a job as failed.
- Your Mac doesn't go to sleep by itself while a job runs. A Mac that sleeps
  takes no jobs, and closing the lid during a job makes it fail.
- Only repositories on github.com can be served.

## Safety

A job runs whatever its workflow says. In its copy it can use `sudo`, and it
can reach the internet, your home network and your other guests. It gets
nothing else of your Mac: a copy has no shared folders, clipboard, microphone
or USB devices, whatever its template had.

A job can read everything in the template. So can anyone who can push to the
repository, by changing the workflow. Keep passwords, keys and signed-in
accounts out of it.

### Whose jobs run

Without `--allow-forks`, jobs from forks don't run. In public and internal
repositories, neither do jobs whose event people from outside can influence.
Those that run are `push`, `pull_request`, `workflow_dispatch`, `schedule`,
`release` and `repository_dispatch`.

With `--allow-forks`, **anyone who can open a pull request can run code in the
copy, which reaches your home network.** To decide run by run, have GitHub ask
for approval first: in the repository's **Settings → Actions → General**, under
**Approval for running fork pull request workflows from contributors**. That
doesn't hold back `pull_request_target` workflows, which run at once.

`--workflow` chooses among your own workflows. It doesn't protect you once
forks are allowed, because a fork can edit the workflow file.

A repository that becomes public while you serve it goes on under the same
options.

### Jobs that are held back

GitHub decides which job a runner gets, and only asks for its labels. SwiftVM
therefore holds each job before its first step until GitHub has confirmed
where it comes from. A job that may not run is stopped there, by cutting its
copy's power, and GitHub shows it as failed about ten minutes later. The output,
`swiftvm runner status` and the app name the setting that held it back.

To keep that from happening, don't give the label to jobs that you leave out:

- Give workflows that `--workflow` leaves out another label.
- Send jobs from forks to GitHub's own machines:

```yaml
runs-on: ${{ github.event.pull_request.head.repo.fork && 'ubuntu-24.04-arm' || 'swiftvm-linux' }}
```

## When a job doesn't run

| What you see | What to do |
| --- | --- |
| The job stays queued on GitHub, and nothing happens | Its `runs-on` has to be one of the [labels](#labels) alone |
| `waits, because …` | It starts by itself once there is room |
| `didn't work out` | Another copy is tried, up to three for a job. Make a machine from the template and see whether it starts |
| The runner ended without a job | Read what it printed, in `logs/runners` in the [data folder](../user-guide/settings.md#files). The last 20 logs are kept |
| GitHub no longer takes the sign-in | Running jobs finish. Sign in again, and repeat `runner add` or restart `runner serve` |

Machines named `swiftvm-linux-…`, `swiftvm-macos-…` or `swiftvm-windows-…` are
such copies. If SwiftVM is cut off, it deletes them the next time it starts. To
keep one, move or rename its file in Finder. A machine that you add from
elsewhere is never deleted, even if it was such a copy.
