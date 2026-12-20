#!/usr/bin/python3
"""The SwiftVM guest agent for Linux.

Talks to the SwiftVM app on the Mac over the virtual machine's socket device (virtio-vsock), which
needs no network. A machine that has none, on QEMU, has a serial line for the agent instead, which
carries the same connections in frames (SerialLine below). It tells the app which system this is, which addresses it holds and how the setup
script it was created with is doing, and on the app's request sets the clock, mounts the folders
shared with the machine, or shuts the system down.

The agent listens; the app connects. Each side sends one JSON object per line and ignores what it
doesn't know, so that an agent and an app of different ages get along. The protocol is described
in Sources/GuestChannel of the SwiftVM sources.

On a second port it takes jobs, each on a connection of its own, for whoever drives this machine
from the Mac's command line: run a command, or say what is on the screen as a tree of its parts. The
screen itself, the mouse and the keyboard are the machine's, and the Mac has those without asking here.

Runs as root, from swiftvm-agent.service, and needs nothing but Python 3's standard library. Only
the tree of what is on the screen takes more: the system's own accessibility, where a desktop
brings it.
"""

import fcntl
import glob
import json
import os
import pwd
import re
import select
import selectors
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

AGENT_VERSION = "1.13"
PROTOCOL_VERSION = 1
# Below 1024, where only root may listen: the app has to know who answers.
PORT = 717
# Where jobs are taken, each on a connection of its own.
JOB_PORT = 718
# What this agent does beyond what every agent does, as it tells the app.
FEATURES = ["exec", "input", "accessibility", "display-size"]
MAX_LINE = 256 * 1024
MAX_INTERFACES = 64
# The mouse's left, right and middle buttons, and the A key, as the kernel numbers them.
POINTER_BUTTONS = (0x110, 0x111, 0x112)
KEY_A = 30
# Asks an input device which of its keys and buttons are held: 96 bytes hold them all.
EVIOCGKEY = (2 << 30) | (96 << 16) | (ord("E") << 8) | 0x18
# A clock that is this close to the Mac's is left to the system's time service.
CLOCK_TOLERANCE_NS = 20 * 1000 * 1000
# An app that doesn't take a message in this time has stopped listening.
SEND_TIMEOUT = 5.0
# The kernel says when addresses change. This is how long things get to settle before a look,
# and how often to look anyway.
SETTLE_TIME = 0.3
POLL_INTERVAL = 30.0
POLL_INTERVAL_WITHOUT_NOTICE = 5.0
# Where the app may have the shared folders mounted.
MOUNT_ROOTS = ("/mnt/", "/media/")
# The serial line of a machine on QEMU, which has no socket device. Its name is the app's.
SERIAL_LINE = "/dev/virtio-ports/org.swiftvm.agent"
# The SPICE agent's port. On Apple's backend it is there when the Mac shares the clipboard through it,
# which spice-vdagent does in X11 desktops, and through XWayland in Wayland ones. It shares text only.
SPICE_PORT = "/dev/virtio-ports/com.redhat.spice.0"
# The SSH server, which the app reaches without a network: over the socket device by itself, over
# the serial line through the agent.
SSH_PORT = 22
# How the kernel calls a virtio socket device, in /sys/bus/virtio/devices/*/device.
VIRTIO_SOCKET_DEVICE = "0x0013"
# Where the setup script that SwiftVM put into a new machine leaves word of how it is doing: its
# state and name in "status", one "key=value" to a line, and the step it is at in "step".
SETUP_DIRECTORY = "/var/lib/swiftvm/setup"
SETUP_STATES = ("pending", "running", "finished", "failed")
# A script that is at work is looked at this often, one that has come to its end this often, and
# a system that has no script this often.
SETUP_POLL_INTERVAL = 1.0
SETUP_POLL_INTERVAL_AT_REST = 15.0
SETUP_POLL_INTERVAL_WITHOUT_ONE = 60.0
# The longest a script's name or step is passed on at.
MAX_SETUP_TEXT = 120
# A job's first line has to arrive in this time.
JOB_REQUEST_TIMEOUT = 10.0
# What a job carries after its first two lines: frames of one byte for the kind, four for the
# length, and that many bytes.
FRAME_INPUT, FRAME_OUTPUT, FRAME_ERROR, FRAME_END = 0, 1, 2, 3
MAX_FRAME = 64 * 1024
MAX_ACCEPTED_FRAME = 1024 * 1024
# How long a command that was called off gets to end by itself before it is ended.
KILL_GRACE = 3.0
# How long the app gets to hang up once a job has ended, before the agent does.
HANG_UP_TIMEOUT = 5.0
# How long an output pipe may stay idle once the command has ended. Something it left running
# in the background can hold the pipe open for good; time spent sending to the app doesn't count.
OUTPUT_GRACE = 2.0
# Where a command looks for programs when the system doesn't say.
DEFAULT_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# What a session's programs find its screen by, taken over for commands that run as its user.
SESSION_VARIABLES = (
    "DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "XDG_CURRENT_DESKTOP", "XDG_SESSION_TYPE",
    "XDG_SESSION_DESKTOP", "DESKTOP_SESSION",
)
# How long the desktop may take to say what is on the screen.
ACCESSIBILITY_TIMEOUT = 15
# How long the helper that asks the desktop stays around with nothing to do.
ACCESSIBILITY_IDLE_TIME = 300.0
# The tree of what is on the screen is cut off after this many parts, this far down unless the
# app asks otherwise, and no part's text is passed on at more than this.
MAX_TREE_NODES = 3000
MAX_TREE_CHILDREN = 500
DEFAULT_TREE_DEPTH = 40
MAX_TREE_TEXT = 200

# Where files dragged in from the Mac wait to be dropped, in the home folder of whoever is logged in at
# the screen: a folder per drop, named after it. The app unpacks the files there.
DROP_FOLDER = ".cache/swiftvm/drops"
# What a drop is named: letters, digits and dashes, as in a UUID.
DROP_NAME = re.compile(r"[A-Za-z0-9-]{1,64}\Z")
# Folders of drops that were dropped are left for whatever copies the files out of them, which can
# take a while. They are deleted when they are this old, as the next drop begins.
DROP_KEPT_FOR = 24 * 60 * 60
# Where files copied on the Mac wait to be pasted, in the same home folder: a folder per copy, named as a
# drop's is. The app unpacks the files there before it says they were copied.
CLIPBOARD_FOLDER = ".cache/swiftvm/clipboard"

RTMGRP_LINK = 0x1
RTMGRP_IPV4_IFADDR = 0x10
RTMGRP_IPV6_IFADDR = 0x100


def log(message):
    print(message, flush=True)


class AgentError(Exception):
    """A request can't be carried out. Its text goes back to the app."""


def run(command, timeout=15):
    """Runs a command to its end. Fails with what it printed if it exits with an error."""
    try:
        result = subprocess.run(
            command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout
        )
    except subprocess.TimeoutExpired:
        raise AgentError("%s didn't finish in %d seconds." % (command[0], timeout))
    except OSError as error:
        raise AgentError("%s couldn't be run: %s" % (command[0], error.strerror or error))
    if result.returncode != 0:
        output = result.stdout.decode("utf-8", "replace").strip()
        raise AgentError(output or "%s failed with status %d." % (command[0], result.returncode))


def shown(text):
    """One short line of what a script says of itself, fit to be passed on and shown."""
    return "".join(character for character in text if character.isprintable()).strip()[:MAX_SETUP_TEXT]


def read_os_release():
    """The system's description of itself, as a dictionary."""
    for path in ("/etc/os-release", "/usr/lib/os-release"):
        try:
            with open(path, encoding="utf-8", errors="replace") as file:
                lines = file.read().splitlines()
        except OSError:
            continue
        values = {}
        for line in lines:
            key, separator, value = line.partition("=")
            if not separator or key.startswith("#"):
                continue
            try:
                words = shlex.split(value)
            except ValueError:
                continue
            values[key.strip()] = words[0] if words else ""
        return values
    return {}


def read_environment_files():
    """What the system gives everyone who logs in: where programs are, and which language."""
    values = {}
    for path in ("/etc/environment", "/etc/default/locale"):
        try:
            with open(path, encoding="utf-8", errors="replace") as file:
                lines = file.read(64 * 1024).splitlines()
        except OSError:
            continue
        for line in lines:
            key, separator, value = line.strip().partition("=")
            key = key.replace("export ", "", 1).strip()
            if not separator or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", key):
                continue
            try:
                words = shlex.split(value)
            except ValueError:
                continue
            values[key] = words[0] if words else ""
    return values


class System:
    accessibility_lock = threading.Lock()
    accessibility_helper = None
    accessibility_key = None

    """What the agent knows about the system it runs in, and what it does to it."""

    setup_directory = SETUP_DIRECTORY

    def describe(self):
        release = read_os_release()
        uname = os.uname()
        name = release.get("NAME") or uname.sysname
        return {
            "id": release.get("ID", ""),
            "name": name,
            "version": release.get("VERSION_ID", ""),
            "prettyName": release.get("PRETTY_NAME") or name,
            "kernel": uname.release,
            "architecture": uname.machine,
        }

    def host_name(self):
        return socket.gethostname()

    def interfaces(self):
        """The network cards that hold an address, with their addresses."""
        try:
            output = subprocess.run(
                ["ip", "-json", "address", "show"],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5, check=True,
            ).stdout
            links = json.loads(output.decode("utf-8", "replace"))
        except (OSError, subprocess.SubprocessError, ValueError):
            return []
        interfaces = []
        for link in links if isinstance(links, list) else []:
            if not isinstance(link, dict) or link.get("link_type") != "ether" or not link.get("address"):
                continue
            # Addresses that only work on the link itself are of no use to the Mac.
            addresses = [
                entry["local"] for entry in link.get("addr_info", [])
                if isinstance(entry, dict) and entry.get("scope") == "global" and isinstance(entry.get("local"), str)
            ]
            if addresses:
                interfaces.append({"name": str(link.get("ifname", "")), "mac": link["address"], "addresses": addresses})
        return interfaces[:MAX_INTERFACES]

    def setup_status(self):
        """How this system's setup script is doing, or None for a system that has none."""
        values = {}
        try:
            with open(os.path.join(self.setup_directory, "status"), encoding="utf-8", errors="replace") as file:
                for line in file.read(4096).splitlines():
                    key, separator, value = line.partition("=")
                    if separator:
                        values[key] = value
        except OSError:
            return None
        if values.get("state") not in SETUP_STATES:
            return None
        status = {"state": values["state"]}
        name = shown(values.get("name", ""))
        if name:
            status["name"] = name
        try:
            with open(os.path.join(self.setup_directory, "step"), encoding="utf-8", errors="replace") as file:
                step = shown(file.readline(4096))
        except OSError:
            step = ""
        if step:
            status["step"] = step
        return status

    def set_clock(self, nanoseconds):
        difference = nanoseconds - time.time_ns()
        if abs(difference) <= CLOCK_TOLERANCE_NS:
            return
        time.clock_settime_ns(time.CLOCK_REALTIME, nanoseconds)
        log("The clock was %.3f s %s and has been set." % (abs(difference) / 1e9, "behind" if difference > 0 else "ahead"))

    def mount_shared_folders(self, tag, mount_point):
        if self.is_mounted(tag):
            return
        os.makedirs(mount_point, exist_ok=True)
        run(["mount", "-t", "virtiofs", "--", tag, mount_point])
        log("Mounted the shared folders at %s." % mount_point)

    def mount_folder_devices(self, folders, mount_point):
        """Mounts the folders that QEMU shares one device each, under their names at `mount_point`.
        The devices are those the machine started with: a folder shared since then has none yet."""
        present = folder_device_tags()
        for folder in folders:
            tag = folder["tag"]
            if tag not in present or self.is_mounted(tag, "9p"):
                continue
            place = os.path.join(mount_point, folder["name"])
            os.makedirs(place, exist_ok=True)
            options = "trans=virtio,version=9p2000.L,msize=524288,access=any"
            if folder["readOnly"]:
                options += ",ro"
            run(["mount", "-t", "9p", "-o", options, "--", tag, place])
            log("Mounted the shared folder %s at %s." % (tag, place))

    def is_mounted(self, tag, kind="virtiofs"):
        """Whether the shared folders are mounted, wherever. Mounting them twice only gets in the way."""
        try:
            with open("/proc/self/mounts", encoding="utf-8", errors="replace") as file:
                for line in file:
                    fields = line.split()
                    if len(fields) >= 3 and fields[0] == tag and fields[2] == kind:
                        return True
        except OSError:
            pass
        return False

    def shut_down(self):
        for command in (["systemctl", "poweroff", "--no-block"], ["shutdown", "-h", "now"], ["poweroff"]):
            try:
                run(command, timeout=10)
            except AgentError:
                continue
            log("Shutting down at the app's request.")
            return
        raise AgentError("This system has no command to shut down with.")

    # Accounts and sessions

    def account(self, name):
        """The account a command is to run as: the one named, or whoever is logged in at the screen."""
        if name is None:
            user = self.session_user()
            if user is None:
                raise AgentError("Nobody is logged in at this system's screen. Name the account to run the command as.")
            try:
                return pwd.getpwuid(user)
            except KeyError:
                raise AgentError("The user at this system's screen has no account.")
        if not isinstance(name, str) or not name:
            raise AgentError("That isn't the name of an account.")
        try:
            return pwd.getpwnam(name)
        except KeyError:
            raise AgentError("This system has no account named “%s”." % name[:64])

    def identity(self, account):
        """What makes a new process run as `account` rather than as root."""
        if account.pw_uid == 0:
            return {}
        groups = os.getgrouplist(account.pw_name, account.pw_gid)
        return {"user": account.pw_uid, "group": account.pw_gid, "extra_groups": groups}

    def session_user(self, active_only=False):
        """The user whose desktop is on the screen, by number, or None when nobody is logged in there."""
        try:
            listing = subprocess.run(
                ["loginctl", "list-sessions", "--no-legend"],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5, check=True,
            ).stdout.decode("utf-8", "replace")
        except (OSError, subprocess.SubprocessError):
            return None
        waiting = None
        for line in listing.splitlines():
            fields = line.split()
            if not fields:
                continue
            session = self.session_properties(fields[0])
            # The login screen has a session too, of a class of its own, and so has everyone who
            # came in over the network.
            if session.get("Class") != "user" or session.get("Type") not in ("wayland", "x11", "mir"):
                continue
            if session.get("Remote") == "yes" or not session.get("User", "").isdigit():
                continue
            if active_only and session.get("LockedHint") == "yes":
                continue
            if session.get("State") == "active":
                return int(session["User"])
            # Someone who switched to another user and left their desktop open.
            if not active_only:
                waiting = int(session["User"]) if waiting is None else waiting
        return waiting

    def session_properties(self, session):
        try:
            output = subprocess.run(
                ["loginctl", "show-session", session, "-p", "User", "-p", "Type", "-p", "Class", "-p", "State", "-p", "Remote", "-p", "LockedHint"],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5, check=True,
            ).stdout.decode("utf-8", "replace")
        except (OSError, subprocess.SubprocessError):
            return {}
        return dict(line.split("=", 1) for line in output.splitlines() if "=" in line)

    def environment(self, account):
        """What a command that runs as `account` finds in its environment: what a login would give
        it, and where its user's desktop is, if that user has one."""
        environment = {"PATH": DEFAULT_PATH, "LANG": "C.UTF-8"}
        environment.update(read_environment_files())
        environment.update({
            "HOME": account.pw_dir, "USER": account.pw_name, "LOGNAME": account.pw_name,
            "SHELL": account.pw_shell or "/bin/sh",
        })
        environment.update(self.session_environment(account))
        return environment

    def session_environment(self, account):
        runtime = "/run/user/%d" % account.pw_uid
        if not os.path.isdir(runtime):
            return {}
        environment = {"XDG_RUNTIME_DIR": runtime}
        if os.path.exists(os.path.join(runtime, "bus")):
            environment["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=%s/bus" % runtime
        # The user's own service manager knows where the desktop is, once one has started.
        try:
            output = subprocess.run(
                ["systemctl", "--user", "show-environment"],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5,
                env=dict(environment, PATH=DEFAULT_PATH), **self.identity(account),
            ).stdout.decode("utf-8", "replace")
        except (OSError, subprocess.SubprocessError):
            return environment
        for line in output.splitlines():
            key, separator, value = line.partition("=")
            # A value with anything unusual in it comes quoted for a shell, and none of these do.
            if separator and key in SESSION_VARIABLES and value and not value.startswith(("$", "'", '"')):
                environment[key] = value
        return environment

    # The size the app last asked for, and the Hyprland that was given it. A Hyprland that starts
    # afterwards, at a login for one, would otherwise keep the size the display had at its start.
    display_request = None
    fitted_hyprland = None
    fitting = threading.Lock()
    watching_hyprland = False

    def fit_display(self, width, height, scale):
        """Gives the desktop the size of the window it is shown in on the Mac, in pixels and at its
        scale. Most desktops take a new size from the display itself. Hyprland keeps the sizes it
        was given when it started, and is told: as the user whose desktop it is, and again whenever
        a new one starts."""
        with self.fitting:
            self.display_request = (width, height, scale)
            self.fitted_hyprland = None
            if not self.watching_hyprland:
                self.watching_hyprland = True
                threading.Thread(target=self.watch_hyprland, daemon=True).start()
        self.fit_hyprland()

    def watch_hyprland(self):
        while True:
            time.sleep(3)
            self.fit_hyprland()

    def fit_hyprland(self):
        """Gives the newest Hyprland of the user at the screen the size last asked for, unless it has it."""
        with self.fitting:
            if self.display_request is None:
                return
            user = self.session_user()
            if user is None:
                return
            sockets = glob.glob("/run/user/%d/hypr/*/.socket.sock" % user)
            if not sockets:
                return
            # The newest, should an older session have left its folder behind.
            signature = os.path.basename(os.path.dirname(max(sockets, key=os.path.getmtime)))
            if signature == self.fitted_hyprland:
                return
            account = pwd.getpwuid(user)
            environment = dict(self.environment(account), HYPRLAND_INSTANCE_SIGNATURE=signature)
            width, height, scale = self.display_request
            mode = "%dx%d@60" % (width, height)
            scale = ("%.2f" % scale).rstrip("0").rstrip(".")
            # Its configuration in Lua, from 0.56 on, and before that in its own language.
            for command in (
                ["hyprctl", "eval", 'hl.monitor({ output = "", mode = "%s", position = "auto", scale = %s })' % (mode, scale)],
                ["hyprctl", "keyword", "monitor", ",%s,auto,%s" % (mode, scale)],
            ):
                try:
                    answer = subprocess.run(
                        command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                        timeout=5, env=environment, **self.identity(account),
                    ).stdout.decode("utf-8", "replace").strip()
                except (OSError, subprocess.SubprocessError):
                    return
                if answer in ("", "ok"):
                    self.fitted_hyprland = signature
                    return

    def keys(self, request):
        """Types text that the machine's keyboard has no keys for: into what has the keyboard, by way of
        the desktop's accessibility."""
        self.accessibility(request)
        return b""

    def accessibility(self, request):
        """Has the desktop of whoever is logged in at the screen say what is on it, or do something
        to one part of it. Returns what there is to say about that, in JSON.

        The desktop only talks to its own user, so the asking is done by this same program, run as
        that user. It stays, with what it takes to read a desktop already loaded, which is most of the
        time this takes: see accessibility_server.
        """
        user = self.session_user()
        if user is None:
            raise AgentError("Nobody is logged in at this system's screen, so there is nothing on it to read.")
        try:
            account = pwd.getpwuid(user)
        except KeyError:
            raise AgentError("The user at this system's screen has no account.")
        environment = self.environment(account)
        # Whoever asks gives up after a while, and what happens after that would be for nobody.
        if not self.accessibility_lock.acquire(timeout=ACCESSIBILITY_TIMEOUT):
            raise AgentError("The desktop didn't say what is on the screen in %d seconds." % ACCESSIBILITY_TIMEOUT)
        try:
            # The session may be another one by now, with another bus to ask.
            key = (user, environment.get("DBUS_SESSION_BUS_ADDRESS"), environment.get("DISPLAY"), environment.get("WAYLAND_DISPLAY"))
            for attempt in (1, 2):
                helper = self.accessibility_helper
                if helper is not None and (self.accessibility_key != key or helper.poll() is not None):
                    self.stop_accessibility_helper()
                    helper = None
                if helper is None:
                    try:
                        # Its job comes on its input: among its arguments, the text for a text field would
                        # be there for every user of this system to read.
                        helper = subprocess.Popen(
                            [sys.executable, "-I", os.path.abspath(__file__), "--accessibility-server"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, cwd="/", env=environment,
                            start_new_session=True, **self.identity(account),
                        )
                    except OSError as error:
                        raise AgentError("The desktop couldn't be asked: %s" % (error.strerror or error))
                    self.accessibility_helper, self.accessibility_key = helper, key
                try:
                    helper.stdin.write(json.dumps(request, ensure_ascii=False).encode("utf-8") + b"\n")
                    helper.stdin.flush()
                    ready, _, _ = select.select([helper.stdout], [], [], ACCESSIBILITY_TIMEOUT)
                    if not ready:
                        self.stop_accessibility_helper()
                        raise AgentError("The desktop didn't say what is on the screen in %d seconds." % ACCESSIBILITY_TIMEOUT)
                    answer = helper.stdout.readline()
                except (OSError, ValueError):
                    answer = b""
                if answer:
                    break
                # It went away with nothing to do, or stopped: it is started anew, once.
                self.stop_accessibility_helper()
            else:
                raise AgentError("The desktop couldn't be asked what is on the screen.")
        finally:
            self.accessibility_lock.release()
        try:
            said = json.loads(answer.decode("utf-8"))
        except ValueError:
            raise AgentError("The desktop's answer couldn't be read.")
        if "error" in said:
            raise AgentError(str(said["error"])[:500])
        return json.dumps(said["result"], ensure_ascii=False, separators=(",", ":")).encode("utf-8")

    def stop_accessibility_helper(self):
        helper, self.accessibility_helper = self.accessibility_helper, None
        if helper is None:
            return
        try:
            os.killpg(helper.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            helper.stdin.close()
            helper.stdout.close()
        except OSError:
            pass
        helper.wait()


class PretendSystem(System):
    """Says what it would do instead of doing it, for trying the protocol without a virtual machine."""

    def __init__(self, setup_directory=None):
        # This computer's own setup, if it has one, is none of a pretended system's business.
        self.setup_directory = setup_directory or os.devnull

    def set_clock(self, nanoseconds):
        log("Would set the clock to %d." % nanoseconds)

    def mount_shared_folders(self, tag, mount_point):
        log("Would mount %s at %s." % (tag, mount_point))

    def fit_display(self, width, height, scale):
        log("Would make the display %dx%d at %s." % (width, height, scale))

    def mount_folder_devices(self, folders, mount_point):
        for folder in folders:
            log("Would mount %s at %s." % (folder["tag"], os.path.join(mount_point, folder["name"])))

    def shut_down(self):
        log("Would shut down.")

    def identity(self, account):
        # Whoever pretends isn't root, and commands run as they are.
        return {}

    def session_user(self):
        return os.getuid()

    def session_environment(self, account):
        return {}

    def keys(self, request):
        log("Would type: %s." % json.dumps(request, sort_keys=True))
        return b""

    def accessibility(self, request):
        return json.dumps({"applications": []}).encode("utf-8")


# What is on the screen

class ScreenTree:
    """What is on the screen as the desktop's accessibility tells it, and what can be done to it."""

    STATES = ("ACTIVE", "FOCUSED", "SELECTED", "CHECKED", "PRESSED", "EXPANDED", "EDITABLE")
    # What pressing a part is called, by the toolkits that draw them.
    PRESSES = ("click", "press", "activate", "toggle", "jump", "open")
    # What makes a part worth showing. Most of a tree is boxes that only hold other boxes.
    TELLING = ("identifier", "name", "description", "value", "actions", "states")

    def __init__(self, atspi, everything=False):
        self.atspi = atspi
        # Show the boxes too, and every action a part has.
        self.everything = everything
        self.count = 0
        self.truncated = False
        # Under Wayland an application isn't told where on the screen its windows are, and what it
        # says about the places of its parts is not to be clicked on. Whoever draws the screen knows.
        self.compositor = compositor_process()
        self.places_are_real = True

    def applications(self):
        """Every application on the desktop, with its process and the name its parts' ids start with."""
        desktop = self.atspi.get_desktop(0)
        for index in range(desktop.get_child_count()):
            try:
                application = desktop.get_child_at_index(index)
                if application is None:
                    self.truncated = True
                    continue
                process = application.get_process_id()
            except Exception:
                # One that has gone, or doesn't answer: neither proves that its controls are absent.
                self.truncated = True
                continue
            # A process is what an application stays through its windows opening and closing.
            yield application, process, str(process) if process > 0 else "n%d" % index

    def read(self, only, depth, front=False):
        """Asking takes a moment for each part, and most of a desktop isn't what anyone looks at. Asked
        for what is in front, the other applications are only told by their windows."""
        applications = []
        for application, process, identifier in self.applications():
            try:
                if only and only.lower() not in (application.get_name() or "").lower():
                    continue
                self.places_are_real = self.compositor is None or process == self.compositor
                entries = self.describe(application, identifier, 1 if front else depth, 0, shallow=front)
                applications += [(application, process, identifier, entry) for entry in entries if entry.get("children")]
            except Exception:
                self.truncated = True
                continue
        def is_active(entry):
            return any("active" in (window.get("states") or []) for window in entry.get("children", []))
        told = []
        # Behind every window the desktop's own window may say it is the active one.
        wanted = [item for item in applications if is_active(item[3]) and item[3].get("name") not in ("gjs", "xfdesktop")]
        for application, process, identifier, entry in applications:
            if front and (not wanted or any(application is item[0] for item in wanted)):
                try:
                    self.places_are_real = self.compositor is None or process == self.compositor
                    entry = self.describe(application, identifier, depth, 0)[0]
                except Exception:
                    self.truncated = True
            told.append(entry)
        return {"applications": told, "truncated": self.truncated}

    def describe(self, node, identifier, depth, level, shallow=False):
        """What there is to show of `node`: the part itself with what is in it, or, for a box that
        says nothing of itself, only what is in it. An application is at level 0, its windows at 1."""
        states = node.get_state_set()
        # libatspi reports a failed GetState as DEFUNCT, without raising an error.
        if states is None or states.contains(self.atspi.StateType.DEFUNCT):
            self.truncated = True
            return []
        if level > 0 and not states.contains(self.atspi.StateType.SHOWING):
            return []
        if self.count >= MAX_TREE_NODES:
            self.truncated = True
            return []
        self.count += 1
        entry = {"id": identifier, "role": node.get_role_name()}
        name = node.get_name()
        try:
            # AccessibleId is optional on older AT-SPI providers and bindings.
            accessible_id = node.get_accessible_id()
            if accessible_id is None:
                self.truncated = True
            elif accessible_id:
                entry["identifier"] = accessible_id
        except AttributeError:
            pass
        except Exception as error:
            # libatspi can discard the D-Bus error name, leaving only its message.
            message = str(getattr(error, "message", error)).lower()
            unsupported = message == "property unavailable" or any(reason in message for reason in ("unknownproperty", "unknownmethod", "unknowninterface")) or (
                "accessibleid" in message and any(reason in message for reason in ("unknown property", "no such property", "not found", "not supported", "not implemented"))
            )
            if not unsupported:
                self.truncated = True
        if name:
            entry["name"] = name[:MAX_TREE_TEXT]
        description = node.get_description()
        if description:
            entry["description"] = description[:MAX_TREE_TEXT]
        value = self.value(node)
        if value not in (None, "", name):
            entry["value"] = value
        named = [state.lower() for state in self.STATES if states.contains(getattr(self.atspi.StateType, state))]
        actions = self.actions(node)
        if not self.everything:
            # Names with a dot are the application's own commands, which every part of a window
            # repeats. They can still be asked for by name.
            actions = [action for action in actions if action and "." not in action]
        if actions:
            entry["actions"] = actions
            if not states.contains(self.atspi.StateType.SENSITIVE):
                named.append("disabled")
        if named:
            entry["states"] = named
        bounds = self.bounds(node) if self.places_are_real else None
        if bounds:
            entry["bounds"] = bounds
        children = []
        total = node.get_child_count() if depth > 0 or not shallow else 0
        if total > MAX_TREE_CHILDREN or depth == 0 and total > 0:
            self.truncated = True
        if depth > 0:
            for index in range(min(total, MAX_TREE_CHILDREN)):
                try:
                    child = node.get_child_at_index(index)
                    if child is not None:
                        children += self.describe(child, "%s/%d" % (identifier, index), depth - 1, level + 1, shallow=shallow)
                    else:
                        self.truncated = True
                except Exception:
                    self.truncated = True
        if children:
            entry["children"] = children
        if self.everything or level < 2 or any(key in entry for key in self.TELLING):
            return [entry]
        return children

    def value(self, node):
        try:
            # Asked for by the kind of thing it is: a part has a "get_text" of its own, which is
            # another question.
            text = node.get_text_iface()
            if text is not None:
                count = self.atspi.Text.get_character_count(text)
                return self.atspi.Text.get_text(text, 0, min(count, MAX_TREE_TEXT))
            value = node.get_value_iface()
            if value is not None:
                return self.atspi.Value.get_current_value(value)
        except Exception:
            pass
        return None

    def actions(self, node):
        try:
            action = node.get_action_iface()
            if action is None:
                return []
            return [action.get_action_name(index) for index in range(action.get_n_actions())]
        except Exception:
            return []

    def bounds(self, node):
        try:
            component = node.get_component_iface()
            if component is None:
                return None
            box = component.get_extents(self.atspi.CoordType.SCREEN)
        except Exception:
            return None
        return [box.x, box.y, box.width, box.height] if box.width > 0 and box.height > 0 else None

    def done(self, doing):
        """Whether the application did what was asked of one of its parts. Some say no by failing."""
        try:
            return bool(doing())
        except Exception:
            return False

    def find(self, identifier):
        """The part with this id, as the tree had it."""
        first, *steps = str(identifier).split("/")
        gone = AgentError("Nothing on the screen has the id “%s” any more. Read the tree again." % str(identifier)[:64])
        node = next((application for application, _, name in self.applications() if name == first), None)
        if node is None:
            raise gone
        for step in steps:
            if not step.isdigit() or int(step) >= node.get_child_count():
                raise gone
            node = node.get_child_at_index(int(step))
            if node is None:
                raise gone
        return node

    def act(self, request):
        action = request.get("action")
        node = self.find(request.get("element"))
        what = "The %s “%s”" % (node.get_role_name(), (node.get_name() or "")[:64])
        if action == "press":
            names = self.actions(node)
            wanted = request.get("actionName")
            if wanted is not None:
                # One of the part's actions, asked for by name.
                choice = next((index for index, name in enumerate(names) if name == wanted), None)
            else:
                choice = next((index for index, name in enumerate(names) if name.lower() in self.PRESSES), None)
                if choice is None and len(names) == 1:
                    choice = 0
            if choice is None:
                missing = "has nothing to press" if wanted is None else "has no action called “%s”" % str(wanted)[:64]
                has = "Its actions: %s." % ", ".join(names[:24]) if names else "It has no actions."
                raise AgentError("%s %s. %s" % (what, missing, has))
            if not self.done(lambda: node.get_action_iface().do_action(choice)):
                raise AgentError("%s didn't take the press." % what)
        elif action == "set":
            text = request.get("text")
            if not isinstance(text, str):
                raise AgentError("The request has no text.")
            editable = node.get_editable_text_iface()
            if editable is None:
                # Some text fields say what is in them and don't let it be set.
                raise AgentError(
                    "%s doesn't take text this way. If it is a text field, give it the keyboard with "
                    "`swiftvm control <machine> focus`, and type." % what
                )
            if not self.done(lambda: editable.set_text_contents(text)):
                raise AgentError("%s didn't take the text." % what)
        elif action == "focus":
            component = node.get_component_iface()
            if component is None or not self.done(component.grab_focus):
                raise AgentError("%s can't be given the keyboard this way. Click on it instead." % what)
        else:
            raise AgentError("A part of the screen can be pressed, set or focused, not “%s”." % str(action)[:32])
        return {"id": str(request.get("element")), "role": node.get_role_name(), "name": node.get_name() or ""}


def type_text(tree, request):
    """Puts text where the keyboard is, in the application that has it."""
    text = request.get("text")
    if not isinstance(text, str) or not text:
        raise AgentError("The request has no text.")

    def focused(node, depth):
        states = node.get_state_set()
        if not states.contains(tree.atspi.StateType.SHOWING):
            return None
        if states.contains(tree.atspi.StateType.FOCUSED):
            return node
        if depth <= 0:
            return None
        for index in range(min(node.get_child_count(), MAX_TREE_CHILDREN)):
            child = node.get_child_at_index(index)
            found = child is not None and focused(child, depth - 1)
            if found:
                return found
        return None

    for application, _, _ in tree.applications():
        for index in range(application.get_child_count()):
            window = application.get_child_at_index(index)
            if window is None or not window.get_state_set().contains(tree.atspi.StateType.ACTIVE):
                continue
            node = focused(window, DEFAULT_TREE_DEPTH)
            if node is None:
                continue
            editable = node.get_editable_text_iface()
            if editable is None:
                break
            caret = 0
            reader = node.get_text_iface()
            if reader is not None:
                caret = max(reader.get_caret_offset(), 0)
            if not tree.done(lambda: editable.insert_text(caret, text, len(text.encode("utf-8")))):
                break
            return {"typed": len(text)}
    raise AgentError(
        "What has the keyboard doesn't take text from the guest tools, and the machine's keyboard has no keys for all of it. "
        "Put it on the clipboard with `swiftvm control <machine> clipboard`, and paste."
    )


def compositor_process():
    """The process that draws a Wayland session's screen, or None where there is no such session."""
    runtime, display = os.environ.get("XDG_RUNTIME_DIR"), os.environ.get("WAYLAND_DISPLAY")
    if not runtime or not display:
        return None
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as line:
            line.connect(os.path.join(runtime, display))
            # Who is at the other end, as the kernel knows it: process, user and group.
            return struct.unpack("=iII", line.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[0]
    except (OSError, AttributeError, struct.error):
        # A Wayland session whose screen can't be asked about: nobody's places are taken as real.
        return 0


def turn_accessibility_on():
    """Says that someone is listening. Some applications only describe themselves once that is said."""
    try:
        from gi.repository import Gio, GLib
        bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        setting = GLib.Variant("(ssv)", ("org.a11y.Status", "IsEnabled", GLib.Variant("b", True)))
        bus.call_sync(
            "org.a11y.Bus", "/org/a11y/bus", "org.freedesktop.DBus.Properties", "Set", setting, None,
            Gio.DBusCallFlags.NONE, 2000, None,
        )
    except Exception:
        # A desktop that has no such switch describes itself anyway, or not at all.
        pass


def accessibility_answer(atspi, request):
    """What there is to say about a job, as one object: its result, or the error."""
    if atspi is None:
        return {"error": (
            "Reading what is on the screen takes two packages in the guest that this system doesn't have. "
            "Install them with: sudo apt install python3-gi gir1.2-atspi-2.0"
            " (on Arch Linux: sudo pacman -S python-gobject at-spi2-core)"
        )}
    turn_accessibility_on()
    tree = ScreenTree(atspi, everything=request.get("all") is True)
    try:
        kind = request.get("type")
        if kind == "tree":
            depth = request.get("depth")
            if not isinstance(depth, int) or isinstance(depth, bool) or depth < 1:
                depth = DEFAULT_TREE_DEPTH
            only = request.get("application")
            return {"result": tree.read(only if isinstance(only, str) else None, depth, request.get("front") is True)}
        if kind == "keys":
            return {"result": type_text(tree, request)}
        return {"result": tree.act(request)}
    except AgentError as problem:
        return {"error": str(problem)}
    except Exception as problem:
        return {"error": "The desktop didn't answer: %s" % (str(problem) or type(problem).__name__)}


def accessibility_server():
    """Answers jobs from the agent, one JSON object per line, as the user at the screen.

    Loading what it takes to read a desktop is most of the time that reading it takes, so this stays
    with it loaded. Each job is answered by a fork of it, which knows nothing of the one before: what
    an application said last time isn't taken for what it says now, and one that hangs takes nothing
    with it. It leaves when it has had nothing to do for a while, and the agent starts it again.
    """
    try:
        import gi
        gi.require_version("Atspi", "2.0")
        from gi.repository import Atspi, Gio, GLib  # noqa: F401 (loaded once, for every fork to have)
    except (ImportError, ValueError):
        Atspi = None
    while True:
        ready, _, _ = select.select([sys.stdin.buffer], [], [], ACCESSIBILITY_IDLE_TIME)
        if not ready:
            return 0
        line = sys.stdin.buffer.readline()
        if not line:
            return 0
        process = os.fork()
        if process == 0:
            try:
                try:
                    request = json.loads(line.decode("utf-8"))
                    answer = accessibility_answer(Atspi, request) if isinstance(request, dict) else {"error": "That isn't a job."}
                except ValueError:
                    answer = {"error": "That isn't a job."}
                said = json.dumps(answer, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + b"\n"
                while said:
                    said = said[os.write(1, said):]
            except BaseException:
                os._exit(1)
            os._exit(0)
        _, status = os.waitpid(process, 0)
        if status != 0:
            # One that went down has said nothing, and the agent is waiting for a line.
            os.write(1, b'{"error":"Reading the desktop went wrong in the guest."}\n')


def folder_device_tags():
    """The tags of the folders shared through virtio 9p devices: one each, on QEMU."""
    tags = set()
    for path in glob.glob("/sys/bus/virtio/drivers/9pnet_virtio/*/mount_tag"):
        try:
            with open(path, "rb") as file:
                tags.add(file.read().rstrip(b"\x00\n").decode("utf-8", "replace"))
        except OSError:
            pass
    return tags


def open_address_notices():
    """A socket on which the kernel says that links or addresses have changed, or None."""
    try:
        notices = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, socket.NETLINK_ROUTE)
        notices.bind((0, RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV6_IFADDR))
        notices.setblocking(False)
        return notices
    except (AttributeError, OSError):
        return None


class SessionClipboard:
    """Shares text and copied files with the desktop at the screen. Where the Wayland compositor lets a program watch
    its clipboard (data-control), wl-paste does. Elsewhere a helper watches the X11 clipboard, which
    XWayland keeps the same as Wayland's in desktops that don't, such as GNOME. Both wait for changes;
    only session changes are polled. Watchers and selection owners run as the desktop's user."""

    def __init__(self, agent, wayland, x11, beside_spice):
        self.agent = agent
        # What this system has to share with: wl-clipboard, and Xlib with its XFixes extension.
        self.wayland = wayland
        self.x11 = x11
        # Whether the Mac may share the clipboard through spice-vdagent as well, on Apple's backend. Two
        # programs that both take over X11's clipboard each take what the other put there for a copy.
        self.beside_spice = beside_spice
        # The Wayland displays, by user, whose compositor doesn't let wl-paste watch.
        self.without_data_control = set()
        self.watcher = None
        self.session = None
        self.received = b""
        self.seen = None
        self.first = True
        self.next_look = 0

    def spice_shares_text(self):
        """Whether spice-vdagent may share the desktop's text with the Mac as well. Text that it shares
        passes for something copied on the Mac, which would take the place of files copied here."""
        return self.beside_spice and os.path.exists(SPICE_PORT)

    def active_session(self, files=False):
        """The session at the screen whose clipboard is shared, with its user's account and environment.
        With `files`, also an X11 one whose text spice-vdagent shares, for files from the Mac."""
        user = self.agent.system.session_user(active_only=True)
        try:
            account = pwd.getpwuid(user) if user is not None else None
        except KeyError:
            return None
        environment = self.agent.system.environment(account) if account else {}
        wayland, x11 = environment.get("WAYLAND_DISPLAY"), environment.get("DISPLAY")
        if self.wayland and wayland and (user, wayland) not in self.without_data_control:
            kind, display = "wayland", wayland
        elif self.x11 and x11 and (wayland or files or not self.spice_shares_text()):
            # spice-vdagent shares an X11 desktop's text in its place. In a Wayland one it sees only what
            # XWayland passes it, so the text is shared here as well.
            kind, display = "x11", x11
        else:
            return None
        signature = None
        if "hyprland" in environment.get("XDG_CURRENT_DESKTOP", "").lower():
            # Omarchy's Wayland lock does not set logind's LockedHint. Ask the compositor as its
            # user, and fail closed if it cannot say whether a session lock holds the screen.
            sockets = glob.glob("/run/user/%d/hypr/*/.socket.sock" % user)
            try:
                signature = os.path.basename(os.path.dirname(max(sockets, key=os.path.getmtime)))
                environment["HYPRLAND_INSTANCE_SIGNATURE"] = signature
                monitors = json.loads(subprocess.run(
                    ["hyprctl", "-j", "monitors"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL, timeout=2, check=True,
                    env=environment, **self.agent.system.identity(account),
                ).stdout)
                if not isinstance(monitors, list) or not monitors or any(not isinstance(m, dict) for m in monitors):
                    return None
                blockers = [m.get("solitaryBlockedBy") for m in monitors]
                if any(not isinstance(b, list) or "LOCK" in b for b in blockers):
                    return None
                if not any("WORKSPACE" not in b for b in blockers):
                    return None
            except (OSError, subprocess.SubprocessError, ValueError):
                return None
        return (user, kind, display, signature), account, environment

    def look(self):
        self.next_look = time.monotonic() + 3
        active = self.active_session()
        session, account, environment = active if active else (None, None, {})
        if session == self.session and self.watcher and self.watcher.poll() is None:
            return
        self.close()
        if session is None:
            # Whoever logs in next may have another compositor at the same display.
            self.without_data_control.clear()
            return
        try:
            watch = "--clipboard-watch" if session[1] == "wayland" else "--clipboard-x11-watch"
            # The text spice-vdagent shares would race files copied here to the Mac's clipboard, and win at
            # times: beside it, they go as their paths in text.
            self.watcher = subprocess.Popen(
                [sys.executable, "-I", os.path.abspath(__file__), watch] + (["--text-only"] if self.spice_shares_text() else []),
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                env=environment, **self.agent.system.identity(account),
            )
        except OSError:
            return
        self.session = session
        os.set_blocking(self.watcher.stdout.fileno(), False)
        self.agent.selector.register(self.watcher.stdout, selectors.EVENT_READ, self.changed)

    def close(self):
        if self.watcher:
            try:
                self.agent.selector.unregister(self.watcher.stdout)
            except (KeyError, ValueError):
                pass
            self.watcher.terminate()
            try:
                self.watcher.wait(timeout=1)
            except subprocess.TimeoutExpired:
                self.watcher.kill()
                self.watcher.wait()
            self.watcher.stdout.close()
        self.watcher = None
        self.session = None
        self.received = b""
        self.seen = None
        self.first = True

    def changed(self, source):
        if self.watcher is None or source is not self.watcher.stdout:
            return
        try:
            data = os.read(source.fileno(), 64 * 1024)
        except BlockingIOError:
            return
        if not data:
            if self.session and self.session[1] == "wayland" and self.first:
                # wl-paste gives up at once, without a word, where the compositor doesn't let it
                # watch. Its XWayland, if it has one, shares the clipboard instead.
                self.without_data_control.add((self.session[0], self.session[2]))
                self.next_look = 0
            self.close()
            return
        self.received += data
        while self.session and b"\n" in self.received:
            line, _, self.received = self.received.partition(b"\n")
            if len(line) >= MAX_LINE:
                continue
            try:
                value = json.loads(line)
            except ValueError:
                continue
            # Text, or the paths of copied files.
            if isinstance(value, list) and value and all(isinstance(path, str) for path in value):
                mark = hash(tuple(value))
            elif isinstance(value, str):
                mark = hash(value)
            else:
                continue
            if self.first:
                # The initial selection predates sharing. Ask for the Mac's current text instead;
                # the host only answers while this machine has sharing enabled.
                self.first = False
                if self.seen is None:
                    self.seen = mark
                self.agent.send({"type": "clipboard-request"})
            elif mark != self.seen:
                self.seen = mark
                active = self.active_session() if value else None
                if active and active[0] == self.session:
                    self.agent.send(clipboard_message(value))
        if len(self.received) >= MAX_LINE:
            self.close()

    def put(self, text):
        # Never retain host text for someone who logs in later, or write into an inactive session.
        self.look()
        if self.session is None or hash(text) == self.seen:
            return
        account = pwd.getpwuid(self.session[0])
        if self.session[1] == "wayland":
            command = ["/usr/bin/wl-copy", "--type", "text/plain;charset=utf-8"]
        else:
            command = [sys.executable, "-I", os.path.abspath(__file__), "--clipboard-x11-copy"]
        try:
            # Both leave a process of their own behind that holds the text until something else is copied.
            result = subprocess.run(
                command, input=text.encode("utf-8"),
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3,
                env=self.agent.system.environment(account), **self.agent.system.identity(account),
            )
            if result.returncode == 0:
                self.seen = hash(text)
        except (OSError, subprocess.SubprocessError):
            pass

    def put_files(self, copy, items):
        """Puts on the clipboard the files copied on the Mac, which have arrived in the copy's folder."""
        # Never retain host files for someone who logs in later, or write into an inactive session.
        self.look()
        active = self.active_session(files=True)
        if active is None:
            return
        session, account, environment = active
        # Where the helper finds them, as the watcher will then say.
        paths = tuple(os.path.join(account.pw_dir, CLIPBOARD_FOLDER, copy, item["name"]) for item in items)
        kind = "x11-files" if session[1] == "x11" and self.spice_shares_text() else session[1]
        try:
            # The helper leaves a process of its own behind that holds the files until something else is copied.
            result = subprocess.run(
                [sys.executable, "-I", os.path.abspath(__file__), "--clipboard-copy-files", kind],
                input=json.dumps({"copy": copy, "items": items}).encode("utf-8"),
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3,
                env=environment, **self.agent.system.identity(account),
            )
            if result.returncode == 0 and session == self.session:
                self.seen = hash(paths)
        except (OSError, subprocess.SubprocessError):
            pass


def clipboard_message(value):
    """The message that says what was copied: text, or the paths of files."""
    if isinstance(value, list):
        return {"type": "clipboard-files", "paths": value}
    return {"type": "clipboard", "text": value}


def fits_in_a_line(message):
    """Whether `message` fits in a line to the Mac."""
    return len(json.dumps(message, separators=(",", ":")).encode("utf-8")) + 1 <= MAX_LINE


def file_uris(paths):
    """The `file:` URIs of `paths`, as a list of files has them on a clipboard or in a drag."""
    import urllib.parse
    return ["file://" + urllib.parse.quote(path) for path in paths]


def file_paths(data):
    """The paths of the files on this system that a text/uri-list names, or the list GNOME's file managers
    copy, which begins with a line that says whether to copy or move them. Empty when it names none, or
    names one that a message can't say as it is: all go as text then, rather than some, or another file."""
    import urllib.parse
    paths = []
    try:
        for line in data.decode("utf-8").splitlines():
            line = line.strip()
            # GNOME's begins with whether to copy or move, and a uri-list may have comments.
            if not line or line.startswith("#") or (not paths and line in ("copy", "cut")):
                continue
            parts = urllib.parse.urlsplit(line)
            path = urllib.parse.unquote(parts.path, errors="strict")
            if parts.scheme != "file" or parts.netloc not in ("", "localhost") or not path.startswith("/") or "\0" in path:
                return []
            paths.append(path)
    except ValueError:
        return []
    return paths


def pointer_devices():
    """The input devices with mouse buttons, open to be asked which are held. One with letter keys is
    left out: what is typed isn't the catcher's to read."""
    devices = []
    for capabilities in sorted(glob.glob("/sys/class/input/event*/device/capabilities/key")):
        try:
            with open(capabilities) as file:
                # Words of the machine's size, the highest first.
                keys = int("".join(word.zfill(16) for word in file.read().split()) or "0", 16)
        except (OSError, ValueError):
            continue
        if not any(keys >> button & 1 for button in POINTER_BUTTONS) or keys >> KEY_A & 1:
            continue
        try:
            devices.append(os.open("/dev/input/" + capabilities.split("/")[4], os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC))
        except OSError:
            continue
    return devices


class FileDrops:
    """Readies drags of files from the Mac, calls them off, and catches drags going the other way.
    A helper does each drag as the desktop's user. Its answers come as lines."""

    def __init__(self, agent):
        self.agent = agent
        self.helper = None
        self.drop = None
        # Requests the helper has yet to answer: their id, what answers them, and the connection.
        self.waiting = []
        # Once the strips are up, the helper may still say what files came over them.
        self.catching = None
        self.received = b""

    def ready(self, message):
        drop, items = message.get("drop"), message.get("items")
        if not is_drop(drop, items):
            raise AgentError("That isn't a drop of files.")
        self.start(drop)
        self.tell(json.dumps([{"name": item["name"], "folder": item.get("folder", False)} for item in items]))
        return self.wait(message, "ready")

    def catch(self, message):
        if type(message.get("id")) is not int:
            return
        if self.drop is not None:
            raise AgentError("A drop of files from the Mac is still under way.")
        self.start()
        return self.wait(message, "ready")

    def start(self, drop=None):
        self.end()
        user = self.agent.system.session_user(active_only=True)
        try:
            account = pwd.getpwuid(user) if user is not None else None
        except KeyError:
            account = None
        environment = self.agent.system.environment(account) if account else {}
        if not environment.get("DISPLAY"):
            raise AgentError("Nobody is logged in at the screen with a desktop that has X11 or XWayland for a drag to begin in.")
        # The helper can't open the mouse as the desktop's user, and is handed it.
        buttons = [] if drop else pointer_devices()
        arguments = ["--drop-x11", drop] if drop else ["--catch-x11", *map(str, buttons)]
        try:
            helper = subprocess.Popen(
                [sys.executable, "-I", os.path.abspath(__file__), *arguments],
                stdin=subprocess.PIPE if drop else subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                env=environment, pass_fds=buttons, **self.agent.system.identity(account),
            )
        finally:
            for device in buttons:
                os.close(device)
        os.set_blocking(helper.stdout.fileno(), False)
        self.agent.selector.register(helper.stdout, selectors.EVENT_READ, self.said)
        self.helper, self.drop = helper, drop

    def cancel(self, message):
        drop = message.get("drop")
        if self.drop is None or drop != self.drop:
            # Its helper has ended, and taken its folder along, or dropped the files.
            return None
        self.tell("cancel")
        return self.wait(message, "cancelled")

    def wait(self, message, answer):
        identifier = message.get("id")
        if isinstance(identifier, int) and not isinstance(identifier, bool):
            self.waiting.append((identifier, answer, self.agent.connection))
        return LATER

    def tell(self, line):
        try:
            self.helper.stdin.write(line.encode("utf-8") + b"\n")
            self.helper.stdin.flush()
        except OSError:
            pass

    def said(self, source):
        if self.helper is None or source is not self.helper.stdout:
            return
        try:
            data = os.read(source.fileno(), 64 * 1024)
        except BlockingIOError:
            return
        except OSError:
            data = b""
        if not data:
            self.end()
            return
        self.received += data
        while b"\n" in self.received:
            line, _, self.received = self.received.partition(b"\n")
            if len(line) >= MAX_LINE:
                self.end()
                return
            if self.catching:
                self.dragged(line)
                continue
            word, _, why = line.decode("utf-8", "replace").partition(" ")
            for entry in self.waiting:
                if entry[1] == "ready" and word in ("ready", "error") or entry[1] == "cancelled" and word == "cancelled":
                    self.waiting.remove(entry)
                    if word == "ready" and self.drop is None:
                        self.catching = entry
                    self.answer(entry, None if word != "error" else why or "The drag couldn't begin.")
                    break
        if len(self.received) >= MAX_LINE:
            self.end()

    def dragged(self, line):
        """Tells the Mac once what was caught, only if the whole list can go."""
        identifier, _, connection = self.catching
        self.catching = None
        if connection is not self.agent.connection:
            return
        try:
            paths = json.loads(line)
        except (ValueError, RecursionError):
            return
        message = {"type": "dragged-files", "id": identifier, "paths": paths}
        if (not isinstance(paths, list) or not paths
                or not all(isinstance(path, str) and path.startswith("/") and "\0" not in path for path in paths)
                or not fits_in_a_line(message)):
            return
        self.agent.send(message)

    def answer(self, entry, error):
        identifier, _, connection = entry
        # An app that connected anew asked nothing of this.
        if connection is not self.agent.connection:
            return
        result = {"type": "result", "id": identifier, "ok": error is None}
        if error is not None:
            result["error"] = error
        self.agent.send(result)

    def end(self):
        """Lets the helper go. A drag that was let go of ends by itself, once the app has the files, and one
        that wasn't is called off. What the helper hasn't answered is answered."""
        if self.helper is not None:
            try:
                self.agent.selector.unregister(self.helper.stdout)
            except (KeyError, ValueError):
                pass
            self.helper.stdout.close()
            if self.drop is None:
                # The strips must come down even if the helper is waiting on the X server.
                self.helper.terminate()
            else:
                try:
                    self.helper.stdin.close()
                except OSError:
                    pass
            # Reaped once it has ended, by a thread that only waits.
            threading.Thread(target=self.helper.wait, daemon=True).start()
        waiting = self.waiting
        self.catching = None
        self.helper, self.drop, self.waiting, self.received = None, None, [], b""
        for entry in waiting:
            # A drag that was called off has nothing left to call off.
            self.answer(entry, None if entry[1] == "cancelled" else "The drag ended before it began.")


def clipboard_watch(text_only):
    if not end_with_parent():
        return 1
    os.execv("/usr/bin/wl-paste", [
        "wl-paste", "--no-newline", "--type", "text", "--watch",
        sys.executable, "-I", os.path.abspath(__file__), "--clipboard-event",
    ] + (["--text-only"] if text_only else []))


def clipboard_event(text_only):
    # Bound both memory and the time spent reading a selection from another guest application.
    signal.alarm(5)
    value = ""
    if os.environ.get("CLIPBOARD_STATE") not in ("nil", "clear", "sensitive"):
        offered = wayland_paste("--list-types").decode("utf-8", "replace").split()
        # Files that were copied come with their names as text, which they go before. wl-paste takes their
        # list for text: where only text goes, files copied with none, as the Mac's are, go as nothing.
        value = "" if text_only else wayland_copied_files(offered)
        plain = ("text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT")
        if not value and (not text_only or any(kind in offered for kind in plain)):
            data = sys.stdin.buffer.read(MAX_LINE + 1)
            if len(data) <= MAX_LINE:
                try:
                    value = data.decode("utf-8")
                except UnicodeDecodeError:
                    pass
    if not fits_in_a_line(clipboard_message(value)):
        value = ""
    print(json.dumps(value), flush=True)
    return 0


def wayland_paste(*arguments):
    """What wl-paste says when run with `arguments`, as far as a byte past MAX_LINE, which is too much to
    share: memory stays bounded whatever another application offers. Empty when it says nothing, fails,
    or takes longer than two seconds: what came before may be only part of it."""
    try:
        with subprocess.Popen(
            ["/usr/bin/wl-paste"] + list(arguments), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        ) as paste:
            timer = threading.Timer(2, paste.kill)
            timer.start()
            try:
                data = paste.stdout.read(MAX_LINE + 1)
                if len(data) > MAX_LINE:
                    return data
                return data if paste.wait() == 0 else b""
            finally:
                timer.cancel()
                paste.kill()
    except OSError:
        return b""


def wayland_copied_files(offered):
    """The paths of the files on the Wayland clipboard, which offers the types `offered`, if what is on it
    is files that fit in a message."""
    if "text/uri-list" not in offered:
        return []
    data = wayland_paste("--no-newline", "--type", "text/uri-list")
    return file_paths(data) if len(data) <= MAX_LINE else []


def clipboard_tools():
    """Whether this system has what sharing the clipboard takes: wl-clipboard for Wayland, and Xlib
    with its XFixes extension for X11 and XWayland."""
    import ctypes.util
    if sys.version_info < (3, 9):
        # What starts the helpers as the desktop's user came with that version.
        return False, False
    wayland = all(os.access(path, os.X_OK) for path in ("/usr/bin/wl-copy", "/usr/bin/wl-paste"))
    x11 = all(ctypes.util.find_library(name) for name in ("X11", "Xfixes"))
    return wayland, x11


class X11Clipboard:
    """Just enough of Xlib, through ctypes, to read the X11 clipboard, hear when it changes, and hold
    text or files on it. Runs as the desktop's user, in a process of its own. Assumes a 64-bit system."""

    SELECTION_CLEAR, SELECTION_REQUEST, SELECTION_NOTIFY = 29, 30, 31
    # The size of Xlib's XEvent, and where in it the fields that are read here are.
    EVENT_SIZE = 192
    # How long the program that holds the clipboard gets to hand it over.
    READ_TIMEOUT = 2.0

    def __init__(self):
        import ctypes
        import ctypes.util
        self.ctypes = ctypes
        c_ulong, c_long, c_int, c_void_p = ctypes.c_ulong, ctypes.c_long, ctypes.c_int, ctypes.c_void_p
        x = self.xlib = ctypes.CDLL(ctypes.util.find_library("X11"))
        fixes = ctypes.CDLL(ctypes.util.find_library("Xfixes"))
        for name, result, arguments in (
            ("XOpenDisplay", c_void_p, [ctypes.c_char_p]),
            ("XDefaultRootWindow", c_ulong, [c_void_p]),
            ("XCreateSimpleWindow", c_ulong, [c_void_p, c_ulong, c_int, c_int, ctypes.c_uint, ctypes.c_uint, ctypes.c_uint, c_ulong, c_ulong]),
            ("XInternAtom", c_ulong, [c_void_p, ctypes.c_char_p, c_int]),
            ("XConvertSelection", c_int, [c_void_p, c_ulong, c_ulong, c_ulong, c_ulong, c_ulong]),
            ("XGetWindowProperty", c_int, [
                c_void_p, c_ulong, c_ulong, c_long, c_long, c_int, c_ulong, ctypes.POINTER(c_ulong),
                ctypes.POINTER(c_int), ctypes.POINTER(c_ulong), ctypes.POINTER(c_ulong), ctypes.POINTER(c_void_p),
            ]),
            ("XChangeProperty", c_int, [c_void_p, c_ulong, c_ulong, c_ulong, c_int, c_int, c_void_p, c_int]),
            ("XSetSelectionOwner", c_int, [c_void_p, c_ulong, c_ulong, c_ulong]),
            ("XGetSelectionOwner", c_ulong, [c_void_p, c_ulong]),
            ("XSendEvent", c_int, [c_void_p, c_ulong, c_int, c_long, c_void_p]),
            ("XNextEvent", c_int, [c_void_p, c_void_p]),
            ("XPending", c_int, [c_void_p]),
            ("XConnectionNumber", c_int, [c_void_p]),
            ("XFlush", c_int, [c_void_p]),
            ("XFree", c_int, [c_void_p]),
            ("XDeleteProperty", c_int, [c_void_p, c_ulong, c_ulong]),
            ("XExtendedMaxRequestSize", c_long, [c_void_p]),
            ("XMaxRequestSize", c_long, [c_void_p]),
            ("XSetErrorHandler", c_void_p, [c_void_p]),
        ):
            function = getattr(x, name)
            function.restype, function.argtypes = result, arguments
        fixes.XFixesQueryExtension.restype = c_int
        fixes.XFixesQueryExtension.argtypes = [c_void_p, ctypes.POINTER(c_int), ctypes.POINTER(c_int)]
        fixes.XFixesSelectSelectionInput.argtypes = [c_void_p, c_ulong, c_ulong, c_ulong]
        self.fixes = fixes
        # A program that went away before it was answered is no reason to end: Xlib's own handler
        # would end this process for it.
        self.ignore_errors = ctypes.CFUNCTYPE(c_int, c_void_p, c_void_p)(lambda display, error: 0)
        x.XSetErrorHandler(self.ctypes.cast(self.ignore_errors, c_void_p))
        self.display = x.XOpenDisplay(None)
        if not self.display:
            raise OSError("The X server can't be reached.")
        self.window = x.XCreateSimpleWindow(self.display, x.XDefaultRootWindow(self.display), 0, 0, 1, 1, 0, 0, 0)
        self.event = ctypes.create_string_buffer(self.EVENT_SIZE)
        atom = lambda name: x.XInternAtom(self.display, name.encode(), 0)
        self.clipboard = atom("CLIPBOARD")
        self.property = atom("SWIFTVM_CLIPBOARD")
        self.targets = atom("TARGETS")
        self.utf8 = atom("UTF8_STRING")
        self.plain_utf8 = atom("text/plain;charset=utf-8")
        self.string = atom("STRING")
        self.text = atom("TEXT")
        self.atom = atom("ATOM")
        self.incr = atom("INCR")
        self.uri_list = atom("text/uri-list")
        self.copied_files = atom("x-special/gnome-copied-files")
        # What password managers mark what they copy with, which wl-paste keeps to itself as well.
        self.sensitive = atom("x-kde-passwordManagerHint")

    def field(self, event, offset, kind="Q"):
        return struct.unpack_from("=" + kind, event, offset)[0]

    def next_event(self, timeout=None):
        """The next event, or None if none comes within `timeout` seconds."""
        deadline = None if timeout is None else time.monotonic() + timeout
        connection = self.xlib.XConnectionNumber(self.display)
        while not self.xlib.XPending(self.display):
            remaining = None if deadline is None else deadline - time.monotonic()
            if remaining is not None and remaining <= 0:
                return None
            select.select([connection], [], [], remaining)
        self.xlib.XNextEvent(self.display, self.event)
        return self.event.raw

    # Watching

    def watch(self):
        """Has the X server say whenever something else holds the clipboard. Returns the kind of event it says it with."""
        base, error = self.ctypes.c_int(), self.ctypes.c_int()
        if not self.fixes.XFixesQueryExtension(self.display, self.ctypes.byref(base), self.ctypes.byref(error)):
            raise OSError("The X server can't say when the clipboard changes.")
        # A new owner, and an owner whose window or program went away.
        self.fixes.XFixesSelectSelectionInput(self.display, self.xlib.XDefaultRootWindow(self.display), self.clipboard, 1 | 2 | 4)
        self.xlib.XFlush(self.display)
        return base.value

    def read(self, target, limit):
        """What the clipboard holds as `target`, at most `limit` bytes, or None. Returns whether the
        clipboard changed meanwhile as well."""
        self.xlib.XConvertSelection(self.display, self.clipboard, target, self.property, self.window, 0)
        deadline = time.monotonic() + self.READ_TIMEOUT
        changed = False
        while True:
            event = self.next_event(deadline - time.monotonic())
            if event is None:
                return None, changed
            kind = self.field(event, 0, "i")
            if kind != self.SELECTION_NOTIFY:
                changed = True
                continue
            # A late answer to an earlier question isn't this one's.
            if self.field(event, 32) != self.window or self.field(event, 48) != target:
                continue
            if self.field(event, 56) == 0:
                return None, changed
            return self.take_property(limit), changed

    def take_property(self, limit):
        ctypes = self.ctypes
        kind, format, count, after = ctypes.c_ulong(), ctypes.c_int(), ctypes.c_ulong(), ctypes.c_ulong()
        data = ctypes.c_void_p()
        status = self.xlib.XGetWindowProperty(
            self.display, self.window, self.property, 0, (limit + 3) // 4 + 1, 0, 0,
            ctypes.byref(kind), ctypes.byref(format), ctypes.byref(count), ctypes.byref(after), ctypes.byref(data),
        )
        if status != 0:
            return None
        try:
            # Too big to share: what comes in parts, or more than fits. Deleting what says it comes
            # in parts would ask for the parts, which nobody reads.
            if kind.value == self.incr:
                return None
            self.xlib.XDeleteProperty(self.display, self.window, self.property)
            if after.value or not data.value:
                return None
            size = count.value * {8: 1, 16: 2, 32: 8}.get(format.value, 0)
            if size > limit:
                return None
            return ctypes.string_at(data.value, size)
        finally:
            if data.value:
                self.xlib.XFree(data)

    def current(self, limit, files=True):
        """What the clipboard holds to share: the paths of copied files unless not `files`, or text, empty
        when it holds neither. Returns whether the clipboard changed while it was read as well."""
        if not self.xlib.XGetSelectionOwner(self.display, self.clipboard):
            return "", False
        targets, changed = self.read(self.targets, 4096)
        offered = struct.unpack("=%dQ" % (len(targets) // 8), targets[:len(targets) // 8 * 8]) if targets else ()
        if self.sensitive in offered:
            return "", changed
        # Files that were copied come with their names as text, which they go before.
        for target in (self.uri_list, self.copied_files) if files else ():
            if target in offered:
                data, changed_again = self.read(target, limit)
                changed = changed or changed_again
                paths = file_paths(data or b"")
                if paths:
                    return paths, changed
        data, changed_again = self.read(self.utf8, limit)
        try:
            return (data or b"").decode("utf-8"), changed or changed_again
        except UnicodeDecodeError:
            return "", changed or changed_again

    # Holding

    def text_offers(self, data):
        """What holding `data`, UTF-8 text, offers for each target that asks for text: its kind, and the bytes."""
        latin = data.decode("utf-8").encode("latin-1", "replace")
        return {
            self.utf8: (self.utf8, data), self.plain_utf8: (self.utf8, data), self.text: (self.utf8, data),
            self.string: (self.string, latin),
        }

    def file_offers(self, paths, with_text=True):
        """What holding the files at `paths` offers: the list that file managers paste, and their paths as
        text unless not `with_text`."""
        uris = file_uris(paths)
        offers = {
            self.uri_list: (self.uri_list, "".join(uri + "\r\n" for uri in uris).encode("utf-8")),
            self.copied_files: (self.copied_files, "\n".join(["copy"] + uris).encode("utf-8")),
        }
        if with_text:
            named = "\n".join(paths).encode("utf-8")
            offers.update({self.utf8: (self.utf8, named), self.plain_utf8: (self.utf8, named)})
        return offers

    def hold(self, offers):
        """Holds on the clipboard what `offers` has for each target, if the X server takes each in one
        piece. Returns whether it does."""
        largest = self.xlib.XExtendedMaxRequestSize(self.display) or self.xlib.XMaxRequestSize(self.display)
        if any(len(data) > largest * 4 - 1024 for _, data in offers.values()):
            return False
        self.offers = offers
        self.xlib.XSetSelectionOwner(self.display, self.clipboard, self.window, 0)
        return self.xlib.XGetSelectionOwner(self.display, self.clipboard) == self.window

    def serve(self):
        """Hands what it holds to whoever asks for it, until something else is copied."""
        while True:
            event = self.next_event()
            kind = self.field(event, 0, "i")
            if kind == self.SELECTION_CLEAR and self.field(event, 40) == self.clipboard:
                return
            if kind == self.SELECTION_REQUEST:
                self.answer(event)

    def answer(self, event):
        ctypes = self.ctypes
        requestor, selection, target, property = (self.field(event, offset) for offset in (40, 48, 56, 64))
        # Programs from before X11 had properties named say none, and mean the target's.
        property = property or target
        if selection != self.clipboard:
            property = 0
        elif target == self.targets:
            offered = (self.targets,) + tuple(self.offers)
            atoms = (ctypes.c_ulong * len(offered))(*offered)
            self.xlib.XChangeProperty(self.display, requestor, property, self.atom, 32, 0, atoms, len(offered))
        elif target in self.offers:
            kind, data = self.offers[target]
            self.xlib.XChangeProperty(self.display, requestor, property, kind, 8, 0, data, len(data))
        else:
            property = 0
        reply = ctypes.create_string_buffer(self.EVENT_SIZE)
        struct.pack_into("=i", reply, 0, self.SELECTION_NOTIFY)
        struct.pack_into("=i", reply, 16, 1)
        struct.pack_into("=QQQQQQ", reply, 24, self.display, requestor, selection, target, property, self.field(event, 72))
        self.xlib.XSendEvent(self.display, requestor, 0, 0, reply)
        self.xlib.XFlush(self.display)


def end_with_parent():
    """Has Linux end this process with the one that started it, even when the agent itself is ended
    without a chance to: the service leaves automation jobs alive when it is replaced, and this isn't one."""
    import ctypes
    parent = os.getppid()
    return parent != 1 and ctypes.CDLL(None).prctl(1, signal.SIGTERM, 0, 0, 0) == 0 and os.getppid() == parent


def clipboard_x11_watch(text_only):
    """Says what the X11 clipboard holds, as a line of JSON, at the start and whenever it changes."""
    if not end_with_parent():
        return 1
    try:
        clipboard = X11Clipboard()
        changes = clipboard.watch()
    except OSError:
        return 1
    # A line has to fit in a message to the Mac, with what the message adds.
    limit = MAX_LINE - 64
    while True:
        value, changed = clipboard.current(limit, files=not text_only)
        if not fits_in_a_line(clipboard_message(value)):
            value = ""
        print(json.dumps(value), flush=True)
        while not changed:
            event = clipboard.next_event()
            changed = clipboard.field(event, 0, "i") == changes
        # One look covers every change that came before it.
        while clipboard.next_event(0) is not None:
            pass


def clipboard_x11_copy():
    """Puts the text on its input on the X11 clipboard, and holds it there from a process of its own
    until something else is copied, as wl-copy does."""
    data = sys.stdin.buffer.read(MAX_LINE + 1)
    try:
        data.decode("utf-8")
        clipboard = X11Clipboard()
    except (UnicodeDecodeError, OSError):
        return 1
    if len(data) > MAX_LINE or not clipboard.hold(clipboard.text_offers(data)):
        return 1
    clipboard.xlib.XFlush(clipboard.display)
    if os.fork():
        # The child has the connection to the X server now. Leaving by the usual way would close it.
        os._exit(0)
    os.setsid()
    clipboard.serve()
    return 0


def clipboard_copy_files(kind):
    """Puts on the `kind` of clipboard, x11, x11-files or wayland, the files copied on the Mac, which have
    arrived in the copy's folder, and deletes the folders of the copies before, as the desktop's user. The
    copy's name and items come as JSON on standard input. A process of its own holds the files there until
    something else is copied, as wl-copy does.

    x11-files is an X11 clipboard whose text spice-vdagent shares with the Mac: the files go without their
    paths as text, which it would put on the Mac's clipboard in their place. wl-copy offers them as a list
    only."""
    try:
        request = json.loads(sys.stdin.buffer.read(MAX_LINE + 1).decode("utf-8"))
        copy, items = request["copy"], request["items"]
    except (ValueError, KeyError, TypeError):
        return 1
    if not is_drop(copy, items):
        return 1
    folders = os.path.join(os.path.expanduser("~"), CLIPBOARD_FOLDER)
    paths = [os.path.join(folders, copy, item["name"]) for item in items]
    if not all(os.path.lexists(path) for path in paths):
        return 1
    clipboard = None
    if kind == "wayland":
        try:
            copied = subprocess.run(
                ["/usr/bin/wl-copy", "--type", "text/uri-list"], input="".join(uri + "\r\n" for uri in file_uris(paths)).encode("utf-8"),
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=2,
            )
        except (OSError, subprocess.SubprocessError):
            return 1
        if copied.returncode != 0:
            return 1
    else:
        try:
            clipboard = X11Clipboard()
        except OSError:
            return 1
        if not clipboard.hold(clipboard.file_offers(paths, with_text=kind == "x11")):
            return 1
        clipboard.xlib.XFlush(clipboard.display)
    if os.fork():
        # The child has the connection to the X server now. Leaving by the usual way would close it.
        os._exit(0)
    os.setsid()

    def remove_others():
        # Pasting files copies them, and what was pasted before has been. A newer copy may be arriving
        # already: older ones are those whose names sort before.
        try:
            names = os.listdir(folders)
        except OSError:
            return
        for name in names:
            if name < copy:
                shutil.rmtree(os.path.join(folders, name), ignore_errors=True)
    if clipboard is None:
        remove_others()
        return 0
    # A large copy takes a while to delete, and whoever pastes meanwhile doesn't wait for it.
    threading.Thread(target=remove_others, daemon=True).start()
    clipboard.serve()
    return 0


def is_plain_name(name):
    """Whether `name` names something in a drop's folder, and nothing outside it."""
    return (isinstance(name, str) and name not in ("", ".", "..") and "/" not in name and "\0" not in name
            and len(name.encode("utf-8", "surrogatepass")) <= 255)


def is_drop(drop, items):
    return (isinstance(drop, str) and DROP_NAME.match(drop) is not None and isinstance(items, list) and items
            and all(isinstance(item, dict) and is_plain_name(item.get("name")) and isinstance(item.get("folder", False), bool)
                    for item in items))


class X11DragWindow(X11Clipboard):
    """Windows that show nothing, for either end of an X11 drag (XDND).
    Runs as the desktop's user, in a process of its own."""

    BUTTON_PRESS, BUTTON_RELEASE, MOTION_NOTIFY, CLIENT_MESSAGE = 4, 5, 6, 33
    BUTTON_PRESS_MASK, BUTTON_RELEASE_MASK, POINTER_MOTION_MASK = 1 << 2, 1 << 3, 1 << 6
    XDND_VERSION = 5

    def __init__(self, events):
        super().__init__()
        ctypes = self.ctypes
        c_ulong, c_int, c_uint, c_void_p = ctypes.c_ulong, ctypes.c_int, ctypes.c_uint, ctypes.c_void_p
        x = self.xlib
        for name, result, arguments in (
            ("XDefaultScreen", c_int, [c_void_p]),
            ("XDisplayWidth", c_int, [c_void_p, c_int]),
            ("XDisplayHeight", c_int, [c_void_p, c_int]),
            ("XMatchVisualInfo", c_int, [c_void_p, c_int, c_int, c_int, c_void_p]),
            ("XCreateColormap", c_ulong, [c_void_p, c_ulong, c_void_p, c_int]),
            ("XCreateWindow", c_ulong, [c_void_p, c_ulong, c_int, c_int, c_uint, c_uint, c_uint, c_int, c_uint, c_void_p, c_ulong, c_void_p]),
            ("XMapRaised", c_int, [c_void_p, c_ulong]),
            ("XMoveResizeWindow", c_int, [c_void_p, c_ulong, c_int, c_int, c_uint, c_uint]),
            ("XGrabPointer", c_int, [c_void_p, c_ulong, c_int, c_uint, c_int, c_int, c_ulong, c_ulong, c_ulong]),
            ("XUngrabPointer", c_int, [c_void_p, c_ulong]),
            ("XQueryPointer", c_int, [
                c_void_p, c_ulong, ctypes.POINTER(c_ulong), ctypes.POINTER(c_ulong), ctypes.POINTER(c_int),
                ctypes.POINTER(c_int), ctypes.POINTER(c_int), ctypes.POINTER(c_int), ctypes.POINTER(c_uint),
            ]),
            ("XTranslateCoordinates", c_int, [
                c_void_p, c_ulong, c_ulong, c_int, c_int, ctypes.POINTER(c_int), ctypes.POINTER(c_int), ctypes.POINTER(c_ulong),
            ]),
            ("XSync", c_int, [c_void_p, c_int]),
        ):
            function = getattr(x, name)
            function.restype, function.argtypes = result, arguments
        atom = lambda name: x.XInternAtom(self.display, name.encode(), 0)
        self.aware, self.proxy, self.selection = atom("XdndAware"), atom("XdndProxy"), atom("XdndSelection")
        self.enter, self.position, self.status = atom("XdndEnter"), atom("XdndPosition"), atom("XdndStatus")
        self.leave, self.drop, self.finished = atom("XdndLeave"), atom("XdndDrop"), atom("XdndFinished")
        self.root = x.XDefaultRootWindow(self.display)
        self.windows = self.cover(events)

    def cover(self, events):
        ctypes, x, display = self.ctypes, self.xlib, self.display
        screen = x.XDefaultScreen(display)
        width, height = x.XDisplayWidth(display, screen), x.XDisplayHeight(display, screen)
        # XSetWindowAttributes, of which only these are set: the event mask and override_redirect.
        attributes = ctypes.create_string_buffer(112)
        struct.pack_into("=q", attributes, 72, events)
        struct.pack_into("=i", attributes, 88, 1)
        mask = (1 << 9) | (1 << 11)
        visual = ctypes.create_string_buffer(64)
        composited = os.environ.get("WAYLAND_DISPLAY") or x.XGetSelectionOwner(display, x.XInternAtom(display, b"_NET_WM_CM_S%d" % screen, 0))
        if composited and x.XMatchVisualInfo(display, screen, 32, 4, visual):
            # A compositor shows a window with an alpha channel as clear as its pixels are.
            depth, chosen = 32, struct.unpack_from("=Q", visual, 0)[0]
            struct.pack_into("=Q", attributes, 96, x.XCreateColormap(display, self.root, chosen, 0))
            mask |= (1 << 1) | (1 << 3) | (1 << 13)
        else:
            # Without one, a window without a background goes on showing what was on the screen.
            depth, chosen = 0, None
            mask |= 1 << 0
        return [
            x.XCreateWindow(display, self.root, left, top, w, h, 0, depth, 1, chosen, mask, attributes)
            for left, top, w, h in self.areas(width, height)
        ]

    def show(self):
        for window in self.windows:
            self.xlib.XMapRaised(self.display, window)
        self.xlib.XSync(self.display, 0)

    def window_property(self, window, name, kind, limit=8):
        """A property of 32-bit values, as a list, empty when the window has none of that kind."""
        ctypes = self.ctypes
        found, format, count, after = ctypes.c_ulong(), ctypes.c_int(), ctypes.c_ulong(), ctypes.c_ulong()
        data = ctypes.c_void_p()
        if self.xlib.XGetWindowProperty(
            self.display, window, name, 0, limit, 0, kind,
            ctypes.byref(found), ctypes.byref(format), ctypes.byref(count), ctypes.byref(after), ctypes.byref(data),
        ) != 0:
            return []
        try:
            if found.value != kind or format.value != 32 or not data.value:
                return []
            return list(struct.unpack("=%dQ" % count.value, ctypes.string_at(data.value, 8 * count.value)))
        finally:
            if data.value:
                self.xlib.XFree(data)

    def send_to(self, window, kind, values, proxy=None):
        """Sends an XDND message to a window, by way of its proxy if it has one."""
        message = self.ctypes.create_string_buffer(self.EVENT_SIZE)
        struct.pack_into("=i", message, 0, self.CLIENT_MESSAGE)
        struct.pack_into("=QQ", message, 32, window, kind)
        struct.pack_into("=i", message, 48, 32)
        struct.pack_into("=5Q", message, 56, *values)
        self.xlib.XSendEvent(self.display, proxy or window, 0, 0, message)
        self.xlib.XFlush(self.display)


class X11Drag(X11DragWindow):
    """Drags files from the Mac with XDND, which XWayland passes on to Wayland's own apps.
    The window takes the press the Mac makes as the files come onto the screen, then steps aside
    for whatever the files are dropped on."""

    # How long the window waits for the press. The Mac presses as soon as it is told that the window is
    # up: one that waits longer has gone, and would leave the screen covered.
    PRESS_TIMEOUT = 5.0
    # How long an app that the files were dropped on gets to say whether it took them, and to take them.
    STATUS_TIMEOUT = 1.0
    FINISH_TIMEOUT = 10.0

    def __init__(self, paths):
        super().__init__(self.BUTTON_PRESS_MASK | self.BUTTON_RELEASE_MASK | self.POINTER_MOTION_MASK)
        self.catcher = self.windows[0]
        self.copy = self.xlib.XInternAtom(self.display, b"XdndActionCopy", 0)
        self.data = "".join(uri + "\r\n" for uri in file_uris(paths)).encode("utf-8")
        self.target = self.target_proxy = None
        self.cancelled = False
        # Once the button is let go of, the drop is the app's to finish, and nothing calls it off.
        self.released = False
        self.received = b""
        self.show()

    def areas(self, width, height):
        return [(0, 0, width, height)]

    def next(self, timeout=None):
        """The next event, or "cancel" when the agent calls the drag off, or None if neither comes within
        `timeout` seconds."""
        deadline = None if timeout is None else time.monotonic() + timeout
        connection = self.xlib.XConnectionNumber(self.display)
        while not self.cancelled:
            if self.xlib.XPending(self.display):
                self.xlib.XNextEvent(self.display, self.event)
                return self.event.raw
            remaining = None if deadline is None else deadline - time.monotonic()
            if remaining is not None and remaining <= 0:
                return None
            readable, _, _ = select.select([connection] if self.released else [connection, 0], [], [], remaining)
            if 0 in readable:
                data = os.read(0, 4096)
                self.received += data
                # An agent that went away calls it off as well.
                self.cancelled = not data or b"cancel\n" in self.received
        return "cancel"

    def run(self):
        """Waits for the press and drags. Says how it ended: dropped, refused, nowhere (where nothing
        takes drops), cancelled, or late."""
        while True:
            event = self.next(self.PRESS_TIMEOUT)
            if event is None:
                return "late"
            if event == "cancel":
                return "cancelled"
            if self.field(event, 0, "i") == self.BUTTON_PRESS and self.field(event, 84, "I") == 1:
                break
        when = self.field(event, 56)
        x = self.xlib
        x.XSetSelectionOwner(self.display, self.selection, self.window, when)
        x.XGrabPointer(self.display, self.catcher, 0, self.BUTTON_RELEASE_MASK | self.POINTER_MOTION_MASK, 1, 1, 0, 0, when)
        # What is under the pointer takes the drop, not this window. It stays, aside: XWayland keeps the
        # pointer for the window that was pressed only while that window is there.
        x.XMoveResizeWindow(self.display, self.catcher, -1, -1, 1, 1)
        x.XFlush(self.display)
        accepted, waiting, pending = False, False, None
        place = (self.field(event, 72, "i"), self.field(event, 76, "i"), when)
        while True:
            if place is not None:
                found = self.target_at(place[0], place[1])
                if (found and found[0]) != self.target:
                    if self.target:
                        self.send(self.leave, [self.window, 0, 0, 0, 0])
                    self.target, self.target_proxy = found if found else (None, None)
                    accepted, waiting, pending = False, False, None
                    if self.target:
                        self.send(self.enter, [self.window, self.XDND_VERSION << 24, self.uri_list, 0, 0])
                if self.target:
                    if waiting:
                        pending = place
                    else:
                        self.send(self.position, [self.window, 0, (place[0] << 16) | (place[1] & 0xFFFF), place[2], self.copy])
                        waiting = True
                place = None
            event = self.next()
            if event == "cancel":
                break
            kind = self.field(event, 0, "i")
            if kind == self.MOTION_NOTIFY:
                place = (self.field(event, 72, "i"), self.field(event, 76, "i"), self.field(event, 56))
            elif kind == self.CLIENT_MESSAGE and self.field(event, 40) == self.status and self.field(event, 56) == self.target:
                accepted, waiting = bool(self.field(event, 64) & 1), False
                place, pending = pending, None
            elif kind == self.SELECTION_REQUEST:
                self.answer(event)
            elif kind == self.BUTTON_RELEASE and self.field(event, 84, "I") == 1:
                when = self.field(event, 56)
                # Xfce's desktop says no to where a drag comes in, before it has looked at the files, and
                # yes only when asked again: an app that said no is asked once more where it is let go.
                if self.target and not accepted and not waiting:
                    left, top = self.field(event, 72, "i"), self.field(event, 76, "i")
                    self.send(self.position, [self.window, 0, (left << 16) | (top & 0xFFFF), when, self.copy])
                    waiting = True
                break
        x.XUngrabPointer(self.display, when)
        x.XFlush(self.display)
        if self.cancelled:
            if self.target:
                self.send(self.leave, [self.window, 0, 0, 0, 0])
            return "cancelled"
        # The agent lets go of this helper as the Mac readies its next drop, which it does as soon as it has
        # let go of the button.
        self.released = True
        if not self.target:
            return "nowhere"
        # An app that hasn't said yet whether it takes them gets a moment to.
        deadline = time.monotonic() + self.STATUS_TIMEOUT
        while waiting and time.monotonic() < deadline:
            event = self.next(deadline - time.monotonic())
            if event is None or event == "cancel":
                break
            kind = self.field(event, 0, "i")
            if kind == self.CLIENT_MESSAGE and self.field(event, 40) == self.status and self.field(event, 56) == self.target:
                accepted, waiting = bool(self.field(event, 64) & 1), False
            elif kind == self.SELECTION_REQUEST:
                self.answer(event)
        if not accepted:
            self.send(self.leave, [self.window, 0, 0, 0, 0])
            return "refused"
        self.send(self.drop, [self.window, 0, when, 0, 0])
        # The app asks for the files' names, and says when it has them.
        deadline = time.monotonic() + self.FINISH_TIMEOUT
        while time.monotonic() < deadline:
            event = self.next(deadline - time.monotonic())
            if event is None or event == "cancel":
                break
            kind = self.field(event, 0, "i")
            if kind == self.SELECTION_REQUEST:
                self.answer(event)
            elif kind == self.CLIENT_MESSAGE and self.field(event, 40) == self.finished and self.field(event, 56) == self.target:
                break
        return "dropped"

    def target_at(self, x, y):
        """The window under the point that takes drops, and the one its messages go to, or None."""
        ctypes = self.ctypes
        window = self.root
        for _ in range(32):
            child, left, top = ctypes.c_ulong(), ctypes.c_int(), ctypes.c_int()
            if not self.xlib.XTranslateCoordinates(self.display, self.root, window, x, y, ctypes.byref(left), ctypes.byref(top), ctypes.byref(child)):
                return None
            if not child.value or child.value == self.catcher:
                return None
            window = child.value
            if self.window_property(window, self.aware, self.atom):
                proxy = self.window_property(window, self.proxy, 33)
                return window, proxy[0] if proxy else None
        return None

    def send(self, kind, values):
        self.send_to(self.target, kind, values, self.target_proxy)

    def answer(self, event):
        """Gives the files' names to the app they are dropped on."""
        ctypes = self.ctypes
        requestor, selection, target, property = (self.field(event, offset) for offset in (40, 48, 56, 64))
        property = property or target
        if selection != self.selection:
            property = 0
        elif target == self.targets:
            atoms = (ctypes.c_ulong * 2)(self.targets, self.uri_list)
            self.xlib.XChangeProperty(self.display, requestor, property, self.atom, 32, 0, atoms, 2)
        elif target == self.uri_list:
            self.xlib.XChangeProperty(self.display, requestor, property, self.uri_list, 8, 0, self.data, len(self.data))
        else:
            property = 0
        reply = ctypes.create_string_buffer(self.EVENT_SIZE)
        struct.pack_into("=i", reply, 0, self.SELECTION_NOTIFY)
        struct.pack_into("=i", reply, 16, 1)
        struct.pack_into("=QQQQQQ", reply, 24, self.display, requestor, selection, target, property, self.field(event, 72))
        self.xlib.XSendEvent(self.display, requestor, 0, 0, reply)
        self.xlib.XFlush(self.display)


class X11DragCatcher(X11DragWindow):
    """Asks what a drag brings to an edge and refuses the drop, so nothing moves in the guest."""

    BUTTON1_MASK = 1 << 8

    def __init__(self, buttons):
        """`buttons` are the mouse's input devices, open: the kernel says whether a button is held."""
        super().__init__(0)
        self.buttons = buttons
        self.type_list = self.xlib.XInternAtom(self.display, b"XdndTypeList", 0)
        # A source can look as soon as a strip is up.
        version = self.ctypes.c_ulong(self.XDND_VERSION)
        for strip in self.windows:
            self.xlib.XChangeProperty(self.display, strip, self.aware, self.atom, 32, 0, self.ctypes.byref(version), 1)
        self.show()
        if not all(self.window_property(strip, self.aware, self.atom) for strip in self.windows):
            raise OSError("The desktop couldn't put up the strips to catch the drag.")

    def areas(self, width, height):
        return [(0, 0, width, 2), (0, height - 2, width, 2), (0, 0, 2, height), (width - 2, 0, 2, height)]

    def button_down(self):
        # XWayland doesn't see the button held in a Wayland app's drag: the kernel does. X is asked
        # only when no mouse could be opened.
        if self.buttons:
            return any(self.held(device) for device in self.buttons)
        ctypes = self.ctypes
        root, child, mask = ctypes.c_ulong(), ctypes.c_ulong(), ctypes.c_uint()
        root_x, root_y, x, y = ctypes.c_int(), ctypes.c_int(), ctypes.c_int(), ctypes.c_int()
        self.xlib.XQueryPointer(
            self.display, self.root, ctypes.byref(root), ctypes.byref(child),
            ctypes.byref(root_x), ctypes.byref(root_y), ctypes.byref(x), ctypes.byref(y), ctypes.byref(mask),
        )
        return mask.value & self.BUTTON1_MASK

    @staticmethod
    def held(device):
        state = bytearray(96)
        try:
            fcntl.ioctl(device, EVIOCGKEY, state)
        except OSError:
            return False
        return any(state[button // 8] >> button % 8 & 1 for button in POINTER_BUTTONS)

    def offers_files(self, event):
        # XdndEnter has room for three types. A source with more puts the list on its window.
        if self.uri_list in struct.unpack_from("=3Q", event, 72):
            return True
        if self.field(event, 64) & 1:
            return self.uri_list in self.window_property(self.field(event, 56), self.type_list, self.atom, limit=MAX_LINE // 8)
        return False

    def run(self):
        """Says the paths once, as a line of JSON. Ending without a line says no files came."""
        source = None
        requested = reported = False
        # The source holds the pointer grab and gets the release. Ask X once every 100 ms while
        # the strips are up, even when a stream of positions keeps the event queue full.
        check = 0
        while True:
            remaining = check - time.monotonic()
            event = self.next_event(remaining) if remaining > 0 else None
            if event is None:
                if not self.button_down():
                    return
                check = time.monotonic() + 0.1
                continue
            kind = self.field(event, 0, "i")
            if kind == self.SELECTION_NOTIFY and requested and not reported:
                if (self.field(event, 32) != self.window or self.field(event, 40) != self.selection
                        or self.field(event, 48) != self.uri_list or self.field(event, 56) != self.property):
                    continue
                paths = file_paths(self.take_property(MAX_LINE) or b"")
                if paths:
                    line = json.dumps(paths, separators=(",", ":"))
                    if len(line) < MAX_LINE:
                        print(line, flush=True)
                reported = True
                continue
            if kind != self.CLIENT_MESSAGE or self.field(event, 48, "i") != 32:
                continue
            strip = self.field(event, 32)
            if strip not in self.windows:
                continue
            message, sender = self.field(event, 40), self.field(event, 56)
            if message == self.enter and not requested:
                source = sender if self.offers_files(event) else None
            elif message == self.position:
                if sender == source and not requested:
                    when = self.field(event, 80, "I")
                    self.xlib.XConvertSelection(self.display, self.selection, self.uri_list, self.property, self.window, when)
                    requested = True
                self.send_to(sender, self.status, [strip, 0, 0, 0, 0])
            elif message == self.drop:
                self.send_to(sender, self.finished, [strip, 0, 0, 0, 0])


def catch_x11(buttons):
    """Catches a drag out of the guest as the desktop's user."""
    if not end_with_parent():
        return 1
    # Take the strips down even if the X server stops answering.
    signal.alarm(60)
    try:
        catcher = X11DragCatcher(buttons)
    except OSError as problem:
        print("error " + (str(problem) or type(problem).__name__).replace("\n", " ")[:500], flush=True)
        return 1
    print("ready", flush=True)
    catcher.run()
    return 0


def desktop_folder():
    """The desktop's own folder, as the user's desktop names it."""
    home = os.path.expanduser("~")
    try:
        named = subprocess.run(
            ["xdg-user-dir", "DESKTOP"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=2,
        ).stdout.decode("utf-8", "replace").strip()
    except (OSError, subprocess.SubprocessError):
        named = ""
    # Without a desktop folder of its own, it names the home folder.
    return named if named and os.path.normpath(named) != os.path.normpath(home) else os.path.join(home, "Desktop")


def put_on_desktop(paths):
    """Moves dropped files onto the desktop, under names nothing there has yet."""
    desktop = desktop_folder()
    os.makedirs(desktop, exist_ok=True)
    for path in paths:
        name = os.path.basename(path)
        stem, extension = (name, "") if os.path.isdir(path) else os.path.splitext(name)
        place, number = os.path.join(desktop, name), 2
        while os.path.lexists(place):
            place, number = os.path.join(desktop, "%s (%d)%s" % (stem, number, extension)), number + 1
        os.rename(path, place)


def drop_x11(drop):
    """Readies a drag of files from the Mac, and drags them, as the desktop's user. The items come as a
    line of JSON on standard input, and "cancel" calls the drag off. Says "ready" once the window is up,
    "error" and why when it can't be, and "cancelled" once a drag that was called off is."""
    if not end_with_parent():
        return 1
    line = b""
    while not line.endswith(b"\n"):
        data = os.read(0, 64 * 1024)
        if not data or len(line) > MAX_LINE:
            return 1
        line += data
    first, _, rest = line.partition(b"\n")
    folders = os.path.join(os.path.expanduser("~"), DROP_FOLDER)
    folder = os.path.join(folders, drop)
    try:
        items = json.loads(first.decode("utf-8"))
        if not is_drop(drop, items):
            raise ValueError("That isn't a drop of files.")
        os.makedirs(folders, exist_ok=True)
        for name in os.listdir(folders):
            old = os.path.join(folders, name)
            if time.time() - os.lstat(old).st_mtime > DROP_KEPT_FOR:
                shutil.rmtree(old, ignore_errors=True)
        os.mkdir(folder)
        paths = []
        for item in items:
            # Stand-ins, which the files that arrive take the place of.
            path = os.path.join(folder, item["name"])
            if item.get("folder"):
                os.mkdir(path)
            else:
                open(path, "x").close()
            paths.append(path)
        drag = X11Drag(paths)
        drag.received = rest
        drag.cancelled = b"cancel\n" in rest
    except (ValueError, OSError) as problem:
        shutil.rmtree(folder, ignore_errors=True)
        print("error " + (str(problem) or type(problem).__name__).replace("\n", " ")[:500], flush=True)
        return 1
    print("ready", flush=True)
    ending = drag.run()
    if ending == "nowhere":
        # Native Wayland apps that XWayland doesn't pass the drag on to, for one: nothing there took
        # them, and they are kept where they can be found.
        try:
            put_on_desktop(paths)
        except OSError:
            pass
    if ending != "dropped":
        shutil.rmtree(folder, ignore_errors=True)
    if ending == "cancelled":
        print("cancelled", flush=True)
    return 0


# What a request returns that is answered later, by what it waits for.
LATER = object()


class Agent:
    """Serves the app, one connection at a time."""

    def __init__(self, listener, system, is_the_app, jobs=None, shares_clipboard=(False, False), beside_spice=False, drags=False):
        self.listener = listener
        # Where jobs are taken, if this agent takes any.
        self.jobs = jobs
        self.system = system
        # Tells whether a connection comes from the app, from the address it comes from.
        self.is_the_app = is_the_app
        self.selector = selectors.DefaultSelector()
        self.connection = None
        self.received = b""
        # The interfaces as the app was last told.
        self.reported = None
        self.notices = open_address_notices()
        self.poll_interval = POLL_INTERVAL if self.notices else POLL_INTERVAL_WITHOUT_NOTICE
        self.next_look = time.monotonic() + self.poll_interval
        # The setup script's state as the app was last told, and when to look at it again.
        self.setup_reported = None
        self.next_setup_look = time.monotonic()
        self.clipboard = SessionClipboard(self, *shares_clipboard, beside_spice) if any(shares_clipboard) else None
        # The files arrive by a job.
        self.drops = FileDrops(self) if drags and jobs else None
        self.requests = {
            "set-clock": self.set_clock,
            "mount-shared-folders": self.mount_shared_folders,
            "shut-down": self.shut_down,
            "display-size": self.display_size,
            "clipboard": self.copy_text,
            "clipboard-files": self.copy_files,
        }
        if self.drops:
            self.requests.update({"drop-files": self.drops.ready, "cancel-drop": self.drops.cancel, "catch-drag": self.drops.catch})

    def run(self):
        self.selector.register(self.listener, selectors.EVENT_READ, self.accept)
        if self.jobs:
            self.selector.register(self.jobs, selectors.EVENT_READ, self.accept_job)
        if self.notices:
            self.selector.register(self.notices, selectors.EVENT_READ, self.addresses_may_have_changed)
        while True:
            # Without the app there is nobody to tell, and nothing to look for.
            next_look = min(self.next_look, self.next_setup_look)
            if self.clipboard:
                next_look = min(next_look, self.clipboard.next_look)
            timeout = max(0.0, next_look - time.monotonic()) if self.connection else None
            for key, _ in self.selector.select(timeout):
                key.data(key.fileobj)
            if self.connection and time.monotonic() >= self.next_look:
                self.report_addresses()
            if self.connection and time.monotonic() >= self.next_setup_look:
                self.report_setup()
            if self.connection and self.clipboard and time.monotonic() >= self.clipboard.next_look:
                self.clipboard.look()

    # Connections

    def accept(self, listener):
        try:
            connection, peer = listener.accept()
        except OSError:
            return
        if not self.is_the_app(peer):
            # Something in this system, not the Mac. It has no business here.
            connection.close()
            return
        # The app connects anew after the machine was suspended, when it can no longer use the
        # connection it had. The newest connection is the one that counts.
        self.hang_up()
        connection.settimeout(SEND_TIMEOUT)
        self.connection = connection
        self.selector.register(connection, selectors.EVENT_READ, self.receive)
        self.send({
            "type": "hello",
            "protocol": PROTOCOL_VERSION,
            "agent": AGENT_VERSION,
            "system": self.system.describe(),
            "hostName": self.system.host_name(),
            "features": (FEATURES if self.jobs else []) + (["clipboard"] if self.clipboard else [])
            # The files arrive by a job.
            + (["clipboard-files"] if self.clipboard and self.jobs else []) + (["file-drop", "file-drag-out"] if self.drops else []),
        })
        self.report_addresses(always=True)
        self.report_setup(always=True)

    def accept_job(self, listener):
        try:
            connection, peer = listener.accept()
        except OSError:
            return
        if not self.is_the_app(peer):
            connection.close()
            return
        # A job takes as long as it takes. It has a thread of its own, and the app is served meanwhile.
        threading.Thread(target=Job(connection, self.system).run, daemon=True).start()

    def hang_up(self):
        if self.clipboard:
            self.clipboard.close()
        if self.connection is None:
            return
        try:
            self.selector.unregister(self.connection)
        except (KeyError, ValueError):
            pass
        self.connection.close()
        self.connection = None
        if self.drops and self.drops.drop is None:
            self.drops.end()
        self.received = b""
        self.reported = None
        self.setup_reported = None

    def send(self, message):
        if self.connection is None:
            return
        try:
            self.connection.sendall(json.dumps(message, separators=(",", ":")).encode("utf-8") + b"\n")
        except OSError:
            self.hang_up()

    def receive(self, connection):
        if connection is not self.connection:
            # A connection that was dropped a moment ago, in the same round of events.
            return
        try:
            data = connection.recv(64 * 1024)
        except (BlockingIOError, InterruptedError, socket.timeout):
            return
        except OSError:
            data = b""
        if not data:
            self.hang_up()
            return
        self.received += data
        while self.connection is connection:
            line, line_break, rest = self.received.partition(b"\n")
            if not line_break:
                break
            self.received = rest
            if line.strip():
                self.handle(line)
        if self.connection is connection and len(self.received) > MAX_LINE:
            # Whatever this is, it isn't the app.
            self.hang_up()

    # Messages

    def handle(self, line):
        try:
            message = json.loads(line.decode("utf-8"))
        except ValueError:
            return
        if not isinstance(message, dict):
            return
        kind = message.get("type")
        identifier = message.get("id")
        if kind == "hello":
            return
        error = None
        request = self.requests.get(kind) if isinstance(kind, str) else None
        if request is None:
            error = "This agent (%s) doesn't know what “%s” is." % (AGENT_VERSION, str(kind)[:64])
        else:
            try:
                if request(message) is LATER:
                    return
            except AgentError as problem:
                error = str(problem)
            except KeyError as missing:
                error = "The request has no %s." % missing
            except OSError as problem:
                error = problem.strerror or str(problem)
            except Exception as problem:
                # Whatever went wrong with one request, the next one deserves an agent that is still there.
                error = str(problem) or type(problem).__name__
        # Only what asks for an answer gets one.
        if isinstance(identifier, int) and not isinstance(identifier, bool):
            result = {"type": "result", "id": identifier, "ok": error is None}
            if error is not None:
                result["error"] = error
            self.send(result)

    def copy_text(self, message):
        text = message.get("text")
        if self.clipboard and isinstance(text, str) and len(text.encode("utf-8")) <= MAX_LINE:
            self.clipboard.put(text)

    def copy_files(self, message):
        copy, items = message.get("copy"), message.get("items")
        # Nothing but what is in a copy's folder.
        if self.clipboard and self.jobs and is_drop(copy, items):
            self.clipboard.put_files(copy, items)

    def set_clock(self, message):
        nanoseconds = message["nanoseconds"]
        if not isinstance(nanoseconds, int) or isinstance(nanoseconds, bool) or nanoseconds <= 0:
            raise AgentError("The time has to be a number of nanoseconds since 1970.")
        self.system.set_clock(nanoseconds)

    def mount_shared_folders(self, message):
        tag = message["tag"]
        mount_point = message["mountPoint"]
        if not isinstance(tag, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,35}", tag):
            raise AgentError("That isn't the name of a shared folder device.")
        if not isinstance(mount_point, str) or not re.fullmatch(r"/[^\x00-\x1f\x7f]{1,255}", mount_point):
            raise AgentError("That isn't a place to mount the shared folders.")
        # Shared folders belong where things get mounted, and nowhere they could cover up the system.
        mount_point = os.path.normpath(mount_point)
        if not mount_point.startswith(MOUNT_ROOTS):
            raise AgentError("Shared folders are only mounted under /mnt or /media.")
        folders = message.get("folders")
        if folders is None:
            self.system.mount_shared_folders(tag, mount_point)
            return
        # On QEMU each folder is a device of its own, which the app names, with the name it has here.
        if not isinstance(folders, list) or len(folders) > 64:
            raise AgentError("That isn't a list of shared folders.")
        for folder in folders:
            if not isinstance(folder, dict):
                raise AgentError("That isn't a shared folder.")
            if not isinstance(folder.get("tag"), str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,30}", folder["tag"]):
                raise AgentError("That isn't the name of a shared folder device.")
            name = folder.get("name")
            if not isinstance(name, str) or name in (".", "..") or not re.fullmatch(r"[^/\x00-\x1f\x7f]{1,255}", name):
                raise AgentError("That isn't the name of a shared folder.")
            if not isinstance(folder.get("readOnly"), bool):
                raise AgentError("A shared folder says whether it is read-only.")
        self.system.mount_folder_devices(folders, mount_point)

    def shut_down(self, message):
        self.system.shut_down()

    def display_size(self, message):
        width, height, scale = message["width"], message["height"], message["scale"]
        sizes = (width, height)
        if not all(isinstance(size, int) and not isinstance(size, bool) and 320 <= size <= 16384 for size in sizes):
            raise AgentError("That isn't the size of a display.")
        if not isinstance(scale, (int, float)) or isinstance(scale, bool) or not 1 <= scale <= 4:
            raise AgentError("That isn't the scale of a display.")
        # It may take Hyprland a moment, and the app is served meanwhile.
        threading.Thread(target=self.system.fit_display, args=(width, height, float(scale)), daemon=True).start()

    # Addresses

    def addresses_may_have_changed(self, notices):
        try:
            while notices.recv(64 * 1024):
                pass
        except OSError:
            pass
        # One change seldom comes alone. Look once they have settled.
        self.next_look = time.monotonic() + SETTLE_TIME

    def report_addresses(self, always=False):
        self.next_look = time.monotonic() + self.poll_interval
        interfaces = self.system.interfaces()
        if always or interfaces != self.reported:
            self.send({"type": "addresses", "interfaces": interfaces})
            self.reported = interfaces


    # Setup

    def report_setup(self, always=False):
        status = self.system.setup_status()
        if status is None:
            interval = SETUP_POLL_INTERVAL_WITHOUT_ONE
        elif status["state"] in ("pending", "running"):
            interval = SETUP_POLL_INTERVAL
        else:
            interval = SETUP_POLL_INTERVAL_AT_REST
        self.next_setup_look = time.monotonic() + interval
        # A system without a setup script has nothing to say about one.
        if status is not None and (always or status != self.setup_reported):
            self.send(dict(status, type="setup"))
            # A message that didn't get through has hung the line up, and told nobody anything.
            self.setup_reported = status if self.connection else None


class Job:
    """One job for whoever drives this machine from the Mac, on a connection and in a thread of its own.

    The job arrives as one line of JSON and is answered with one: yes, or no and why. After a yes
    the connection carries frames, the last of which says how the job ended. The app hangs up to
    call a job off.
    """

    def __init__(self, connection, system):
        self.connection = connection
        self.system = system
        # Frames are sent whole, also when two threads have something to send.
        self.sending = threading.Lock()

    def run(self):
        try:
            self.connection.settimeout(JOB_REQUEST_TIMEOUT)
            request = self.read_request()
            self.connection.settimeout(None)
            if request is not None:
                self.carry_out(request)
        except OSError:
            # The app has hung up.
            pass
        except Exception as problem:
            log("A job went wrong: %s" % (str(problem) or type(problem).__name__))
        finally:
            self.hang_up()

    def hang_up(self):
        """Ends the connection without cutting off what is still on its way.

        The agent says it has no more to send, and then listens until the app has hung up too.
        Closed at once, with something of the app's still unread, the line could be torn down
        before the app has read how the job ended.
        """
        try:
            self.connection.shutdown(socket.SHUT_WR)
            self.connection.settimeout(HANG_UP_TIMEOUT)
            while self.connection.recv(64 * 1024):
                pass
        except OSError:
            pass
        self.connection.close()

    # The connection

    def read_request(self):
        line = bytearray()
        while True:
            byte = self.connection.recv(1)
            if not byte or len(line) >= MAX_LINE:
                return None
            if byte == b"\n":
                break
            line += byte
        try:
            request = json.loads(line.decode("utf-8"))
        except ValueError:
            request = None
        if not isinstance(request, dict):
            self.answer("That isn't a job.")
            return None
        return request

    def answer(self, error=None):
        answer = {"ok": error is None}
        if error is not None:
            answer["error"] = error
        self.connection.sendall(json.dumps(answer, separators=(",", ":")).encode("utf-8") + b"\n")

    def send_frame(self, kind, payload=b""):
        """Sends what may be long as frames, as many as it takes and at least one."""
        rest = memoryview(payload)
        with self.sending:
            while True:
                piece, rest = rest[:MAX_FRAME], rest[MAX_FRAME:]
                self.connection.sendall(struct.pack(">BI", kind, len(piece)) + piece)
                if not rest:
                    break

    def read_frame(self):
        """The next frame's kind and bytes, or None when the app has hung up."""
        header = self.read_exactly(5)
        if header is None:
            return None
        kind, length = struct.unpack(">BI", header)
        if length > MAX_ACCEPTED_FRAME:
            return None
        payload = self.read_exactly(length) if length else b""
        return None if payload is None else (kind, payload)

    def read_exactly(self, count):
        data = bytearray()
        while len(data) < count:
            piece = self.connection.recv(count - len(data))
            if not piece:
                return None
            data += piece
        return bytes(data)

    def end(self, **how):
        self.send_frame(FRAME_END, json.dumps(how, separators=(",", ":")).encode("utf-8"))

    # Jobs

    def carry_out(self, request):
        kind = request.get("type")
        if sys.version_info < (3, 9):
            # What starts a process as another user came with that version.
            self.answer("This takes Python 3.9 or newer in the guest, which has %d.%d." % sys.version_info[:2])
            return
        if kind == "exec":
            self.run_command(request)
            return
        work = {
            "keys": lambda: self.system.keys(request),
            "tree": lambda: self.system.accessibility(request),
            "element": lambda: self.system.accessibility(request),
        }.get(kind if isinstance(kind, str) else None)
        if work is None:
            self.answer("This agent (%s) doesn't know what “%s” is." % (AGENT_VERSION, str(kind)[:64]))
            return
        # The yes comes at once: the app doesn't wait long for it, and some of this takes its time.
        # What goes wrong from here on is how the job ends.
        self.answer()
        try:
            output = work()
        except AgentError as problem:
            self.end(error=str(problem))
            return
        except OSError as problem:
            self.end(error=problem.strerror or str(problem))
            return
        if output:
            self.send_frame(FRAME_OUTPUT, output)
        self.end(status=0)

    def run_command(self, request):
        """Runs a command as an account of this system. What it prints goes to the app as it comes,
        what the app sends is its input, and how it exits ends the job."""
        try:
            arguments = request.get("arguments")
            if (not isinstance(arguments, list) or not arguments or not arguments[0]
                    or not all(isinstance(argument, str) and "\0" not in argument for argument in arguments)):
                raise AgentError("The request has no command.")
            account = self.system.account(request.get("user"))
            environment = self.system.environment(account)
            added = request.get("environment") or {}
            if not isinstance(added, dict) or not all(
                isinstance(name, str) and isinstance(value, str) and name and "=" not in name and "\0" not in name + value
                for name, value in added.items()
            ):
                raise AgentError("The command's environment has to be names and values.")
            environment.update(added)
            directory = request.get("directory") or account.pw_dir
            if not isinstance(directory, str) or "\0" in directory:
                raise AgentError("That isn't a folder to run the command in.")
        except AgentError as problem:
            self.answer(str(problem))
            return
        self.answer()
        try:
            process = subprocess.Popen(
                arguments, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=directory,
                env=environment, start_new_session=True, **self.system.identity(account),
            )
        except OSError as problem:
            # 127 and 126 are what a shell says for a command that isn't there, and one it can't run.
            missing = isinstance(problem, FileNotFoundError)
            what = problem.filename if isinstance(problem.filename, str) else arguments[0]
            self.end(error="%s: %s" % (what, problem.strerror or problem), status=127 if missing and what != directory else 126)
            return

        finished = threading.Event()
        # Writing to this tells the watcher that the command is over, at once.
        stop_reader, stop_writer = os.pipe()
        printers = [
            threading.Thread(target=self.pass_on, args=(process.stdout, FRAME_OUTPUT, finished), daemon=True),
            threading.Thread(target=self.pass_on, args=(process.stderr, FRAME_ERROR, finished), daemon=True),
        ]
        for thread in printers:
            thread.start()
        threading.Thread(target=self.feed, args=(process,), daemon=True).start()
        watcher = threading.Thread(target=self.watch, args=(process, stop_reader), daemon=True)
        watcher.start()
        status = process.wait()
        finished.set()
        # What the command printed last is still on its way. Only an idle pipe times out, never a
        # thread waiting for the app to take a frame, and the end follows all of those frames.
        for thread in printers:
            thread.join()
        os.write(stop_writer, b"x")
        watcher.join()
        os.close(stop_reader)
        os.close(stop_writer)
        if status < 0:
            self.end(signal=-status)
        else:
            self.end(status=status)

    def pass_on(self, stream, kind, finished):
        """Sends what a command prints to the app as it comes."""
        try:
            waiting = select.poll()
            waiting.register(stream, select.POLLIN)
            idle_since = None
            while True:
                if not waiting.poll(250):
                    if finished.is_set():
                        now = time.monotonic()
                        if idle_since is None:
                            idle_since = now
                        elif now - idle_since >= OUTPUT_GRACE:
                            break
                    continue
                data = stream.read1(MAX_FRAME)
                if not data:
                    break
                self.send_frame(kind, data)
                idle_since = None
        except (OSError, ValueError):
            pass
        finally:
            stream.close()

    def feed(self, process):
        """Gives the command what the app sends as its input."""
        try:
            while True:
                frame = self.read_frame()
                if frame is None:
                    break
                kind, payload = frame
                if kind != FRAME_INPUT:
                    continue
                try:
                    if payload:
                        process.stdin.write(payload)
                        process.stdin.flush()
                    else:
                        # An empty frame is the end of the input.
                        process.stdin.close()
                except (OSError, ValueError):
                    # A command that has stopped reading, or has ended.
                    pass
        except OSError:
            pass

    def watch(self, process, stop_reader):
        """Calls the command off when the app hangs up: whoever wanted it is gone.

        This doesn't go by what the app sends, which may be waiting behind input the command isn't
        reading. It goes by the line itself.
        """
        hung_up = getattr(select, "POLLRDHUP", 0) | select.POLLHUP | select.POLLERR | select.POLLNVAL
        watcher = select.poll()
        try:
            watcher.register(self.connection, getattr(select, "POLLRDHUP", 0))
            watcher.register(stop_reader, select.POLLIN)
            while True:
                events = dict(watcher.poll())
                if stop_reader in events:
                    return
                if any(event & hung_up for event in events.values()):
                    break
        except (OSError, ValueError):
            pass
        try:
            os.killpg(process.pid, signal.SIGTERM)
            # The parent may take TERM while a child ignores it. Give the whole group this long to
            # end, even when its head has already exited.
            deadline = time.monotonic() + KILL_GRACE
            while time.monotonic() < deadline:
                os.killpg(process.pid, 0)
                time.sleep(0.05)
            os.killpg(process.pid, signal.SIGKILL)
        except OSError:
            pass


# The serial line

class SerialLine:
    """The connections that share the serial line of a machine on QEMU, which has no socket device.

    The app opens a connection to a port, as it would over a socket device, and both ends pass the
    bytes in frames that say which connection they belong to: a byte for the frame's kind, four for
    the connection and four for the length of what follows, most significant first, and then that
    many bytes (ChannelFrame, in Sources/GuestChannel). Each connection is handed to whoever listens
    on its port as one end of a socket pair, so that it serves it as it serves one from the socket
    device. The line itself has a thread that reads it, and each connection one that sends.
    """

    HELLO, OPEN, ACCEPT, REFUSE, DATA, END, CLOSE = range(7)
    HELLO_WORDS = b"swiftvm-agent-channel"
    MAX_PAYLOAD = 64 * 1024

    def __init__(self, open_line):
        # Returns the line as a file descriptor, waiting for as long as it takes.
        self.open_line = open_line
        self.descriptor = None
        self.listeners = {}
        self.connections = {}
        self.lock = threading.Lock()
        self.write_lock = threading.Lock()

    def listen(self, port):
        listener = SerialListener()
        self.listeners[port] = listener
        return listener

    def start(self):
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while True:
            try:
                descriptor = self.open_line()
                with self.write_lock:
                    self.descriptor = descriptor
                self.drop_everything()
                self.send(self.HELLO, 0, self.HELLO_WORDS)
                self.read_frames()
            except OSError as problem:
                log("The serial line to the Mac: %s" % (problem.strerror or problem))
            self.drop_everything()
            with self.write_lock:
                if self.descriptor is not None:
                    try:
                        os.close(self.descriptor)
                    except OSError:
                        pass
                    self.descriptor = None
            time.sleep(2)

    def read_exactly(self, count):
        data = b""
        while len(data) < count:
            chunk = os.read(self.descriptor, count - len(data))
            if not chunk:
                raise OSError("the Mac has closed its end")
            data += chunk
        return data

    def read_frames(self):
        while True:
            kind, connection, length = struct.unpack(">BII", self.read_exactly(9))
            if kind > self.CLOSE or length > self.MAX_PAYLOAD:
                raise OSError("what came on the line isn't frames")
            self.handle(kind, connection, self.read_exactly(length) if length else b"")

    def handle(self, kind, connection, payload):
        if kind == self.HELLO:
            # The app has opened its end anew: whatever was open before is gone.
            self.drop_everything()
            self.send(self.HELLO, 0, self.HELLO_WORDS)
        elif kind == self.OPEN:
            listener = self.listeners.get(struct.unpack(">I", payload)[0]) if len(payload) == 4 else None
            if listener is None:
                self.send(self.REFUSE, connection)
                return
            ours, theirs = socket.socketpair()
            link = SerialConnection(self, connection, ours)
            with self.lock:
                self.connections[connection] = link
            self.send(self.ACCEPT, connection)
            link.start()
            listener.put(theirs)
        else:
            with self.lock:
                link = self.connections.get(connection)
                if kind == self.CLOSE:
                    self.connections.pop(connection, None)
            if link is None:
                return
            # Never waits: what the side here hasn't read yet waits in the connection's queue, so that
            # one connection that is slow to read holds up none of the others, nor the line.
            if kind == self.DATA:
                link.receive(payload)
            elif kind == self.END:
                link.receive(None)
            elif kind == self.CLOSE:
                link.close()

    def forget(self, link, tell=True):
        with self.lock:
            if self.connections.get(link.number) is link:
                del self.connections[link.number]
            else:
                tell = False
        link.close()
        if tell:
            self.send(self.CLOSE, link.number)

    def drop_everything(self):
        with self.lock:
            dropped = list(self.connections.values())
            self.connections.clear()
        for link in dropped:
            link.close()

    def send(self, kind, connection, payload=b""):
        frame = struct.pack(">BII", kind, connection, len(payload)) + payload
        with self.write_lock:
            if self.descriptor is None:
                return
            view = memoryview(frame)
            try:
                while view:
                    view = view[os.write(self.descriptor, view):]
            except OSError:
                # The reader finds out too, and opens the line anew.
                pass


class SerialConnection:
    """One connection on the serial line: the side here is one end of a socket pair. A thread passes
    on what the side here writes, and another writes what came from the Mac, from a queue, so that
    neither ever holds up the line."""

    # What may wait for the side here to read it. A program that reads nothing of what keeps coming
    # loses the connection rather than the agent its memory.
    MAX_QUEUED = 32 * 1024 * 1024

    def __init__(self, line, number, ours):
        self.line = line
        self.number = number
        self.socket = ours
        self.queue = []
        self.queued = 0
        self.closed = False
        self.condition = threading.Condition()

    def start(self):
        threading.Thread(target=self.pass_on, daemon=True).start()
        threading.Thread(target=self.write_out, daemon=True).start()

    def receive(self, data):
        """Queues what came from the Mac: bytes, or None for the end of what it sends."""
        with self.condition:
            if self.closed:
                return
            self.queue.append(data)
            self.queued += len(data or b"")
            overflowing = self.queued > self.MAX_QUEUED
            self.condition.notify()
        if overflowing:
            self.line.forget(self)

    def write_out(self):
        while True:
            with self.condition:
                while not self.queue and not self.closed:
                    self.condition.wait()
                if self.closed:
                    return
                data = self.queue.pop(0)
                self.queued -= len(data or b"")
            try:
                if data is None:
                    self.socket.shutdown(socket.SHUT_WR)
                else:
                    self.socket.sendall(data)
            except OSError:
                # The side here is gone: so is the connection.
                self.line.forget(self)
                return

    def pass_on(self):
        """Sends what the side here writes, until it has no more."""
        while True:
            try:
                data = self.socket.recv(SerialLine.MAX_PAYLOAD)
            except OSError:
                data = None
            with self.line.lock:
                if self.line.connections.get(self.number) is not self:
                    return
            if data:
                self.line.send(SerialLine.DATA, self.number, data)
            elif data == b"":
                # It has no more to send, and may still read.
                self.line.send(SerialLine.END, self.number)
                return
            else:
                self.line.forget(self)
                return

    def close(self):
        with self.condition:
            if self.closed:
                return
            self.closed = True
            self.queue = []
            self.condition.notify()
        # Shut down before closing: a thread waiting on the socket wakes up, and the side here hears
        # that the connection is gone.
        try:
            self.socket.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.socket.close()
        except OSError:
            pass


class SerialListener:
    """Stands in for a listening socket, for the connections on one port of the serial line."""

    def __init__(self):
        self.ready, self.signal = socket.socketpair()
        self.waiting = []
        self.lock = threading.Lock()

    def put(self, connection):
        with self.lock:
            self.waiting.append(connection)
        self.signal.send(b"x")

    def fileno(self):
        return self.ready.fileno()

    def accept(self):
        self.ready.recv(1)
        with self.lock:
            if not self.waiting:
                raise BlockingIOError()
            return self.waiting.pop(0), ("serial", 0)


def relay_to_local_port(listener, port):
    """Connects each connection on `listener` to `port` here: the SSH server, for the Mac's
    `swiftvm ssh --vsock`, which on QEMU has no socket device to reach it through."""
    def relay(source, destination):
        try:
            while True:
                data = source.recv(64 * 1024)
                if not data:
                    break
                destination.sendall(data)
        except OSError:
            pass
        for end, how in ((destination, socket.SHUT_WR), (source, socket.SHUT_RD)):
            try:
                end.shutdown(how)
            except OSError:
                pass

    def serve(connection):
        try:
            local = socket.create_connection(("127.0.0.1", port), timeout=10)
        except OSError:
            connection.close()
            return
        local.settimeout(None)
        other = threading.Thread(target=relay, args=(local, connection), daemon=True)
        other.start()
        relay(connection, local)
        other.join()
        connection.close()
        local.close()

    while True:
        select.select([listener], [], [])
        try:
            connection, _ = listener.accept()
        except OSError:
            continue
        threading.Thread(target=serve, args=(connection,), daemon=True).start()


def has_socket_device():
    """Whether the machine has a virtio socket device: those on Apple's virtualization do, those on
    QEMU have the serial line instead."""
    for path in glob.glob("/sys/bus/virtio/devices/*/device"):
        try:
            with open(path, encoding="ascii") as file:
                if file.read().strip() == VIRTIO_SOCKET_DEVICE:
                    return True
        except OSError:
            pass
    return False


def open_serial_line(path):
    """Opens the serial line, waiting for as long as it takes for it to be there."""
    def opener():
        problem = None
        while True:
            try:
                return os.open(path, os.O_RDWR | os.O_NOCTTY)
            except OSError as error:
                if str(error) != problem:
                    problem = str(error)
                    log("Can't open %s (%s). Trying again until it works." % (path, problem))
                time.sleep(2)
    return opener


def connect_to_unix_socket(path):
    """A pretended serial line: the other end of a Unix socket, for trying the line without QEMU."""
    def opener():
        while True:
            try:
                line = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                line.connect(path)
                return line.detach()
            except OSError:
                time.sleep(0.2)
    return opener


def listen_on_socket_device(port):
    """Listens for the app. Waits for as long as it takes for the socket device to be there."""
    problem = None
    while True:
        try:
            listener = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
            try:
                listener.bind((socket.VMADDR_CID_ANY, port))
                listener.listen(4)
            except OSError:
                listener.close()
                raise
            return listener
        except (AttributeError, OSError) as error:
            if str(error) != problem:
                problem = str(error)
                log("Can't listen on port %d of the socket device (%s). Trying again until it works." % (port, problem))
            time.sleep(2)


def listen_on_unix_socket(path):
    try:
        os.unlink(path)
    except OSError:
        pass
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(path)
    listener.listen(4)
    return listener


def main(arguments):
    if not arguments and not has_socket_device():
        # Only the app is at the other end of the line.
        line = SerialLine(open_serial_line(SERIAL_LINE))
        tools = clipboard_tools()
        agent = Agent(
            line.listen(PORT), System(), lambda peer: True, line.listen(JOB_PORT), shares_clipboard=tools, drags=tools[1],
        )
        threading.Thread(target=relay_to_local_port, args=(line.listen(SSH_PORT), SSH_PORT), daemon=True).start()
        line.start()
        log("SwiftVM guest agent %s, listening on ports %d and %d of the serial line." % (AGENT_VERSION, PORT, JOB_PORT))
    elif not arguments:
        listener = listen_on_socket_device(PORT)
        jobs = listen_on_socket_device(JOB_PORT)
        # Only the Mac may give orders, not a program in this system that connects to the same port.
        tools = clipboard_tools()
        agent = Agent(
            listener, System(), lambda peer: peer[0] == socket.VMADDR_CID_HOST, jobs,
            shares_clipboard=tools, beside_spice=True, drags=tools[1],
        )
        log("SwiftVM guest agent %s, listening on ports %d and %d of the socket device." % (AGENT_VERSION, PORT, JOB_PORT))
    elif len(arguments) == 2 and arguments[0] == "--pretend-on-line":
        # The serial line, pretended: the other end of a Unix socket, and a system that only says.
        line = SerialLine(connect_to_unix_socket(arguments[1]))
        agent = Agent(line.listen(PORT), PretendSystem(), lambda peer: True, line.listen(JOB_PORT))
        line.start()
        log("SwiftVM guest agent %s, pretending, on the line at %s." % (AGENT_VERSION, arguments[1]))
    elif len(arguments) in (2, 4) and arguments[0] == "--pretend-on" and arguments[2:3] in ([], ["--setup-in"]):
        system = PretendSystem(arguments[3] if len(arguments) == 4 else None)
        jobs = listen_on_unix_socket(arguments[1] + ".jobs")
        agent = Agent(listen_on_unix_socket(arguments[1]), system, lambda peer: True, jobs)
        log("SwiftVM guest agent %s, pretending, listening on %s, and on %s.jobs for jobs." % (AGENT_VERSION, arguments[1], arguments[1]))
    elif arguments == ["--accessibility-server"]:
        return accessibility_server()
    elif arguments[:1] == ["--clipboard-watch"] and arguments[1:] in ([], ["--text-only"]):
        return clipboard_watch(arguments[1:] == ["--text-only"])
    elif arguments[:1] == ["--clipboard-event"] and arguments[1:] in ([], ["--text-only"]):
        return clipboard_event(arguments[1:] == ["--text-only"])
    elif arguments[:1] == ["--clipboard-x11-watch"] and arguments[1:] in ([], ["--text-only"]):
        return clipboard_x11_watch(arguments[1:] == ["--text-only"])
    elif arguments == ["--clipboard-x11-copy"]:
        return clipboard_x11_copy()
    elif len(arguments) == 2 and arguments[0] == "--clipboard-copy-files" and arguments[1] in ("x11", "x11-files", "wayland"):
        return clipboard_copy_files(arguments[1])
    elif len(arguments) == 2 and arguments[0] == "--drop-x11":
        return drop_x11(arguments[1])
    elif arguments[:1] == ["--catch-x11"] and all(argument.isdigit() for argument in arguments[1:]):
        return catch_x11([int(argument) for argument in arguments[1:]])
    elif arguments == ["--version"]:
        print(AGENT_VERSION)
        return 0
    else:
        print(
            "Usage: swiftvm-agent.py                      serve the SwiftVM app (as root, in a virtual machine)\n"
            "       swiftvm-agent.py --pretend-on-line <path>\n"
            "                                             the same over a pretended serial line: the Unix socket\n"
            "                                             at <path>, which something else listens on\n"
            "       swiftvm-agent.py --pretend-on <path> [--setup-in <folder>]\n"
            "                                             serve on a Unix socket and only say what would be done,\n"
            "                                             with a setup script's state read from that folder.\n"
            "                                             Jobs are taken on <path>.jobs\n"
            "       swiftvm-agent.py --accessibility-server\n"
            "                                             read what is on the screen, as the user at it. Jobs come\n"
            "                                             on standard input (run by the agent itself)\n"
            "       swiftvm-agent.py --version",
            file=sys.stderr,
        )
        return 64
    try:
        agent.run()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
