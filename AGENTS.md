# SwiftVM

SwiftVM is a native macOS app for running virtual machines on Apple silicon, with a `swiftvm` command-line
tool and guest tools that run inside each guest.

Judge every change by what it costs to keep, not only by what it adds.

## This file

- Don't edit it as part of a task. Its rules hold however the code changes. If one seems wrong, say so
  instead of changing it.
- It names no files, symbols or numbers on purpose. The rules say what to protect; the code shows where and
  how.
- `docs/` can be out of date. The code is the truth. suggest doc fixes if you run into any of them.

## Scope

- Macs with Apple silicon. Guests: macOS, ARM64 Linux, and Windows for Arm. Intel Macs and x86 guest
  systems are out of scope.
- Guests run on Apple's Virtualization framework where it can run them, and on the bundled QEMU otherwise.

A request outside this scope, or one that adds a second way to do what the app already does, needs the
maintainer's agreement before any code is written.

## Where code goes

- Logic goes in the package that the app and the `swiftvm` tool share, where tests reach it without the
  app. It gets a `swiftvm` command when it can be driven from one.
- The app holds the interface and its wiring. The interface comes last.
- A new concern gets its own file. Don't grow the largest files with what can live elsewhere.

## Making a change

- Read the code path end to end, with its tests, before changing it.
- Reproduce a bug, then fix its cause, not its symptom.
- Make the smallest change that solves the problem, reusing the types and helpers that exist.
- Refactors, renames, reformatting and unrelated fixes go in a change of their own, after the maintainer
  agrees.

## Ask first

Get the maintainer's agreement before any of these. When contributing from a fork, ask in an issue before
writing the code.

- A new dependency, module, bundled binary, background process, or file format
- A new `swiftvm` command, flag or output format, or a new MCP tool. Once shipped, it stays
- A new setting. A default that works is better than an option
- A new default that changes how existing machines behave
- Removing or renaming something people or scripts see
- Signing, entitlements, bundle identifiers, app updates, versions, the release workflows, or this
  repository's GitHub releases
- A rewrite, or moving code between modules

## Compatibility

People update the app but keep their machines, guest tools and scripts. Everything made by an older version
keeps working.

| What | Rule |
| --- | --- |
| Saved files: machines, the library, settings, templates, snapshots, disks | A new field decodes with a default when it is missing. Never rename or remove a key, a value or a file name; a key that moves is still read from its old place. A file that fails to decode can lose a person's machines without an error |
| Saved state | A suspended machine, or a snapshot with memory, resumes only on the virtual hardware it was saved with. A change of devices applies only to a fresh start |
| First-boot setup | A machine's setup data is read at every start: changing its identity or account runs setup again. A copied machine runs first-boot setup again, so every step must be safe to run twice |
| Guest protocol | Guests keep the tools they were installed with. Add messages and fields; never change or remove them. Ask a guest agent for something new only when it says it offers it |
| Guest tools | Raise an agent's version whenever you change it. The docs name these versions as requirements |
| `swiftvm` commands, flags, output, exit codes, MCP tools, and names people type, such as distribution and setup script names | Scripts and AI agents depend on them. Add; never change. Update the tool's bundled skill and the docs in the same change. Agents read the help, the skill and the MCP descriptions whole: an addition takes a line, and a new action goes into an existing MCP tool before a new one |
| Downloads | Every download has a checksum the app verifies. Change one only after downloading and checking the new file |

## Performance

- The app's interface runs on the main actor. Work that grows with a disk, a download, a process or the
  network runs off it. Nothing waits on the main actor.
- Code that runs for every frame, input event, disk request or network packet does no logging, file access
  or waiting.
- Prefer an event to polling. Work that repeats does nothing when nothing needs it, and its comment says how
  often it runs and what it costs.
- Guest tools run in people's guests. They wait for events, and poll only where the guest's system has
  nothing to wait for, as slowly as works.
- Nothing is added to the app's start, or to opening the menu bar panel, that could run on first use
  instead.

## Code

- Match the surrounding code: names, structure, error handling, and comment style.
- Comments say why, in full sentences. No comments about the change or its history ("Added…", "Now…",
  "Previously…").
- No code for needs that don't exist yet: no protocol, generic or option without a second user (a test fake
  counts), no unused parameters, no dead or commented-out code.
- Delete what the change leaves unused.
- No compiler warnings. `@unchecked Sendable` and `nonisolated(unsafe)` need a comment saying why they are
  safe.
- A failure the person or the caller would act on is thrown or shown, not dropped with `try?`.

## Guest agents

- Some guest agents are compiled or run inside the guest, with what its system ships, and nothing on the
  Mac or in CI checks them. Keep to the language version and libraries the agent's own header states.
- Try every change to a guest agent in a guest.

## Security

- Everything from a guest is untrusted: messages, file names, window titles. A guest must not reach the Mac
  beyond what the person shared with it.
- A new way to act in a guest from the Mac checks that the machine allows automation, as the existing ones
  do.
- Sharing is never turned on for an existing machine without the person choosing it.
- What the app listens on is closed to other users and other computers by default.
- Values go to shell scripts as arguments, never into the script's text.
- Text from a person or a guest is escaped before it enters another syntax, such as YAML, XML, a command
  line or a terminal, with the helper the code already has for it.

## Testing

- Only test critical paths.
- Don't test obvious code, defaults, or UI details like pixels, layout, colors, and titles.
- Do not test the scripts.
- A fix for a bug in tested logic comes with a test that fails without the fix.
- Tests follow the existing ones and use fakes. They never need a virtual machine, the network, or a
  particular Mac.
- A test never opens the person's data: it gives the app a temporary data folder.
- A test never blocks a thread of the concurrency pool on a socket, pipe or semaphore, and never depends on
  how many threads are free. CI has few.
- A test waits for a condition, with a time limit, rather than sleeping for a fixed time. A short fixed wait
  is only for showing that nothing happens.
- For all the test VMs you make, set the username exactly `username` and the password exactly `password`.

## Trying it in a guest

- Use the development copy of the app, with test machines in a data folder of their own. Never use the
  person's SwiftVM, its machines, or a `swiftvm` tool that talks to it.
- Start the development copy so it doesn't hold the terminal until it quits.
- Leave out the bundled QEMU unless the change needs it: it takes long to build.
- Leave alone the settings the development copy shares with the person's SwiftVM, such as SSH and the
  command-line link.
- Try every kind of guest the change affects.
- Stop machines before quitting the app. Killing it while one runs blocks the network's address range for a
  long time.

## Done

- The build and the tests that CI runs on a pull request pass, without warnings.
- Pull request checks don't cover the bundled QEMU, the guest agents or the website. A change to one of
  them is built and tried by hand.
- A change to QEMU's sources or patches, even to a comment, rebuilds QEMU on `main`, which takes long. Make
  one only when the change needs it.
- The change works in a guest, or the pull request says which guests weren't tried.
- `docs/` describes the new behaviour as it is now. Work logs, test reports and history go in the pull
  request.
- `docs/` is the website, so the site builds after a change to it. Never rename or move a page: its path is
  its URL, and guests link to some.
- A change to the menu bar panel is made in the website's copy of it too.
- The diff holds only this change.

## Commits and pull requests

- The title says what changes for the person using SwiftVM, as a plain sentence:
  `Scroll Windows guests at the trackpad's speed`. No `feat:` prefixes.
- The body says why, and what now behaves differently, in short prose. It names the guests the change was
  tried on, and ends with `Fixes #64` when there is an issue.
- A pull request is based on `main` and holds only its own change. One that needs another unmerged one
  waits for it.
- Don't commit, push, comment, label, close or merge on GitHub unless asked.

## Reviewing pull requests

Check the diff against Scope, Ask first, Compatibility, Performance, Security and Testing, and that its
size is in proportion to the problem. A description's claims are not evidence: check them against the
diff. Say plainly what you did not check.

## Triaging issues

Look for duplicates first. Reproduce a bug before proposing a fix. For a feature request, say whether it
fits Scope, whether an existing feature already covers it, and the smallest change that would meet the
need.
