#!/usr/bin/env python3
"""End-to-end test for mcc. It is offline: no real API call, no download.

It runs the real `mcc` binary in temp home dirs, next to:
    bin/claude         a fake claude. It records how mcc started it and talks to the proxy.
    mock_provider.py   a fake model provider. It speaks OpenAI and Anthropic.
    bin/curl           a fake curl. It plays GitHub for the update check and for the installer.
    bin/open           a fake browser opener. It writes down the link `mcc ui` wants to open.

Run it with:   zig build smoke              (add `-- -v` to list every check)
or:            python3 tests/smoke/smoke.py <path to mcc> [-v]

mcc sends every model that the profile's provider does not serve to Anthropic.
In here that is never the real API: see `NOWHERE`.
"""
import fcntl
import hashlib
import json
import os
import pty
import re
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
FAKE_BIN = os.path.join(HERE, "bin")
# The real shell. mcc needs it for updates, and `Terminal` runs mcc in it.
BASH = shutil.which("bash")
# The real installer, from the top of the repo.
INSTALLER = os.path.join(os.path.dirname(os.path.dirname(HERE)), "install.sh")

# Things from your own shell that would change what mcc does.
SCRUBBED_ENV = (
    "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_CUSTOM_HEADERS",
    "CLAUDE_CONFIG_DIR", "MCC_PROXY_SECRET", "MCC_VERSION", "MCC_INSTALL_DIR", "NO_COLOR",
    # Set when this test itself runs inside an mcc session.
    "MCC_USER_ANTHROPIC_API_KEY", "MCC_USER_ANTHROPIC_BASE_URL", "MCC_USER_ANTHROPIC_CUSTOM_HEADERS",
    "MCC_USER_CLAUDE_CONFIG_DIR",
)

# An address where nothing listens.
# Every run in which the fake claude makes requests gets it as ANTHROPIC_BASE_URL,
# unless the test sets its own. So a request that mcc sends to "Anthropic",
# on purpose or by a mistake in a test, ends here and not at the real API.
NOWHERE = "http://127.0.0.1:9"
# The fake claude makes no requests in these cases.
QUIET_CASES = ("", "hold", "inside")

EMPTY_FORM = {"api_url": None, "api_key": None, "model": None}
DAY = 24 * 60 * 60

# Set in `main`.
VERBOSE = False # print every check, not only the failed ones
MCC = ""        # the binary under test
VERSION = ""    # what `mcc --version` says
ROOT = ""       # temp dir for everything this run creates
MOCK = None     # the mock provider

passed = 0
failed = []


def check(name, ok, detail=""):
    """Record one check. `detail` is shown when it fails."""
    global passed
    if ok:
        passed += 1
        if VERBOSE:
            print("PASS  " + name)
    else:
        failed.append(name)
        print("FAIL  %s\n      %s" % (name, str(detail)[:800]))


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def read(path):
    """The file's text. None when there is no such file."""
    if not os.path.exists(path):
        return None
    with open(path) as f:
        return f.read()


def other_disk():
    """A new dir on another disk than our temp dir. None when this machine has no such disk for us."""
    for place in ("/dev/shm",):
        if os.path.isdir(place) and os.access(place, os.W_OK) and os.stat(place).st_dev != os.stat(ROOT).st_dev:
            return tempfile.mkdtemp(prefix="mcc-smoke-", dir=place)
    return None


def wait_until(condition, seconds=10):
    deadline = time.monotonic() + seconds
    while not condition() and time.monotonic() < deadline:
        time.sleep(0.05)
    return condition()


def wait_for(path, seconds=10):
    return wait_until(lambda: os.path.exists(path), seconds)


def children(pid):
    """The child processes of `pid`. One that ended, and that nobody collected yet, counts too."""
    table = subprocess.run(["ps", "-e", "-o", "ppid=,pid=,stat="], capture_output=True, text=True).stdout
    return [line.split() for line in table.splitlines() if line.split()[:1] == [str(pid)]]


def running(pid):
    """True while process `pid` runs. A dead process that nobody collected yet does not count."""
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return state != "" and not state.startswith("Z")


def stop(pid):
    """Stop a process this test started, if it still runs."""
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def fresh_signals():
    """Runs in a new process right before it becomes mcc or the shell.

    A program that starts this test can have switched signals off, like a shell does
    with Ctrl-C for a job in the background. mcc hands such a choice on to claude, on purpose.
    So every test starts from the signals of a fresh terminal.
    """
    for sig in (signal.SIGINT, signal.SIGQUIT, signal.SIGTERM, signal.SIGHUP, signal.SIGTSTP, signal.SIGCHLD):
        signal.signal(sig, signal.SIG_DFL)
    # Signals can also be held back. The init of a container does that with Ctrl-Z for all it starts.
    signal.pthread_sigmask(signal.SIG_SETMASK, [])


def started_pids(box, seconds=10):
    """The pids of the fake claude that holds on, and of the mcc that started it. (0, 0) when it never started."""
    path = box.record + ".started"
    if not wait_until(lambda: len((read(path) or "").split()) == 2, seconds):
        return 0, 0
    claude_pid, mcc_pid = read(path).split()
    return int(claude_pid), int(mcc_pid)


class Result:
    """What one run of mcc did."""

    def __init__(self, box, code, out, err):
        self.code = code
        self.out = out
        self.err = err
        self.text = out + err
        # What the fake claude wrote down. None when mcc never started it.
        record = read(box.record)
        self.claude = json.loads(record) if record else None
        # "<version>|<install dir>", written by the fake installer. None when it never ran.
        mark = read(box.installer_mark)
        self.installer = mark.strip() if mark is not None else None
        # Every call to the fake curl and wget.
        self.curl = read(box.curl_log) or ""

    def __repr__(self):
        return "exit=%s stdout=%r stderr=%r claude=%r installer=%r" % (self.code, self.out, self.err, self.claude, self.installer)


class Sandbox:
    """A fake home dir, and the environment to run mcc in it."""

    def __init__(self, name, own_binary=False):
        self.home = os.path.join(ROOT, name)
        self.claude_dir = os.path.join(self.home, ".claude")
        self.data = os.path.join(self.home, ".multi-claude")
        self.profiles = os.path.join(self.data, "profiles")
        self.update_cache = os.path.join(self.data, ".update_check")
        self.record = os.path.join(self.home, "claude-run.json")
        self.installer_mark = os.path.join(self.home, "installer-ran")
        self.curl_log = os.path.join(self.home, "curl.log")
        self.open_log = os.path.join(self.home, "open.log")

        # Like a machine where claude ran once.
        write(os.path.join(self.claude_dir, "settings.json"), "{}")

        # Tests that update or uninstall mcc get their own copy of it.
        self.mcc = MCC
        if own_binary:
            self.install_dir = os.path.join(self.home, "install-dir")
            os.makedirs(self.install_dir)
            self.mcc = shutil.copy(MCC, os.path.join(self.install_dir, "mcc"))

        self.env = {k: v for k, v in os.environ.items() if k not in SCRUBBED_ENV}
        self.env.update({
            "HOME": self.home,
            # The fake claude, curl, wget and open come first.
            "PATH": FAKE_BIN + os.pathsep + self.env["PATH"],
            "SMOKE_RECORD": self.record,
            "SMOKE_INSTALLER_MARK": self.installer_mark,
            "SMOKE_CURL_LOG": self.curl_log,
            "SMOKE_OPEN_LOG": self.open_log,
            # For the fake claude that starts mcc again, from inside a session.
            "SMOKE_MCC": self.mcc,
        })
        # mcc thinks it checked for updates just now. So no test asks "GitHub" by accident.
        self.set_update_cache(time.time(), VERSION)

    def set_update_cache(self, checked_at, latest, declined_at=0):
        write(self.update_cache, "%d\n%s\n%d\n" % (checked_at, latest, declined_at))

    def profile_path(self, name, *parts):
        return os.path.join(self.profiles, name, *parts)

    def new_profiles(self, *names):
        for name in names:
            result = self.run("new", name)
            if result.code != 0:
                raise RuntimeError("could not create profile %s: %r" % (name, result))

    def provider_path(self, profile):
        """`profile` None is the global provider."""
        return self.profile_path(profile, "provider.json") if profile else os.path.join(self.data, "provider.json")

    def write_provider(self, profile, **fields):
        write(self.provider_path(profile), json.dumps(fields))

    def _env(self, case, extra):
        env = dict(self.env)
        env["SMOKE_CASE"] = case
        env.update(extra or {})
        if case not in QUIET_CASES:
            env.setdefault("ANTHROPIC_BASE_URL", NOWHERE)
        return env

    def _forget_last_run(self):
        for path in (self.record, self.record + ".inner", self.installer_mark, self.curl_log, self.open_log):
            if os.path.exists(path):
                os.remove(path)

    def start_markers_gone(self):
        """Forget the last run, and what a fake claude that holds on left behind."""
        self._forget_last_run()
        for marker in (self.record + ".started", self.record + ".release"):
            if os.path.exists(marker):
                os.remove(marker)

    def run(self, *args, case="", env=None, stdin=None, before_start=None, pass_fds=()):
        """Run `mcc <args>` to the end. `case` tells the fake claude what to do.

        `before_start` runs in the new process right before it becomes mcc.
        """
        def prepare():
            fresh_signals()
            if before_start:
                before_start()

        self._forget_last_run()
        proc = subprocess.run(
            [self.mcc] + list(args), env=self._env(case, env), capture_output=True, text=True, timeout=90,
            input=stdin, stdin=None if stdin is not None else subprocess.DEVNULL, preexec_fn=prepare, pass_fds=pass_fds,
        )
        return Result(self, proc.returncode, proc.stdout, proc.stderr)

    def run_in_terminal(self, answer, env=None, stderr_to_file=False):
        """Run `mcc` in a real terminal, and type `answer`.

        stdin and stderr are the terminal. stdout is a pipe, like in `mcc ... | less`.
        `stderr_to_file` sends stderr away from the terminal, like `mcc ... 2> log`.
        """
        self._forget_last_run()
        terminal, child_side = pty.openpty()
        proc = subprocess.Popen(
            [self.mcc], env=self._env("", env), stdin=child_side, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE if stderr_to_file else child_side, preexec_fn=fresh_signals,
        )
        os.close(child_side)
        try:
            os.write(terminal, answer.encode())
        except OSError:
            pass  # mcc asked nothing and is already gone

        # Collect what shows up on the terminal, until mcc and its children are done with it.
        shown = b""
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            ready, _, _ = select.select([terminal], [], [], 0.1)
            if not ready:
                if proc.poll() is not None:
                    break
                continue
            try:
                part = os.read(terminal, 4096)
            except OSError:
                break  # Linux reports the closed terminal this way
            if not part:
                break
            shown += part
        if proc.poll() is None and time.monotonic() >= deadline:
            proc.kill()
        out, err = proc.communicate(timeout=30)
        os.close(terminal)
        return Result(self, proc.returncode, out.decode(), shown.decode(errors="replace") + (err or b"").decode())

    def start(self, *args, case="", env=None):
        """Start `mcc <args>` and return at once. The caller ends it.

        mcc gets no terminal, also when this test runs in one. See `Terminal` for the other case.
        """
        self.start_markers_gone()
        return subprocess.Popen(
            [self.mcc] + list(args), env=self._env(case, env), start_new_session=True, preexec_fn=fresh_signals,
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )


class Terminal:
    """A real terminal with a real shell in it. The test types, the shell runs mcc.

    Only there Ctrl-C and Ctrl-Z do the real thing: the terminal sends the signal
    to mcc and claude together, and the shell takes the terminal back from a stopped job.
    """

    def __init__(self, box, case, env=None):
        box.start_markers_gone()
        environment = box._env(case, dict(env or {}, PS1="$ ", BASH_SILENCE_DEPRECATION_WARNING="1"))
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            fresh_signals()
            os.execve(BASH, [BASH, "--norc", "--noprofile", "-i"], environment)
        self.shown = ""

    def type(self, text):
        os.write(self.fd, text.encode())

    def wait_for(self, pattern, seconds=20):
        """Read what the terminal shows until `pattern` is in it. Returns the match, or None."""
        deadline = time.monotonic() + seconds
        while True:
            match = re.search(pattern, self.shown)
            if match or time.monotonic() >= deadline:
                return match
            ready, _, _ = select.select([self.fd], [], [], 0.1)
            if not ready:
                continue
            try:
                self.shown += os.read(self.fd, 4096).decode(errors="replace")
            except OSError:
                return re.search(pattern, self.shown)  # the shell is gone

    def close(self):
        """End the shell. What still runs in the terminal gets a hangup."""
        stop(self.pid)
        # Close our side first. On a Mac the shell cannot finish while its last output waits for a reader.
        os.close(self.fd)
        os.waitpid(self.pid, 0)


class Mock:
    """The mock provider process."""

    def __init__(self):
        self.log = os.path.join(ROOT, "provider.log")
        self.proc = subprocess.Popen(
            [sys.executable, os.path.join(HERE, "mock_provider.py"), self.log], stdout=subprocess.PIPE, text=True,
        )
        self.url = "http://127.0.0.1:%d" % int(self.proc.stdout.readline())

    def requests(self):
        """Every request the provider got since the last `forget`."""
        return [json.loads(line) for line in (read(self.log) or "").splitlines()]

    def forget(self):
        write(self.log, "")

    def stop(self):
        self.proc.terminate()
        self.proc.wait(timeout=10)


# ─── Profiles and the command line ───────────────────────────────────────────


def test_basics():
    box = Sandbox("basics")

    r = box.run("--version")
    check("version: on stdout", r.code == 0 and r.out == "mcc %s\n" % VERSION and r.err == "", r)
    for args in (["--help"], ["-h"], ["help"], ["new", "--help"]):
        r = box.run(*args)
        check("help: mcc " + " ".join(args), r.code == 0 and r.out.startswith("Usage: mcc"), r)

    r = box.run("ls")
    check("ls: nothing yet", r.code == 0 and r.out == "" and "no profiles yet" in r.err, r)

    r = box.run("new", "work")
    check("new: shared profile", r.code == 0 and os.path.islink(box.profile_path("work", "config", "settings.json")), r)
    r = box.run("new", "iso", "--no-share")
    check("new --no-share: nothing is linked", r.code == 0 and not os.path.lexists(box.profile_path("iso", "config", "settings.json")), r)
    r = box.run("new", "work")
    check("new: a taken name is refused", r.code == 1 and "already exists" in r.err, r)
    for name in ("default", "ls", "a/b"):
        r = box.run("new", name)
        check("new: '%s' is refused" % name, r.code == 1 and not os.path.exists(box.profile_path(name)), r)

    r = box.run("ls")
    check("ls: sorted, on stdout, with the mode", r.out.splitlines() == ["iso  (isolated)", "work  (shared)"], r)
    r = box.run("which", "work")
    check("which: the profile's config dir", r.out.strip() == box.profile_path("work", "config"), r)
    r = box.run("which", "default")
    check("which default: ~/.claude", r.out.strip() == box.claude_dir, r)
    r = box.run("which", "wrk")
    check("which: a typo gives an error and a hint", r.code == 1 and "did you mean 'work'" in r.err and r.out == "", r)
    r = box.run("doctor")
    check("doctor: passes", r.code == 0 and "claude found at" in r.err and "all checks passed" in r.err, r)

    r = box.run("which", "Work")
    check("which: a profile name must be spelled as it is on disk", r.code == 1 and "does not exist" in r.err and r.out == "", r)
    r = box.run("Work")
    check("launch: the same for a launch. claude would take 'Work' for a new profile", r.code == 1 and "does not exist" in r.err and r.claude is None, r)

    r = box.run("delete", "iso")
    check("delete: removes the profile", r.code == 0 and not os.path.exists(box.profile_path("iso")), r)
    check("delete: nothing of it is left in the data dir", sorted(os.listdir(box.data)) == [".update_check", "profiles"], os.listdir(box.data))
    r = box.run("delete", "work")
    check("delete: what a shared profile linked to survives", r.code == 0 and read(os.path.join(box.claude_dir, "settings.json")) == "{}", r)
    r = box.run("delete", "default")
    check("delete default: refused", r.code == 1 and os.path.isdir(box.claude_dir), r)

    # mcc was killed in the middle of a delete: the profile is out of the way, its files are still there.
    box.new_profiles("half")
    os.rename(box.profile_path("half"), box.profile_path(".deleted-half"))
    r = box.run("ls")
    check("cut-short delete: the profile is not listed any more", r.code == 0 and r.out == "", r)
    r = box.run("doctor")
    check("cut-short delete: doctor says that files are left, and how to remove them", r.code == 1 and "run: mcc delete half" in r.err, r)
    r = box.run("new", "half")
    check("cut-short delete: the name is not given to a new profile before the delete is finished", r.code == 1 and "mcc delete half" in r.err and not os.path.exists(box.profile_path("half")), r)
    r = box.run("delete", "half")
    check("cut-short delete: the same delete again finishes it", r.code == 0 and os.listdir(box.profiles) == [], r)
    r = box.run("doctor")
    check("cut-short delete: then doctor is happy again", r.code == 0 and "all checks passed" in r.err, r)
    r = box.run("delete", "half")
    check("cut-short delete: and there is nothing left to delete", r.code == 1 and "does not exist" in r.err, r)

    # A typo must never run something else.
    box.new_profiles("work")
    for args, word in (
        (["work", "--resume"], "--resume"),
        (["work", "extra"], "extra"),
        (["new", "x", "--no-shre"], "--no-shre"),
        (["ls", "extra"], "extra"),
        (["ui", "--port", "abc"], "abc"),
        (["update", "--nope"], "--nope"),
    ):
        r = box.run(*args)
        check("strict cli: mcc " + " ".join(args), r.code == 2 and word in r.err and r.claude is None and r.curl == "", r)


def test_linked_dirs():
    """The user moved a dir of mcc to another place and left a link to it."""
    # All profiles. The second disk is checked where the machine has one for us.
    for where, place in (("another dir", os.path.join(ROOT, "moved-profiles")), ("another disk", other_disk())):
        if place is None:
            continue
        try:
            os.makedirs(place, exist_ok=True)
            box = Sandbox("profiles-in-" + where.replace(" ", "-"))
            os.symlink(place, box.profiles)
            made = box.run("new", "far")
            listed = box.run("ls")
            check("profiles in %s: new and ls work" % where, made.code == 0 and listed.out == "far  (shared)\n" and os.path.isdir(os.path.join(place, "far")), (made, listed))
            r = box.run("far")
            check("profiles in %s: a launch works" % where, r.code == 0 and r.claude is not None and r.claude["config_dir"] == box.profile_path("far", "config"), r)
            r = box.run("delete", "far")
            check("profiles in %s: delete works, and the link stays" % where, r.code == 0 and os.listdir(place) == [] and os.path.islink(box.profiles), r)
        finally:
            shutil.rmtree(place, ignore_errors=True)

    # The config dir of one profile.
    box = Sandbox("config-link")
    box.new_profiles("work")
    moved = os.path.join(box.home, "moved-config")
    os.rename(box.profile_path("work", "config"), moved)
    os.symlink(moved, box.profile_path("work", "config"))
    r = box.run("work")
    check("config dir is a link: a launch works", r.code == 0 and r.claude is not None and os.path.islink(box.profile_path("work", "config")), r)
    write(os.path.join(moved, ".credentials.json"), "login")
    r = box.run("delete", "work")
    check("config dir is a link: delete says that the data behind the link stays", r.code == 0 and not os.path.lexists(box.profile_path("work")) and read(os.path.join(moved, ".credentials.json")) == "login" and moved + " is kept" in r.err, r)

    # The whole data dir. mcc writes files right into it.
    box = Sandbox("data-link")
    real = os.path.join(box.home, "real-data")
    os.rename(box.data, real)
    os.symlink(real, box.data)
    os.remove(box.update_cache)
    r = box.run(env={"SMOKE_LATEST": VERSION})
    remembered = (read(os.path.join(real, ".update_check")) or "").split("\n")
    check("data dir is a link: the update check is remembered", r.code == 0 and r.claude is not None and remembered[1:2] == [VERSION], (r, remembered))
    r = box.run(env={"SMOKE_LATEST": "99.0.0"})
    check("data dir is a link: so GitHub is not asked again", r.curl == "" and r.claude is not None and os.path.islink(box.data), r)


def test_new_is_one_step():
    """Another mcc must never see half a profile: a dir with no manifest counts as a shared profile."""
    box = Sandbox("new-one-step")
    os.makedirs(box.profiles, exist_ok=True)
    profile = box.profile_path("p")
    manifest, config = os.path.join(profile, "manifest.zon"), os.path.join(profile, "config")
    rounds, half, failed_runs = 25, [], []
    for _ in range(rounds):
        making = subprocess.Popen(
            [box.mcc, "new", "p", "--no-share"], env=box._env("", None), preexec_fn=fresh_signals,
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )
        # Look as often as we can while it runs.
        while making.poll() is None:
            if os.path.exists(profile) and not (os.path.exists(manifest) and os.path.isdir(config)):
                half.append(sorted(os.listdir(profile)) if os.path.isdir(profile) else "gone")
        if making.returncode != 0:
            failed_runs.append(making.stderr.read().decode())
        making.stderr.close()
        shutil.rmtree(profile, ignore_errors=True)
    check("new: the profile shows up whole, in one step (%d rounds)" % rounds, not half and not failed_runs, (half[:3], failed_runs[:3]))
    check("new: and nothing else is left in the profiles dir", os.listdir(box.profiles) == [], os.listdir(box.profiles))

    # Two at the same moment: one wins, the other one says so and leaves nothing behind.
    both = [subprocess.Popen(
        [box.mcc, "new", "twice"], env=box._env("", None), preexec_fn=fresh_signals,
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    ) for _ in range(2)]
    errors = [one.communicate(timeout=60)[1].decode() for one in both]
    codes = sorted(one.returncode for one in both)
    check("new: of two at the same moment one wins", codes == [0, 1] and sum("already exists" in text for text in errors) == 1, (codes, errors))
    check("new: and the loser leaves nothing behind", os.listdir(box.profiles) == ["twice"] and os.path.exists(box.profile_path("twice", "manifest.zon")), os.listdir(box.profiles))


def test_odd_states():
    """Profiles and dirs in a state that a healthy mcc did not leave them in."""
    # A manifest that was emptied by accident. mcc used to take such a profile for a shared one.
    box = Sandbox("odd-manifest")
    box.run("new", "iso", "--no-share")
    manifest = box.profile_path("iso", "manifest.zon")
    good = read(manifest)
    write(manifest, "")
    r = box.run("iso")
    check("empty manifest: the launch stops, and nothing is linked into the isolated profile", r.code == 1 and "manifest" in r.err and r.claude is None and not os.path.lexists(box.profile_path("iso", "config", "settings.json")), r)
    r = box.run("ls")
    check("empty manifest: ls does not call the profile shared", r.code == 0 and r.out == "iso  (its manifest cannot be read)\n", r)
    r = box.run("doctor")
    check("empty manifest: doctor reports it", r.code == 1 and "profile 'iso': its manifest.zon cannot be read" in r.err, r)
    write(manifest, good)
    r = box.run("iso")
    check("empty manifest: with the manifest back the profile runs again", r.code == 0 and r.claude is not None, r)

    # A profile that is a link to a disk that is not plugged in.
    box = Sandbox("odd-profile-link")
    box.new_profiles("work")
    gone = os.path.join(box.home, "unplugged-disk", "ext")
    os.symlink(gone, box.profile_path("ext"))
    r = box.run("ls")
    check("profile on a missing disk: ls shows it, with the reason", r.code == 0 and r.out == "work  (shared)\next  (a link to %s, which is not there)\n" % gone, r)
    r = box.run("ext")
    check("profile on a missing disk: a launch says what is wrong", r.code == 1 and "is a link to " + gone in r.err and r.claude is None, r)
    r = box.run("doctor")
    check("profile on a missing disk: doctor reports it", r.code == 1 and "profile 'ext' is a link to a place that is not there" in r.err, r)
    r = box.run("new", "ext")
    check("profile on a missing disk: the name stays taken", r.code == 1 and "already exists" in r.err and os.path.islink(box.profile_path("ext")), r)
    r = box.run("delete", "ext")
    check("profile on a missing disk: delete removes the link", r.code == 0 and "only the link is removed" in r.err and not os.path.lexists(box.profile_path("ext")), r)
    r = box.run("new", "ext")
    check("profile on a missing disk: then the name is free again", r.code == 0 and os.path.isdir(box.profile_path("ext")), r)

    # The whole data dir is such a link. Going on would start claude without the provider that is set there.
    box = Sandbox("odd-data-link", own_binary=True)
    gone = os.path.join(box.home, "unplugged-disk", "mcc-data")
    shutil.rmtree(box.data)
    os.symlink(gone, box.data)
    for args in (["ls"], ["new", "x"], ["x"], [], ["which", "x"], ["delete", "x"]):
        r = box.run(*args, env={"SMOKE_LATEST": "99.0.0"})
        check("data dir on a missing disk: 'mcc %s' stops and says why" % " ".join(args), r.code == 1 and "is a link to " + gone in r.err and r.claude is None and r.curl == "", r)
    r = box.run("doctor")
    check("data dir on a missing disk: doctor reports it", r.code == 1 and "~/.multi-claude is a link to " + gone in r.err and "will be created" not in r.err, r)
    r = box.run("uninstall", "--yes")
    check("data dir on a missing disk: uninstall still works, and removes the link", r.code == 0 and not os.path.lexists(box.data) and not os.path.exists(box.mcc), r)

    # The same for the profiles dir alone.
    box = Sandbox("odd-profiles-link")
    gone = os.path.join(box.home, "unplugged-disk", "profiles")
    os.symlink(gone, box.profiles)
    r = box.run("new", "x")
    check("profiles dir on a missing disk: new stops and says why", r.code == 1 and "is a link to " + gone in r.err, r)
    r = box.run("doctor")
    check("profiles dir on a missing disk: doctor reports it", r.code == 1 and box.profiles + " is a link to " + gone in r.err, r)

    # mcc was killed in the middle of `mcc new`.
    box = Sandbox("odd-half-new")
    left = box.profile_path(".new-work.0011223344556677")
    os.makedirs(os.path.join(left, "config"))
    r = box.run("ls")
    check("cut-short new: what it left is not a profile", r.code == 0 and r.out == "", r)
    r = box.run("doctor")
    check("cut-short new: doctor says which dir to remove", r.code == 1 and "Remove " + left in r.err, r)
    r = box.run("new", "work")
    check("cut-short new: the name can be used", r.code == 0 and os.path.exists(box.profile_path("work", "manifest.zon")), r)


# ─── Starting claude ─────────────────────────────────────────────────────────


def test_launch():
    box = Sandbox("launch")
    box.new_profiles("plain")
    plain_config = box.profile_path("plain", "config")

    r = box.run("plain", "--", "--resume", "x", env={"SMOKE_EXIT": "7"})
    check("launch: claude's exit code is passed on", r.code == 7, r)
    check("launch: claude's args are passed on", r.claude and r.claude["argv"] == ["--resume", "x"], r)
    check("launch: CLAUDE_CONFIG_DIR is the profile", r.claude and r.claude["config_dir"] == plain_config, r)
    check("launch: no provider, no proxy", r.claude and r.claude["base_url"] is None and r.claude["custom_header_names"] == [], r)

    r = box.run("--", "hi")
    check("default profile: no CLAUDE_CONFIG_DIR", r.code == 0 and r.claude and r.claude["config_dir"] is None and r.claude["argv"] == ["hi"], r)
    r = box.run("default", env={"CLAUDE_CONFIG_DIR": plain_config})
    check("default profile: inside another mcc session it is still the default", r.claude and r.claude["config_dir"] is None, r)
    r = box.run(env={"CLAUDE_CONFIG_DIR": box.claude_dir})
    check("default profile: your own CLAUDE_CONFIG_DIR is kept", r.claude and r.claude["config_dir"] == box.claude_dir, r)

    r = box.run("nope")
    check("unknown profile: error, claude is not started", r.code == 1 and "does not exist" in r.err and r.claude is None, r)

    # A program can start mcc with stdin, stdout or stderr closed. The next file mcc opens
    # (the profile's lock) would take that number, and claude would get it.
    for fd, name in enumerate(("stdin", "stdout", "stderr")):
        r = box.run("plain", before_start=lambda fd=fd: os.close(fd))
        check("launch with %s closed: claude starts, and gets /dev/null there" % name, r.code == 0 and r.claude is not None and r.claude["stdio"][fd] == "null", r)
    r = box.run(before_start=lambda: os.close(0))
    check("default profile with stdin closed: claude starts too", r.code == 0 and r.claude is not None and r.claude["stdio"][0] == "null", r)

    # A shell hands claude one more open file for `claude --settings <(echo '{}')`. mcc must pass it on.
    read_end, write_end = os.pipe()
    os.write(write_end, b"through mcc")
    os.close(write_end)
    r = box.run("plain", env={"SMOKE_READ_FD": str(read_end)}, pass_fds=(read_end,))
    os.close(read_end)
    check("launch: an extra open file, like the shell's <(...), reaches claude", r.claude is not None and r.claude["extra_fd_text"] == "through mcc", r)

    # A PATH with no claude on it.
    no_claude = {"PATH": os.path.join(box.home, "empty-bin")}
    os.makedirs(no_claude["PATH"])
    r = box.run("plain", env=no_claude)
    check("claude missing: a clear error", r.code == 1 and "could not start claude" in r.err, r)
    r = box.run("doctor", env=no_claude)
    check("claude missing: doctor fails", r.code == 1 and "claude not found on PATH" in r.err, r)

    # The profiles dir cannot be read: here it is a file.
    broken = Sandbox("broken-data")
    write(broken.profiles, "not a dir")
    r = broken.run("doctor")
    check("doctor: a profiles dir it cannot read is one more finding, not the end of the checkup",
          r.code == 1 and "cannot read " + broken.profiles in r.err and "claude found at" in r.err and "some checks failed" in r.err, r)
    r = broken.run("work")
    check("launch: a profiles dir that cannot be read is said so", r.code == 1 and "could not read " + broken.profiles in r.err and r.claude is None, r)


def test_inside_a_session():
    """`mcc` typed inside a Claude Code session that mcc itself started."""
    box = Sandbox("inside")
    box.new_profiles("work", "other")
    box.write_provider("work", api_url=MOCK.url + "/v1", api_key="k", model="qwen", type="openai_compat")
    box.write_provider("other", api_url=MOCK.url + "/v1", api_key="k", model="llama", type="openai_compat")
    own = {"ANTHROPIC_API_KEY": "sk-user-own-key", "ANTHROPIC_CUSTOM_HEADERS": "X-Team: a"}

    def inside(*inner_args, env=None):
        """Run `mcc work`. Its claude runs `mcc <inner_args>`. Returns both claudes and the inner run."""
        r = box.run("work", case="inside", env=dict(env or own, SMOKE_INNER_ARGS=json.dumps(list(inner_args))))
        outer = r.claude or {}
        inner_run = outer.get("inner") or {}
        return outer, inner_run.get("claude") or {}, inner_run

    # The default profile has no provider here. Its claude must get what you had before `mcc work`.
    outer, inner, inner_run = inside()
    check("inside: the outer claude talks to a proxy, without your key", str(outer.get("base_url")).startswith("http://127.0.0.1:") and outer.get("has_api_key") is False, outer)
    check("inside: the default profile is still the default", inner_run.get("code") == 0 and inner.get("config_dir", "") is None, inner_run)
    check("inside: it does not talk to the outer session's proxy", inner.get("base_url", "") is None, inner)
    check("inside: your own key and headers are back, the outer secret is gone", inner.get("has_api_key") is True and inner.get("custom_header_names") == ["X-Team"], inner)

    # Another profile with a provider gets its own proxy and its own secret.
    outer, inner, inner_run = inside("--verbose", "other")
    check("inside: another profile runs with its own config dir", inner.get("config_dir") == box.profile_path("other", "config"), inner_run)
    check("inside: it gets its own proxy", str(inner.get("base_url")).startswith("http://127.0.0.1:") and inner.get("base_url") != outer.get("base_url"), (outer.get("base_url"), inner.get("base_url")))
    check("inside: one secret only, next to your own headers", inner.get("custom_header_names") == ["X-Mcc-Proxy-Secret", "X-Team"], inner)
    check("inside: its Claude models go to Anthropic, not through the outer proxy", "claude models go to https://api.anthropic.com\n" in inner_run.get("stderr", ""), inner_run)

    # Your own gateway and config dir survive two levels too.
    custom_dir = os.path.join(box.home, "my-claude")
    write(os.path.join(custom_dir, "settings.json"), "{}")
    outer, inner, inner_run = inside("--verbose", "other", env={"ANTHROPIC_BASE_URL": "https://gateway.example/", "CLAUDE_CONFIG_DIR": custom_dir})
    check("inside: your own gateway is still where Claude models go", "claude models go to https://gateway.example\n" in inner_run.get("stderr", ""), inner_run)
    outer, inner, inner_run = inside(env={"CLAUDE_CONFIG_DIR": custom_dir})
    check("inside: your own CLAUDE_CONFIG_DIR is back for the default profile", inner.get("config_dir") == custom_dir and inner.get("base_url", "") is None, inner_run)
    outer, inner, inner_run = inside("which", "default", env={"CLAUDE_CONFIG_DIR": custom_dir})
    check("inside: `mcc which default` names your own dir, not the session's profile", inner_run.get("stdout", "").strip() == custom_dir and outer.get("config_dir") == box.profile_path("work", "config"), (outer, inner_run))


def test_run_lock():
    box = Sandbox("lock")
    box.new_profiles("plain")

    link = box.profile_path("plain", "config", "settings.json")
    made = os.readlink(link)
    other = os.path.join(box.home, "other-settings.json")
    write(other, "{}")
    first = box.start("plain", case="hold")
    try:
        check("lock: the first run starts claude", wait_for(box.record + ".started"))
        # Point the link somewhere else. A run that remakes the links puts it back.
        os.remove(link)
        os.symlink(other, link)
        r = box.run("plain")
        check("lock: a second run of the same profile starts too, with no warning", r.code == 0 and r.claude is not None and r.err == "", r)
        check("lock: the second run leaves the links alone that the first one uses", os.readlink(link) == other, os.readlink(link))
        r = box.run("delete", "plain")
        check("lock: a running profile cannot be deleted", r.code == 1 and "is running" in r.err and os.path.isdir(box.profile_path("plain")), r)
    finally:
        write(box.record + ".release", "")
    check("lock: the first run ends normally", first.wait(timeout=40) == 0)
    r = box.run("plain")
    check("lock: the next run alone remakes the links", r.code == 0 and os.readlink(link) == made, (r, os.readlink(link)))

    # mcc 0.7.0 and older hold the lock alone for a whole run.
    old_mcc = os.open(box.profile_path("plain", "run.lock"), os.O_RDWR)
    try:
        fcntl.flock(old_mcc, fcntl.LOCK_EX)
        r = box.run("plain")
        check("lock: a profile that an older mcc runs starts too, with a warning", r.code == 0 and r.claude is not None and "older mcc" in r.err, r)
        r = box.run("delete", "plain")
        check("lock: a profile that an older mcc runs cannot be deleted", r.code == 1 and "is running" in r.err and os.path.isdir(box.profile_path("plain")), r)
    finally:
        os.close(old_mcc)
    r = box.run("plain")
    check("lock: the profile runs again afterwards, with no warning", r.code == 0 and r.claude is not None and r.err == "", r)
    r = box.run("delete", "plain")
    check("lock: a profile that no longer runs can be deleted", r.code == 0 and not os.path.lexists(box.profile_path("plain")), r)


def proxy_pids(box):
    """The proxies started by this sandbox's own copy of mcc."""
    processes = subprocess.run(["ps", "-e", "-ww", "-o", "pid=,args="], capture_output=True, text=True).stdout
    pids = []
    for line in processes.splitlines():
        pid, _, args = line.strip().partition(" ")
        # Not "starts with": under an emulator the line begins with the emulator.
        if box.mcc + " __proxy__" in args:
            pids.append(int(pid))
    return pids


def test_signals():
    box = Sandbox("signals", own_binary=True)
    box.new_profiles("work")
    box.write_provider("work", api_url=MOCK.url + "/v1", api_key="k", model="qwen", type="openai_compat")
    release = box.record + ".release"
    claude_pids = []

    def launch(case="hold"):
        """Start mcc with a claude that stays alive. Returns mcc and claude's pid."""
        mcc = box.start("work", case=case)
        claude_pid, _ = started_pids(box)
        claude_pids.append(claude_pid)
        return mcc, claude_pid

    try:
        # `kill <mcc>`: claude gets the signal. mcc waits for it and cleans up.
        mcc, claude_pid = launch()
        check("signals: the proxy runs next to claude", len(proxy_pids(box)) == 1, proxy_pids(box))
        mcc.send_signal(signal.SIGTERM)
        code = mcc.wait(timeout=20)
        check("SIGTERM: mcc passes it on and ends the way claude did", code == -signal.SIGTERM, code)
        check("SIGTERM: claude is gone", wait_until(lambda: not running(claude_pid)), claude_pid)
        check("SIGTERM: the proxy is gone", wait_until(lambda: proxy_pids(box) == []), proxy_pids(box))

        # `kill -INT <mcc>` without a terminal: it comes from a program, and only mcc got it.
        # mcc must pass it on, or claude would never hear of it. (For Ctrl-C see `test_terminal`.)
        mcc, claude_pid = launch("count_signals")
        proxies = proxy_pids(box)
        for sig in (signal.SIGINT, signal.SIGQUIT):
            mcc.send_signal(sig)
            time.sleep(0.3)
        # A terminal sends such signals to the proxy too. It must not die of them: claude can still need it.
        for pid in proxies:
            for sig in (signal.SIGINT, signal.SIGQUIT, signal.SIGHUP):
                os.kill(pid, sig)
        time.sleep(0.3)
        check("kill -INT, no terminal: mcc stays alive while claude runs", mcc.poll() is None, mcc.poll())
        check("kill -INT, no terminal: the proxy stays alive too", len(proxies) == 1 and proxy_pids(box) == proxies, (proxies, proxy_pids(box)))
        write(release, "")
        check("kill -INT, no terminal: mcc then ends normally", mcc.wait(timeout=40) == 0)
        got = json.loads(read(box.record) or "{}").get("signals")
        check("kill -INT, no terminal: claude gets each signal once", got == ["SIGINT", "SIGQUIT"], got)

        # Both get the signal and claude dies of it, like on Ctrl-C in `claude -p`.
        # mcc must clean up and then die of it too.
        mcc, claude_pid = launch()
        os.kill(claude_pid, signal.SIGINT)
        mcc.send_signal(signal.SIGINT)
        code = mcc.wait(timeout=20)
        check("Ctrl-C: mcc ends by the same signal as claude", code == -signal.SIGINT, code)
        check("Ctrl-C: the proxy is gone", wait_until(lambda: proxy_pids(box) == []), proxy_pids(box))

        # `kill -9 <mcc>`: nothing can be passed on. The proxy must notice and stop.
        mcc, claude_pid = launch()
        mcc.kill()
        mcc.wait(timeout=20)
        check("SIGKILL: the proxy stops on its own", wait_until(lambda: proxy_pids(box) == []), proxy_pids(box))
    finally:
        # Leave nothing running, also when a check failed.
        write(release, "")
        for pid in proxy_pids(box) + [pid for pid in claude_pids if pid]:
            stop(pid)

    # `nohup mcc ...`: the shell made mcc ignore a hangup. claude must still ignore it.
    r = box.run("work", case="one_message")
    check("nohup: claude does not ignore a hangup by default", r.claude is not None and r.claude["ignores_hangup"] is False, r)
    r = box.run("work", case="one_message", before_start=lambda: signal.signal(signal.SIGHUP, signal.SIG_IGN))
    check("nohup: claude still ignores a hangup when mcc was told to", r.claude is not None and r.claude["ignores_hangup"] is True, r)

    # A program that does not care how its children end can start mcc. mcc still must.
    r = box.run("work", env={"SMOKE_EXIT": "5"}, before_start=lambda: signal.signal(signal.SIGCHLD, signal.SIG_IGN))
    check("started with SIGCHLD ignored: claude's exit code still arrives", r.code == 5 and r.claude is not None, r)

    # claude is ended by a signal. mcc dies of the same one only when that is quiet.
    r = box.run("work", case="die", env={"SMOKE_SIGNAL": str(int(signal.SIGUSR1))})
    check("claude ended by a plain signal: mcc ends the same way", r.code == -signal.SIGUSR1, r)
    # SIGPROF stands in for a crash here. A real one would leave a crash report on this machine.
    r = box.run("work", case="die", env={"SMOKE_SIGNAL": str(int(signal.SIGPROF))})
    check("claude ended by another signal: mcc ends with 128 + signal, not by it", r.code == 128 + signal.SIGPROF, r)


def test_terminal():
    """mcc as the foreground job of a shell in a real terminal."""
    box = Sandbox("terminal", own_binary=True)
    box.new_profiles("work")
    box.write_provider("work", api_url=MOCK.url + "/v1", api_key="k", model="qwen", type="openai_compat")
    release = box.record + ".release"
    pids = []

    def launch(case, command, env=None):
        """Open a terminal and type `command`. Returns the terminal, claude's pid and mcc's pid."""
        term = Terminal(box, case, env)
        term.type(command + "\n")
        claude_pid, mcc_pid = started_pids(box)
        pids.extend([claude_pid, mcc_pid])
        return term, claude_pid, mcc_pid

    mcc = "'%s' work" % box.mcc
    try:
        # Ctrl-C and Ctrl-\: the terminal sends them to mcc, claude and the proxy together.
        # claude handles them. mcc and the proxy must live on, and mcc must not send them again:
        # claude quits on a second Ctrl-C.
        term, claude_pid, mcc_pid = launch("count_signals", mcc)
        check("terminal: the shell runs mcc, and mcc runs claude", claude_pid != 0, term.shown)
        proxies = proxy_pids(box)
        for key in ("\x03", "\x1c"):
            term.type(key)
            time.sleep(0.3)
        check("Ctrl-C: mcc and the proxy stay alive while claude runs", running(mcc_pid) and len(proxies) == 1 and proxy_pids(box) == proxies, (proxies, proxy_pids(box)))
        write(release, "")
        term.type('echo "ended=$?"\n')
        ended = term.wait_for(r"ended=(\d+)")
        got = json.loads(read(box.record) or "{}").get("signals")
        check("Ctrl-C: claude gets it once, and not a second time from mcc", got == ["SIGINT", "SIGQUIT"], (got, term.shown))
        check("Ctrl-C: mcc then ends normally", ended is not None and ended.group(1) == "0", term.shown)
        term.close()

        # Ctrl-C in `claude -p`: claude dies of it. mcc must die of it too,
        # or a shell loop around mcc would start the next round.
        term, claude_pid, mcc_pid = launch("hold", "for round in 1 2; do %s; echo \"round=$round\"; done" % mcc)
        term.type("\x03")
        check("Ctrl-C in `claude -p`: claude and mcc end", wait_until(lambda: not running(claude_pid) and not running(mcc_pid)), term.shown)
        term.type('echo "after=$?"\n')
        after = term.wait_for(r"after=(\d+)")
        check("Ctrl-C in `claude -p`: a shell loop around mcc stops", after is not None and not re.search(r"round=\d", term.shown), term.shown)
        check("Ctrl-C in `claude -p`: the proxy is gone", wait_until(lambda: proxy_pids(box) == []), proxy_pids(box))
        term.close()

        # Ctrl-Z: claude stops itself. The shell waits for mcc, so mcc must stop too.
        term, claude_pid, mcc_pid = launch("suspend", mcc, env={"SMOKE_EXIT": "7"})
        term.type('echo "stopped=$?"\n')
        stopped = term.wait_for(r"stopped=(\d+)", 10)
        check("Ctrl-Z: mcc stops with claude, so the shell gets the terminal back", stopped is not None and int(stopped.group(1)) > 128, term.shown)
        check("Ctrl-Z: claude is stopped, not gone", running(claude_pid) and read(box.record) is None, read(box.record))
        if stopped is not None:
            term.type("fg\n")
            term.type('echo "ended=$?"\n')
            ended = term.wait_for(r"ended=(\d+)")
            record = json.loads(read(box.record) or "{}")
            check("fg: claude goes on, and mcc ends with claude's exit code", ended is not None and ended.group(1) == "7" and record.get("resumed") is True, (term.shown, record))
        term.close()
    finally:
        # Leave nothing running, also when a check failed.
        write(release, "")
        for pid in proxy_pids(box) + [pid for pid in pids if pid]:
            stop(pid)


# ─── Providers and the proxy ─────────────────────────────────────────────────


def test_openai_provider():
    box = Sandbox("openai")
    box.new_profiles("work")
    box.write_provider("work", api_url=MOCK.url + "/v1", api_key="sk-openai-test", model="qwen", type="openai_compat")
    MOCK.forget()

    r = box.run("work", "--", "-p", "hello", case="openai", env={
        "ANTHROPIC_CUSTOM_HEADERS": "X-Team: a",
        "ANTHROPIC_API_KEY": "sk-user-own-key",
    })
    claude = r.claude or {}
    calls = claude.get("calls", {})
    check("openai: mcc ends with 0", r.code == 0, r)
    check("openai: --model comes before your own args", claude.get("argv") == ["--model", "qwen", "-p", "hello"], claude.get("argv"))
    check("openai: claude is pointed at the local proxy", str(claude.get("base_url")).startswith("http://127.0.0.1:"), claude.get("base_url"))
    check("openai: claude gets neither ANTHROPIC_API_KEY nor the secret variable", claude.get("has_api_key") is False and claude.get("has_secret_env") is False, claude)
    check("openai: your own custom headers stay next to the secret", claude.get("custom_header_names") == ["X-Mcc-Proxy-Secret", "X-Team"], claude.get("custom_header_names"))

    no_secret = calls.get("no_secret", {})
    check("proxy: no secret -> 401", no_secret.get("status") == 401 and no_secret["body"]["error"]["type"] == "authentication_error", no_secret)
    check("proxy: wrong secret -> 401", calls.get("wrong_secret", {}).get("status") == 401, calls.get("wrong_secret"))
    unknown = calls.get("unknown_path", {})
    check("proxy: unknown path -> 404 in Anthropic's error shape", unknown.get("status") == 404 and unknown["body"]["type"] == "error" and unknown["body"]["error"]["type"] == "not_found_error", unknown)
    check("proxy: empty body -> 400", calls.get("empty_body", {}).get("status") == 400, calls.get("empty_body"))
    expect = calls.get("expect_continue", {})
    check("proxy: 'Expect: 100-continue' gets its go-ahead, then the answer", expect.get("interim", "").startswith("HTTP/1.1 100") and "Hello from the mock" in expect.get("response", ""), expect)

    ids = [model["id"] for model in calls.get("models", {}).get("body", {}).get("data", [])]
    check("openai: /v1/models lists claude and the provider's model", any(model.startswith("claude-") for model in ids) and "qwen" in ids, ids)

    message = calls.get("message", {})
    body = message.get("body", {})
    check("openai: the answer comes back as an Anthropic message", message.get("status") == 200 and body.get("type") == "message" and body["content"][0]["text"] == "Hello from the mock" and body["model"] == "qwen" and body["stop_reason"] == "end_turn" and body["usage"]["input_tokens"] == 11, message)

    stream = calls.get("stream", {})
    events = stream.get("events", [])
    check("openai stream: event order", [e["data"]["type"] for e in events] == [
        "message_start", "ping",
        "content_block_start", "content_block_delta", "content_block_delta", "content_block_delta", "content_block_delta", "content_block_stop",
        "content_block_start", "content_block_delta", "content_block_delta", "content_block_stop",
        "message_delta", "message_stop",
    ], [e["data"]["type"] for e in events])
    check("openai stream: content type", "text/event-stream" in str(stream.get("content_type")), stream.get("content_type"))
    words = [e for e in events if e["data"].get("delta", {}).get("type") == "text_delta"]
    check("openai stream: the text", "".join(e["data"]["delta"]["text"] for e in words) == "Hello from the mock", words)
    spread = words[-1]["at"] - words[0]["at"] if len(words) > 1 else 0
    check("openai stream: words arrive one by one, not all at the end (%.2fs apart)" % spread, spread > 0.6, spread)
    tools = [e["data"] for e in events if e["data"]["type"] == "content_block_start" and e["data"]["content_block"]["type"] == "tool_use"]
    arguments = "".join(e["data"]["delta"]["partial_json"] for e in events if e["data"].get("delta", {}).get("type") == "input_json_delta")
    check("openai stream: the tool call", len(tools) == 1 and tools[0]["index"] == 1 and tools[0]["content_block"]["name"] == "ls" and arguments == "{\"path\":\"/tmp\"}", (tools, arguments))
    end = [e["data"] for e in events if e["data"]["type"] == "message_delta"]
    check("openai stream: stop reason and token counts", len(end) == 1 and end[0]["delta"]["stop_reason"] == "tool_use" and end[0]["usage"] == {"input_tokens": 11, "output_tokens": 7}, end)

    count = calls.get("count_tokens", {})
    check("openai: count_tokens answers with an estimate", count.get("status") == 200 and count["body"]["input_tokens"] > 10, count)

    sent = MOCK.requests()
    chats = [request for request in sent if request["path"] == "/v1/chat/completions"]
    check("openai: count_tokens does not cost a completion", len(chats) == 3, [request["path"] for request in sent])
    check("openai: the provider gets its own key", chats and all(request["headers"].get("authorization") == "Bearer sk-openai-test" for request in chats), [request["headers"] for request in chats])
    leaks = [request for request in sent if "sk-user-own-key" in json.dumps(request) or "client-own-key" in json.dumps(request) or "x-mcc-proxy-secret" in request["headers"] or "x-api-key" in request["headers"]]
    check("openai: your Anthropic key, claude's key and the proxy secret never reach the provider", leaks == [], leaks)
    first = chats[0]["body"] if chats else {}
    check("openai: the request is translated (system first, every text block kept)", first.get("model") == "qwen" and first["messages"] == [
        {"role": "system", "content": "be brief"},
        {"role": "user", "content": "<reminder>\n\nsay hello"},
    ], first)
    check("openai: a streamed request asks for token counts", len(chats) > 1 and chats[1]["body"].get("stream_options") == {"include_usage": True}, chats[1]["body"] if len(chats) > 1 else None)
    check("openai: with a fixed model the provider is not asked for its list", [request for request in sent if request["path"] == "/v1/models"] == [], sent)


def test_provider_without_model():
    box = Sandbox("any-model")
    box.new_profiles("anyp")
    # No model, no key, and a slash at the end of the URL.
    box.write_provider("anyp", api_url=MOCK.url + "/v1/", api_key="", model=None, type="openai_compat")
    MOCK.forget()

    r = box.run("anyp", "--", "x", case="any_model")
    claude = r.claude or {}
    calls = claude.get("calls", {})
    check("no model: claude gets no --model", claude.get("argv") == ["x"], claude.get("argv"))
    broken = calls.get("broken_model", {})
    check("no model: the provider's error arrives in Anthropic's shape", broken.get("status") == 404 and broken.get("body") == {
        "type": "error", "error": {"type": "not_found_error", "message": "model 'broken' not found"},
    }, broken)
    check("no model: any other model id goes to the provider", calls.get("prefixed_model", {}).get("status") == 200, calls.get("prefixed_model"))
    sent = MOCK.requests()
    check("no key: no auth header is sent", len(sent) == 2 and all("authorization" not in request["headers"] for request in sent), [request["headers"] for request in sent])


def test_redirect():
    box = Sandbox("redirect")
    box.new_profiles("redir")
    box.write_provider("redir", api_url=MOCK.url + "/redir", api_key="sk-redir", model="qwen", type="openai_compat")
    MOCK.forget()

    r = box.run("redir", case="one_message")
    answer = (r.claude or {}).get("calls", {}).get("message", {})
    sent = MOCK.requests()
    check("redirect: followed, and the body is sent again", answer.get("status") == 200 and [request["path"] for request in sent] == ["/redir/chat/completions", "/v1/chat/completions"] and sent[1]["body"]["model"] == "qwen", (answer, [request["path"] for request in sent]))
    check("redirect: the same host keeps the key", len(sent) == 2 and sent[1]["headers"].get("authorization") == "Bearer sk-redir", sent)

    # A redirect can name any site. Your key must not follow it there.
    box.write_provider("redir", api_url=MOCK.url + "/away", api_key="sk-redir", model="qwen", type="openai_compat")
    MOCK.forget()
    r = box.run("redir", case="one_message")
    answer = (r.claude or {}).get("calls", {}).get("message", {})
    sent = MOCK.requests()
    check("redirect to another host: followed, with the body", answer.get("status") == 200 and [request["path"] for request in sent] == ["/away/chat/completions", "/v1/chat/completions"] and sent[0]["port"] != sent[1]["port"], (answer, sent))
    check("redirect to another host: the key stays behind", len(sent) == 2 and sent[0]["headers"].get("authorization") == "Bearer sk-redir" and "authorization" not in sent[1]["headers"], [request["headers"] for request in sent])

    box.write_provider("redir", api_url=MOCK.url + "/loop", api_key="sk-redir", model="qwen", type="openai_compat")
    MOCK.forget()
    r = box.run("redir", case="one_message")
    answer = (r.claude or {}).get("calls", {}).get("message", {})
    check("redirect without end: an error after a few tries, not a redirect for claude to follow", answer.get("status") == 502 and "TooManyRedirects" in json.dumps(answer.get("body")) and len(MOCK.requests()) == 4, (answer, len(MOCK.requests())))


def test_provider_faults():
    """A provider that misbehaves must give claude a clear error, never a crash or half an answer."""
    box = Sandbox("faults")
    box.new_profiles("anyp")
    box.write_provider("anyp", api_url=MOCK.url + "/v1", api_key="k", model=None, type="openai_compat")
    MOCK.forget()

    r = box.run("anyp", case="faults")
    calls = (r.claude or {}).get("calls", {})

    def error_text(name):
        return json.dumps(calls.get(name, {}).get("body", {}).get("error", {})) if isinstance(calls.get(name, {}).get("body"), dict) else ""

    def last_event(name):
        events = calls.get(name, {}).get("events") or [{"data": {}}]
        return events[-1]["data"]

    check("faults: mcc ends with 0", r.code == 0, r)
    for name in ("line_feed_head", "odd_head"):
        check("faults: a request with a broken head (%s) gets no answer" % name.replace("_", " "), calls.get(name, {}).get("response") == "", calls.get(name))
    # Zig's HTTP reader sees the end of this head on some CPUs only.
    # On the others it waits for more and the answer ends. Both are a clear 502.
    bad_head = error_text("bad_head")
    check("faults: a provider answer with a bad head -> 502", calls.get("bad_head", {}).get("status") == 502 and ("BadResponseHead" in bad_head or "HttpRequestTruncated" in bad_head), calls.get("bad_head"))

    limited = calls.get("rate_limit", {})
    check("faults: a rate limit keeps its status and message", limited.get("status") == 429 and limited.get("body") == {"type": "error", "error": {"type": "rate_limit_error", "message": "slow down"}}, limited)
    check("faults: a rate limit keeps the headers that say when to try again", limited.get("headers", {}).get("retry-after") == "7" and limited.get("headers", {}).get("x-should-retry") == "true", limited.get("headers"))

    check("faults: an error sent with status 200 -> 502 with the provider's words", calls.get("error_200", {}).get("status") == 502 and "quota exceeded" in error_text("error_200"), calls.get("error_200"))
    check("faults: an answer that stops half way -> 502", calls.get("short", {}).get("status") == 502, calls.get("short"))

    for name, words in (("cut_off", "cut off"), ("dropped", "connection to the provider was lost")):
        kinds = [event["data"]["type"] for event in calls.get(name, {}).get("events", [])]
        check("faults: a stream that is %s ends with an error event" % name.replace("_", " "), kinds[-1:] == ["error"] and "content_block_delta" in kinds and "message_stop" not in kinds and words in json.dumps(last_event(name)), calls.get(name))
    check("faults: plain JSON where a stream was asked for -> an error event with the provider's words", last_event("no_stream").get("type") == "error" and "streaming is not supported" in json.dumps(last_event("no_stream")), calls.get("no_stream"))

    for name in ("deep_content", "deep_tool_input", "deep_with_prefix"):
        check("faults: %s -> 400, not a crash" % name.replace("_", " "), calls.get(name, {}).get("status") == 400 and "nested too deep" in error_text(name), calls.get(name))
    check("faults: the proxy survived all of it", calls.get("still_alive", {}).get("status") == 200, calls.get("still_alive"))

    # The provider reset a connection in the middle of a request.
    # The next request must not pick that dead connection up again.
    box.write_provider("anyp", api_url=MOCK.url + "/flaky", api_key="k", model="qwen", type="openai_compat")
    r = box.run("anyp", case="flaky")
    calls = (r.claude or {}).get("calls", {})
    check("faults: a reset connection -> 502 for that request", calls.get("first", {}).get("status") == 502, calls.get("first"))
    check("faults: the request after a reset connection works", calls.get("second", {}).get("status") == 200, calls.get("second"))


def test_anthropic_provider():
    box = Sandbox("anthropic")
    box.new_profiles("anth")
    box.write_provider("anth", api_url=MOCK.url + "/anth", api_key="sk-anth", model="glm", type="anthropic_compat")
    MOCK.forget()

    r = box.run("anth", case="anthropic")
    calls = (r.claude or {}).get("calls", {})
    message = calls.get("message", {})
    check("anthropic: the answer passes through untouched", message.get("status") == 200 and message["body"]["content"][0]["text"] == "anthropic-compat ok", message)
    check("anthropic: every response header passes through (%s)" % message.get("header_count"), message.get("header_count", 0) >= 41, message.get("header_count"))
    events = calls.get("stream", {}).get("events", [])
    spread = events[-2]["at"] - events[0]["at"] if len(events) > 2 else 0
    check("anthropic stream: events arrive one by one (%.2fs apart)" % spread, len(events) == 5 and spread > 0.6, (len(events), spread))
    check("anthropic: count_tokens uses the provider's own endpoint", calls.get("count_tokens", {}).get("body") == {"input_tokens": 42}, calls.get("count_tokens"))

    sent = MOCK.requests()
    check("anthropic: the paths, with the query", [request["path"] for request in sent] == ["/anth/v1/messages?beta=true", "/anth/v1/messages", "/anth/v1/messages/count_tokens", "/anth/v1/messages"], [request["path"] for request in sent])
    check("anthropic: the provider's key as Bearer", sent and all(request["headers"].get("authorization") == "Bearer sk-anth" for request in sent), [request["headers"] for request in sent])
    check("anthropic: claude's beta header goes along", sent and all(request["headers"].get("anthropic-beta") == "smoke-beta" for request in sent), [request["headers"] for request in sent])
    check("anthropic: a version header, claude's own when it sent one", [request["headers"].get("anthropic-version") for request in sent] == ["2023-06-01"] * 3 + ["2099-01-01"], [request["headers"].get("anthropic-version") for request in sent])
    check("anthropic: claude's key and the proxy secret are not sent", all("x-api-key" not in request["headers"] and "x-mcc-proxy-secret" not in request["headers"] for request in sent), [request["headers"] for request in sent])

    # No fixed model: the proxy asks the provider what it has.
    box.new_profiles("anth-any")
    box.write_provider("anth-any", api_url=MOCK.url + "/anth/", api_key="sk-anth", model=None, type="anthropic_compat")
    MOCK.forget()
    r = box.run("anth-any", case="models")
    ids = [model["id"] for model in (r.claude or {}).get("calls", {}).get("models", {}).get("body", {}).get("data", [])]
    sent = MOCK.requests()
    check("anthropic: the model list comes from the provider's /v1/models", "glm" in ids and "glm-air" in ids and [request["path"] for request in sent] == ["/anth/v1/models"] and sent[0]["headers"].get("authorization") == "Bearer sk-anth", (ids, sent))
    check("anthropic: a Claude model of a provider without a fixed model is not listed as the provider's (it goes to Anthropic)", "claude-via-gateway" not in ids and len(ids) == len(set(ids)), ids)

    # A gateway that serves a Claude model. The user named it as the model, so it goes there,
    # and not around the gateway to Anthropic.
    box.new_profiles("anth-claude")
    box.write_provider("anth-claude", api_url=MOCK.url + "/anth", api_key="sk-anth", model="claude-sonnet-4-6", type="anthropic_compat")
    MOCK.forget()
    r = box.run("anth-claude", case="claude_model", env={"SMOKE_MODEL": "claude-sonnet-4-6"})
    sent = MOCK.requests()
    check("anthropic: a Claude model that is the provider's own model goes to the provider", [request["path"] for request in sent] == ["/anth/v1/messages?beta=true"] and sent[0]["headers"].get("authorization") == "Bearer sk-anth", (sent, r))
    MOCK.forget()
    r = box.run("anth-claude", case="claude_model")
    answer = (r.claude or {}).get("calls", {}).get("message", {})
    check("anthropic: every other Claude model still goes to Anthropic", MOCK.requests() == [] and answer.get("status") == 502, (MOCK.requests(), answer))
    r = box.run("anth-claude", case="models")
    listed = (r.claude or {}).get("calls", {}).get("models", {}).get("body", {}).get("data", [])
    check("anthropic: the model list has that model once, as the provider's", [model.get("owned_by") for model in listed if model.get("id") == "claude-sonnet-4-6"] == ["provider"] and len(listed) == 3, listed)

    # The provider says 500 bytes, sends a few, and hangs up.
    MOCK.forget()
    r = box.run("anth-any", case="anthropic_short")
    short = (r.claude or {}).get("calls", {}).get("short", {})
    check("anthropic: an answer that stops half way reached the provider", [request["path"] for request in MOCK.requests()] == ["/anth/v1/messages"], MOCK.requests())
    check("anthropic: an answer that stops half way is not passed off as whole", "exception" in short and "body" not in short, short)


def test_own_gateway():
    """Claude models go to the user's own ANTHROPIC_BASE_URL, like a company gateway."""
    box = Sandbox("gateway")
    box.new_profiles("work")
    box.write_provider("work", api_url=MOCK.url + "/v1", api_key="provider-key", model="qwen", type="openai_compat")
    gateway = {"ANTHROPIC_BASE_URL": MOCK.url + "/anth/", "ANTHROPIC_CUSTOM_HEADERS": "X-Team: blue"}

    # First learn where a Claude model would go, without sending one.
    r = box.run("--verbose", "work", case="one_message", env=gateway)
    goes_to_mock = "claude models go to %s/anth\n" % MOCK.url in r.err
    check("gateway: Claude models go to the user's own ANTHROPIC_BASE_URL", goes_to_mock, r)
    check("gateway: claude itself still talks to the proxy", r.claude is not None and r.claude["base_url"] not in (None, gateway["ANTHROPIC_BASE_URL"]), r)
    if not goes_to_mock:
        return

    MOCK.forget()
    r = box.run("work", case="claude_model", env=gateway)
    sent = MOCK.requests()
    headers = sent[0]["headers"] if sent else {}
    answer = ((r.claude or {}).get("calls", {}).get("message") or {})
    check("gateway: the request arrives with its path and query", [request["path"] for request in sent] == ["/anth/v1/messages?beta=true"], sent)
    check("gateway: it keeps claude's own login and headers", headers.get("x-api-key") == "client-own-key" and headers.get("x-team") == "blue" and headers.get("anthropic-beta") == "smoke-beta", headers)
    check("gateway: it does not get the proxy secret", "x-mcc-proxy-secret" not in headers, headers)
    check("gateway: the answer comes back untouched", answer.get("status") == 200 and answer.get("body", {}).get("content", [{}])[0].get("text") == "anthropic-compat ok", answer)

    # Claude Code prefers a value from settings.json. Then our proxy is skipped, so say it.
    warning = "settings.json sets ANTHROPIC_BASE_URL"
    check("settings: no warning without an env block", warning not in r.err, r)
    write(os.path.join(box.claude_dir, "settings.json"), json.dumps({"env": {"ANTHROPIC_BASE_URL": "https://gateway.example"}}))
    r = box.run("work", case="one_message")
    check("settings: a warning when settings.json sets its own ANTHROPIC_BASE_URL", warning in r.err and r.code == 0, r)
    write(os.path.join(box.claude_dir, "settings.json"), "{}")

    # A body mcc cannot read has no model, so mcc cannot know where it belongs.
    # It must answer itself. Here a wrong guess would only reach the mock.
    MOCK.forget()
    r = box.run("work", case="unreadable", env=gateway)
    calls = (r.claude or {}).get("calls", {})
    for name in ("not_json", "not_an_object", "cut_short"):
        answer = calls.get(name, {})
        check("unreadable body (%s): 400 from mcc itself" % name.replace("_", " "), answer.get("status") == 400 and "mcc could not read the request" in json.dumps(answer.get("body")), answer)
    check("unreadable body: nothing is sent anywhere", MOCK.requests() == [], MOCK.requests())

    # A secret that an older mcc left in the headers is not sent on, to nobody.
    old_session = {"ANTHROPIC_BASE_URL": MOCK.url + "/anth", "ANTHROPIC_CUSTOM_HEADERS": "X-Team: blue\nX-Mcc-Proxy-Secret: outer-secret"}
    MOCK.forget()
    r = box.run("work", case="claude_model", env=old_session)
    box.run("work", case="one_message", env=old_session)
    sent = MOCK.requests()
    check("a proxy secret of another session never leaves mcc", len(sent) == 2 and all("x-mcc-proxy-secret" not in request["headers"] for request in sent) and sent[0]["headers"].get("x-team") == "blue", sent)


def test_global_provider():
    box = Sandbox("global")
    box.new_profiles("plain", "own")
    box.write_provider(None, api_url=MOCK.url + "/v1", api_key="sk-global", model="qwen", type="openai_compat")
    box.write_provider("own", api_url=MOCK.url + "/v1", api_key="sk-own", model="llama", type="openai_compat")

    r = box.run("--", "y", case="one_message")
    claude = r.claude or {}
    check("global provider: the default profile uses it", claude.get("argv") == ["--model", "qwen", "y"] and claude.get("config_dir") is None and claude["calls"]["message"]["status"] == 200, r)
    r = box.run("plain")
    check("global provider: a profile without its own uses it", r.claude and r.claude["argv"] == ["--model", "qwen"] and r.claude["base_url"], r)
    r = box.run("own")
    check("global provider: a profile's own provider wins", r.claude and r.claude["argv"] == ["--model", "llama"], r)

    # A file with only empty values means "use the default", like the UI says.
    box.write_provider("own", api_url=None, api_key="", model=None, type="openai_compat")
    r = box.run("own")
    check("global provider: an empty provider file inherits", r.claude and r.claude["argv"] == ["--model", "qwen"], r)


def test_loud_failures():
    box = Sandbox("failures")
    box.new_profiles("broken")
    write(box.provider_path("broken"), "{ nope")

    r = box.run("broken")
    check("a broken provider.json stops the launch", r.code == 1 and "provider config" in r.err and r.claude is None, r)

    # The most likely typing mistake: no http:// in front.
    box.write_provider("broken", api_url="localhost:11434/v1", model="qwen", type="openai_compat")
    r = box.run("broken")
    check("an API URL without http:// stops the launch, with the reason", r.code == 1 and "must start with http:// or https://" in r.err and r.claude is None, r)
    box.write_provider("broken", api_url=MOCK.url + "/v1", model="qwen", type="openai")
    r = box.run("broken")
    check("an unknown provider type stops the launch", r.code == 1 and "UnknownProviderType" in r.err and r.claude is None, r)
    # A key with a line break would become a second header line.
    box.write_provider("broken", api_url=MOCK.url + "/v1", api_key="k\r\nX-Evil: 1", model="qwen", type="openai_compat")
    r = box.run("broken")
    check("a line break inside a value stops the launch", r.code == 1 and "line break" in r.err and r.claude is None, r)
    write(box.provider_path("broken"), json.dumps({"api_url": MOCK.url + "/v1", "api_key": 12345, "model": "qwen", "type": "openai_compat"}))
    r = box.run("broken")
    check("a value that is not text stops the launch", r.code == 1 and "InvalidProviderConfig" in r.err and r.claude is None, r)
    box.write_provider("broken", api_url=MOCK.url.replace("http://", "HTTP://") + "/v1", model="qwen", type="openai_compat")
    r = box.run("broken")
    check("an API URL with HTTP:// in capitals stops the launch", r.code == 1 and "must start with http:// or https://" in r.err and r.claude is None, r)
    r = box.run("__proxy__")
    check("the proxy refuses to run without its secret", r.code == 1 and "MCC_PROXY_SECRET" in r.err, r)

    # A dir we cannot write to: one clear line that names the dir, not a stack trace.
    if os.geteuid() != 0:  # root can write everywhere
        os.chmod(box.profiles, 0o500)
        try:
            r = box.run("new", "nowrite")
        finally:
            os.chmod(box.profiles, 0o700)
        check("new: a profiles dir that cannot be written to gives one clear line", r.code == 1 and "could not create profile 'nowrite' in " + box.profiles + " (AccessDenied)" in r.err and len(r.err.strip().splitlines()) == 1, r)


# ─── The web UI ──────────────────────────────────────────────────────────────


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def test_ui():
    box = Sandbox("ui")
    box.new_profiles("work", "plain", "broken")
    box.write_provider("work", api_url=MOCK.url + "/v1", api_key="k", model="qwen", type="openai_compat")
    write(box.provider_path("broken"), "{ nope")
    # A dir that is not a profile. The UI must not offer it.
    os.makedirs(box.profile_path("not a profile"))
    plain_provider = box.provider_path("plain")
    global_provider = box.provider_path(None)

    port = free_port()
    base = "http://127.0.0.1:%d" % port
    token = ""

    def http(method, path, body=None, headers=None, with_token=True):
        """One request to the UI server. Returns (status, body as JSON or as text, headers)."""
        data = json.dumps(body).encode() if isinstance(body, dict) else body
        all_headers = {"X-Mcc-Token": token} if with_token else {}
        all_headers.update(headers or {})
        request = urllib.request.Request(base + path, data=data, method=method, headers=all_headers)
        try:
            with urllib.request.urlopen(request, timeout=15) as response:
                status, text, got_headers = response.status, response.read().decode(), response.headers
        except urllib.error.HTTPError as error:
            status, text, got_headers = error.code, error.read().decode(), error.headers
        got_headers = {name.lower(): value for name, value in got_headers.items()}
        try:
            return status, json.loads(text), got_headers
        except ValueError:
            return status, text, got_headers

    server = box.start("ui", "--port", str(port))
    try:
        # mcc opens the browser once the server listens. The fake browser writes the link down.
        check("ui: the server starts and opens the browser", wait_until(lambda: read(box.open_log)))
        link = (read(box.open_log) or "").strip()
        token = link.partition("#token=")[2]
        check("ui: the link holds a token for this run", link.startswith(base + "/#token=") and len(token) >= 32, link)
        # The UI runs for hours. The program that opened the browser must not stay in the process list.
        check("ui: the browser opener is gone when it is done", wait_until(lambda: not children(server.pid), 5), children(server.pid))

        status, page, headers = http("GET", "/", with_token=False)
        check("ui: the page is served", status == 200 and "<html" in str(page).lower(), status)
        check("ui: the page cannot be shown inside another site's frame", headers.get("x-frame-options") == "DENY" and "frame-ancestors 'none'" in headers.get("content-security-policy", ""), headers)
        check("ui: the token is not inside the page", token not in str(page), "the page holds the token")

        # Only someone who has the link may read or change API keys.
        status, got, _ = http("GET", "/api/profiles", with_token=False)
        check("ui: no token -> 403", status == 403 and "error" in got, (status, got))
        status, got, _ = http("GET", "/api/provider?name=work", headers={"X-Mcc-Token": "0" * len(token)})
        check("ui: a wrong token -> 403, and no key in the answer", status == 403 and "api_key" not in json.dumps(got), (status, got))
        status, got, _ = http("POST", "/api/provider?name=plain", {"api_url": "http://evil"}, headers={"Origin": "http://evil.example"}, with_token=False)
        check("ui: another site cannot save (it has no token)", status == 403 and not os.path.exists(plain_provider), (status, got))
        status, got, headers = http("OPTIONS", "/api/provider?name=plain", headers={"Origin": "http://evil.example", "Access-Control-Request-Headers": "x-mcc-token"}, with_token=False)
        check("ui: a browser's question 'may another site send the token?' gets no yes", status >= 400 and "access-control-allow-origin" not in headers, (status, headers))
        status, got, _ = http("GET", "/api/profiles", headers={"Host": "evil.example:%d" % port})
        check("ui: a foreign Host header -> 403 (DNS rebinding)", status == 403, (status, got))
        status, got, _ = http("GET", "/", headers={"Host": "evil.example"})
        check("ui: a foreign Host header -> 403 for the page too", status == 403, status)

        status, got, headers = http("GET", "/api/provider?name=work")
        check("ui: read a provider", status == 200 and got == {"api_url": MOCK.url + "/v1", "api_key": "k", "model": "qwen", "type": "openai_compat"}, got)
        check("ui: an answer with an API key is not stored by the browser", headers.get("cache-control") == "no-store" and headers.get("x-content-type-options") == "nosniff", headers)
        status, profiles, _ = http("GET", "/api/profiles")
        check("ui: profiles, and which have their own provider", status == 200 and profiles == [
            {"name": "broken", "hasProvider": False},
            {"name": "plain", "hasProvider": False},
            {"name": "work", "hasProvider": True},
        ], (status, profiles))
        status, got, _ = http("GET", "/api/provider?name=plain")
        check("ui: no provider -> an empty form", status == 200 and got == EMPTY_FORM, (status, got))
        status, got, _ = http("GET", "/api/provider?name=broken")
        check("ui: a broken file -> an empty form that says so, not a dead connection", status == 200 and got == dict(EMPTY_FORM, broken=True), (status, got))
        status, got, _ = http("GET", "/api/provider?name=Work")
        check("ui: 'Work' is not the profile 'work', also on a disk that does not care", status == 404 and "api_key" not in json.dumps(got), (status, got))

        saved = {"api_url": "http://x/v1", "api_key": "k\"ey", "model": None, "type": "anthropic_compat"}
        status, got, _ = http("POST", "/api/provider?name=plain", saved)
        check("ui: save, also without a model", status == 200 and got == {"ok": True} and os.path.exists(plain_provider), (status, got))
        check("ui: the saved file is private (0600)", os.path.exists(plain_provider) and stat.S_IMODE(os.stat(plain_provider).st_mode) == 0o600)
        status, got, _ = http("GET", "/api/provider?name=plain")
        check("ui: read back what was saved", got == saved, got)
        status, got, _ = http("POST", "/api/provider?name=plain", dict(EMPTY_FORM, type="openai_compat"))
        check("ui: saving an empty form removes the file", status == 200 and not os.path.exists(plain_provider), (status, got))
        status, got, _ = http("POST", "/api/provider?name=default", {"api_url": "http://g/v1", "api_key": None, "model": "m", "type": "openai_compat"})
        check("ui: 'default' is the global provider", status == 200 and os.path.exists(global_provider), (status, got))
        status, got, _ = http("DELETE", "/api/provider?name=default")
        check("ui: delete", status == 200 and got == {"ok": True} and not os.path.exists(global_provider), (status, got))
        status, got, _ = http("DELETE", "/api/provider?name=default")
        check("ui: deleting twice is fine", status == 200, (status, got))

        status, got, _ = http("POST", "/api/provider?name=ghost", {"api_url": "http://x"})
        check("ui: an unknown profile -> 404, and nothing is created", status == 404 and "error" in got and not os.path.exists(box.profile_path("ghost")), (status, got))
        status, got, _ = http("GET", "/api/provider?name=..%2F..%2Fx")
        check("ui: a bad profile name -> 400", status == 400 and "error" in got, (status, got))
        status, got, _ = http("POST", "/api/provider?name=plain", b"{ nope")
        check("ui: invalid JSON -> 400", status == 400 and got == {"error": "invalid JSON"}, (status, got))
        status, got, _ = http("POST", "/api/provider?name=plain", b"[1]")
        check("ui: JSON that is not an object -> 400", status == 400, (status, got))
        for what, bad in (
            ("an API URL without http://", {"api_url": "localhost:11434/v1", "model": "m", "type": "openai_compat"}),
            ("an API URL with HTTP:// in capitals", {"api_url": "HTTP://x/v1", "type": "openai_compat"}),
            ("a key with a line break", {"api_url": "http://x/v1", "api_key": "k\r\nX-Evil: 1", "type": "openai_compat"}),
            ("a key that is a number", {"api_url": "http://x/v1", "api_key": 12345, "type": "openai_compat"}),
            ("an unknown API format", {"api_url": "http://x/v1", "type": "openai"}),
        ):
            status, got, _ = http("POST", "/api/provider?name=plain", bad)
            check("ui: %s -> 400 with the reason, and nothing is saved" % what, status == 400 and len(got.get("error", "")) > 5 and not os.path.exists(plain_provider), (status, got))
        status, got, _ = http("POST", "/api/provider?name=plain", b"x" * (70 * 1024))
        check("ui: a body that is too big -> 400", status == 400, (status, got))
        status, got, _ = http("GET", "/nope")
        check("ui: an unknown path -> 404", status == 404, status)

        # The "Fetch Models" button sends the form as it is, saved or not.
        MOCK.forget()
        status, got, _ = http("POST", "/api/fetch-models", {"api_url": MOCK.url + "/v1/", "api_key": "k 1+", "model": None, "type": "openai_compat"})
        sent = MOCK.requests()
        check("ui: fetch models", status == 200 and got == ["qwen", "llama"], (status, got))
        check("ui: fetch models sends the key as it is", [request["path"] for request in sent] == ["/v1/models"] and sent[0]["headers"].get("authorization") == "Bearer k 1+", sent)
        MOCK.forget()
        status, got, _ = http("POST", "/api/fetch-models", {"api_url": MOCK.url + "/anth", "api_key": None, "type": "anthropic_compat"})
        sent = MOCK.requests()
        check("ui: fetch models from an Anthropic-style provider", status == 200 and got == ["glm", "glm-air", "claude-via-gateway"] and [request["path"] for request in sent] == ["/anth/v1/models"] and "authorization" not in sent[0]["headers"], (status, got, sent))
        status, got, _ = http("POST", "/api/fetch-models", {"api_url": NOWHERE + "/v1", "type": "openai_compat"})
        check("ui: fetch models from a dead URL -> an error with the reason", status == 502 and "ConnectionRefused" in got.get("error", ""), (status, got))
        status, got, _ = http("POST", "/api/fetch-models", {"api_url": None, "type": "openai_compat"})
        check("ui: fetch models without a URL -> an error", status == 400 and "error" in got, (status, got))
        status, got, _ = http("POST", "/api/fetch-models", {"api_url": "localhost:11434/v1", "type": "openai_compat"})
        check("ui: fetch models from a URL without http:// -> the reason", status == 400 and "http://" in got.get("error", ""), (status, got))
        status, got, _ = http("GET", "/api/fetch-models?url=" + urllib.parse.quote(MOCK.url + "/v1", safe=""))
        check("ui: a key never travels in a link (the old GET form is gone)", status == 404, (status, got))

        # Two servers on one port would each get a part of the requests.
        second = box.start("ui", "--port", str(port))
        try:
            code = second.wait(timeout=15)
        except subprocess.TimeoutExpired:
            code = "still running"
            second.kill()
            second.wait(timeout=10)
        check("ui: a second server on the same port is refused", code == 1, code)
        # `start` removed the first server's line from the log.
        check("ui: the refused one opened no browser", read(box.open_log) is None, read(box.open_log))
        status, got, _ = http("GET", "/api/profiles")
        check("ui: the first server still answers", status == 200, (status, got))
    finally:
        server.terminate()
        server.wait(timeout=10)

    # A machine with no program to open a browser. The server runs anyway, and the user opens the link.
    port = free_port()
    base = "http://127.0.0.1:%d" % port
    server = box.start("ui", "--port", str(port), env={"PATH": "/nonexistent"})
    try:
        def answers():
            try:
                return http("GET", "/", with_token=False)[0] == 200
            except OSError:
                return False
        check("ui: no program to open a browser -> the server still runs", wait_until(answers), server.poll())
        check("ui: and the failed start leaves no dead process behind", wait_until(lambda: not children(server.pid), 5), children(server.pid))
    finally:
        server.terminate()
        server.wait(timeout=10)


# ─── Update and uninstall ────────────────────────────────────────────────────


def test_update_command():
    box = Sandbox("update", own_binary=True)

    r = box.run("update", env={"SMOKE_LATEST": VERSION})
    check("update: already up to date -> nothing is installed", r.code == 0 and "already up to date" in r.err and r.installer is None, r)
    r = box.run("update", env={"SMOKE_LATEST": "0.0.1"})
    check("update: an older release is not installed", r.code == 0 and r.installer is None, r)
    r = box.run("update", "--force", env={"SMOKE_LATEST": VERSION})
    check("update --force: reinstalls, into the dir of the running binary", r.code == 0 and r.installer == "%s|%s" % (VERSION, box.install_dir), r)
    r = box.run("update", env={"SMOKE_LATEST": "99.1.0"})
    check("update: a newer release -> the installer gets that version", r.code == 0 and r.installer == "99.1.0|" + box.install_dir, r)
    check("update: what the installer says goes to stderr, like mcc's own messages", "==> fake installer" in r.err and r.out == "", r)
    r = box.run("update", env={"SMOKE_LATEST": "99.1.0", "SMOKE_INSTALL_EXIT": "3"})
    check("update: the installer's exit code is passed on", r.code == 3, r)
    r = box.run("update", env={"SMOKE_LATEST": "99.1.0", "SMOKE_DOWNLOAD_FAIL": "1"})
    check("update: a failed download is a failed update", r.code != 0 and r.installer is None, r)
    check("update: one download tool is tried, not curl and then wget", "curl" in r.curl and "wget" not in r.curl, r.curl)
    r = box.run("update", env={"SMOKE_API_FAIL": "1"})
    check("update: version unknown -> the latest release is installed anyway", r.code == 0 and r.installer == "|" + box.install_dir and "could not determine" in r.err, r)
    r = box.run("update", env={"SMOKE_API_FAIL": "1", "MCC_VERSION": "0.0.1"})
    check("update: an MCC_VERSION left in the shell does not pick an old release", r.code == 0 and r.installer == "|" + box.install_dir, r)

    # A machine with wget and no curl.
    only_wget = os.path.join(box.home, "only-wget")
    os.makedirs(only_wget)
    os.symlink(BASH, os.path.join(only_wget, "bash"))
    os.symlink(os.path.join(FAKE_BIN, "curl"), os.path.join(only_wget, "wget"))
    r = box.run("update", env={"SMOKE_LATEST": "99.1.0", "PATH": only_wget})
    check("update: without curl, wget does both downloads", r.code == 0 and r.installer == "99.1.0|" + box.install_dir and r.curl.count("wget ") == 2 and "curl" not in r.curl, r)

    # The installer replaces a binary called "mcc". It cannot update a copy with another name.
    mcc, box.mcc = box.mcc, shutil.copy(box.mcc, os.path.join(box.install_dir, "mcc-dev"))
    r = box.run("update", env={"SMOKE_LATEST": "99.1.0"})
    check("update: a binary with another name is not 'updated' by a second copy next to it", r.code == 1 and "mcc-dev" in r.err and r.installer is None, r)
    box.set_update_cache(time.time(), "99.1.0")
    r = box.run_in_terminal("y\n", {"SMOKE_LATEST": "99.1.0"})
    check("notice: such a binary is told about the update, and not asked", "[y/N]" not in r.text and "update available" in r.text and "mcc update" not in r.text and r.installer is None and r.claude is not None, r)
    box.mcc = mcc

    # Homebrew keeps its binaries in a "Cellar". Only brew may replace them.
    brewed = os.path.join(box.home, "Cellar", "mcc", "1.0", "bin")
    os.makedirs(brewed)
    mcc, box.mcc = box.mcc, shutil.copy(box.mcc, os.path.join(brewed, "mcc"))
    r = box.run("update", env={"SMOKE_LATEST": "99.1.0"})
    check("update: a Homebrew install is left to brew", r.code == 0 and "brew upgrade mcc" in r.err and r.installer is None, r)
    r = box.run_in_terminal("y\n", {"SMOKE_LATEST": "99.1.0"})
    check("notice: a Homebrew install gets the brew command, and no question", "[y/N]" not in r.text and "brew upgrade mcc" in r.text and r.installer is None and r.claude is not None, r)
    box.mcc = mcc


def test_update_notice():
    box = Sandbox("notice")
    os.remove(box.update_cache)

    def cache():
        return (read(box.update_cache) or "").split("\n")

    r = box.run(env={"SMOKE_LATEST": "99.2.0"})
    check("notice: the first run asks GitHub once and remembers the answer", "api.github.com" in r.curl and len(cache()) >= 3 and cache()[1] == "99.2.0" and abs(int(cache()[0]) - time.time()) < 60, (r.curl, cache()))
    check("notice: no terminal -> one line, no question, claude still starts", r.code == 0 and "update available: v%s -> v99.2.0" % VERSION in r.err and r.claude is not None and r.installer is None, r)
    r = box.run(env={"SMOKE_LATEST": "99.3.0"})
    check("notice: a second run the same day does not ask GitHub again", r.curl == "" and "v99.2.0" in r.err and r.claude is not None, r)

    # The cache format of older versions: two lines.
    write(box.update_cache, "1000\n0.0.1")
    r = box.run(env={"SMOKE_LATEST": VERSION})
    check("notice: an old cache file is read and refreshed", "api.github.com" in r.curl and cache()[1] == VERSION and "update available" not in r.err and r.claude is not None, (r, cache()))

    box.set_update_cache(1000, "99.9.9")
    r = box.run(env={"SMOKE_API_FAIL": "1"})
    check("notice: offline -> quiet, and claude starts", r.code == 0 and r.claude is not None and "update available" not in r.err, r)
    r = box.run(env={"SMOKE_LATEST": "99.9.9"})
    check("notice: offline is remembered for the day too", r.curl == "" and r.claude is not None, r)

    write(box.update_cache, "garbage\n\n")
    r = box.run(env={"SMOKE_LATEST": VERSION})
    check("notice: a damaged cache file is no problem", r.code == 0 and r.claude is not None, r)
    write(box.update_cache, "-9223372036854775808\n99.9.9\n-9223372036854775808\n")
    r = box.run(env={"SMOKE_LATEST": VERSION})
    check("notice: also not one with impossible times in it", r.code == 0 and r.claude is not None, r)

    # GitHub does not answer. mcc must give up after a few seconds and start claude.
    os.remove(box.update_cache)
    began = time.monotonic()
    r = box.run(env={"SMOKE_API_HANG": "1"})
    check("notice: a check that hangs does not hold up the launch", r.code == 0 and r.claude is not None and time.monotonic() - began < 12, (time.monotonic() - began, r))


def test_update_question():
    box = Sandbox("question", own_binary=True)
    newer = {"SMOKE_LATEST": "99.5.0"}
    question = "Update mcc v%s -> v99.5.0 now? [y/N]" % VERSION

    box.set_update_cache(time.time(), "99.5.0")
    r = box.run_in_terminal("n\n", newer)
    declined_at = (read(box.update_cache) or "").split("\n")[2]
    check("question: asked in a terminal. 'n' starts claude and is remembered", r.code == 0 and question in r.err and r.installer is None and r.claude is not None and abs(int(declined_at) - time.time()) < 60, r)
    check("question: it is not written to stdout, which can be a pipe", r.out == "", r)
    r = box.run_in_terminal("y\n", newer)
    check("question: after a 'no' it is not asked again that day", "[y/N]" not in r.text and "update available" in r.text and r.claude is not None and r.installer is None, r)

    asked_two_days_ago = time.time() - 2 * DAY
    box.set_update_cache(time.time(), "99.5.0", declined_at=asked_two_days_ago)
    r = box.run_in_terminal("y\n", newer, stderr_to_file=True)
    check("question: not asked when the user could not see it (stderr is not the terminal)", "[y/N]" not in r.text and "update available" in r.err and r.installer is None and r.claude is not None, r)

    box.set_update_cache(time.time(), "99.5.0", declined_at=asked_two_days_ago)
    r = box.run_in_terminal("\n", newer)
    check("question: just Enter means no", question in r.text and r.installer is None and r.claude is not None, r)

    box.set_update_cache(time.time(), "99.5.0", declined_at=asked_two_days_ago)
    r = box.run_in_terminal("y\n", dict(newer, SMOKE_INSTALL_EXIT="4"))
    check("question: a failed install does not block the launch", r.code == 0 and "update failed" in r.text and r.claude is not None, r)

    box.set_update_cache(time.time(), "99.5.0", declined_at=asked_two_days_ago)
    r = box.run_in_terminal("y\n", newer)
    check("question: 'y' installs and stops. claude is not started", r.code == 0 and r.installer == "99.5.0|" + box.install_dir and r.claude is None and "Run the command again" in r.text, r)
    check("question: the installer does not write to stdout either. That can be a pipe to another program", r.out == "" and "==> fake installer" in r.text, r)

    # The answer is the first line only. More lines can come in one go, from a paste or a script.
    box.set_update_cache(time.time(), "99.5.0", declined_at=asked_two_days_ago)
    r = box.run_in_terminal("\ny\n", newer)
    check("question: Enter and then 'y' on the next line is still a no", r.installer is None and r.claude is not None, r)


def test_uninstall():
    box = Sandbox("uninstall", own_binary=True)
    box.new_profiles("work")
    settings = os.path.join(box.claude_dir, "settings.json")

    r = box.run("uninstall")
    check("uninstall: no answer -> cancelled, nothing is removed", r.code == 0 and "cancelled" in r.err and os.path.isdir(box.data) and os.path.exists(box.mcc), r)
    r = box.run("uninstall", stdin="n\n")
    check("uninstall: 'n' -> cancelled", "cancelled" in r.err and os.path.isdir(box.data) and os.path.exists(box.mcc), r)
    check("uninstall: it says what it will remove before it asks", box.data in r.err and box.mcc in r.err and "Continue? [y/N]" in r.err and r.out == "", r)
    r = box.run("uninstall", stdin="\ny\n")
    check("uninstall: the answer is the first line only", "cancelled" in r.err and os.path.isdir(box.data) and os.path.exists(box.mcc), r)

    # claude still writes into its profile while it runs.
    running_profile = box.start("work", case="hold")
    try:
        check("uninstall: (a profile is running)", started_pids(box) != (0, 0))
        r = box.run("uninstall", "--yes")
        check("uninstall: refused while a profile runs", r.code == 1 and "'work' is running" in r.err and os.path.isdir(box.profile_path("work")) and os.path.exists(box.mcc), r)
    finally:
        write(box.record + ".release", "")
    check("uninstall: (the profile ends)", running_profile.wait(timeout=40) == 0)

    r = box.run("uninstall", stdin="y\n")
    check("uninstall: 'y' removes the data and the binary", r.code == 0 and not os.path.exists(box.data) and not os.path.exists(box.mcc) and "mcc uninstalled" in r.err, r)
    check("uninstall: ~/.claude is not touched", read(settings) == "{}")

    # The data dir is a link to another disk. Only the link can go, and the user must hear that.
    box = Sandbox("uninstall-link", own_binary=True)
    box.new_profiles("work")
    elsewhere = os.path.join(box.home, "other-disk")
    os.rename(box.data, elsewhere)
    os.symlink(elsewhere, box.data)
    r = box.run("uninstall", "--yes")
    check("uninstall: of a linked data dir only the link is removed", r.code == 0 and not os.path.lexists(box.data) and os.path.isdir(os.path.join(elsewhere, "profiles", "work")), r)
    check("uninstall: and mcc says where the profiles still are", elsewhere in r.err and "still" in r.err, r)

    # Only the profiles dir is a link. What it points at holds the API keys, and it stays.
    box = Sandbox("uninstall-profiles-link", own_binary=True)
    box.new_profiles("work")
    elsewhere = os.path.join(box.home, "other-disk")
    os.rename(box.profiles, elsewhere)
    os.symlink(elsewhere, box.profiles)
    r = box.run("uninstall", "--yes")
    check("uninstall: a linked profiles dir stays, and mcc says so before and after",
          r.code == 0 and not os.path.lexists(box.data) and os.path.isdir(os.path.join(elsewhere, "work")) and "kept:   " + elsewhere in r.err and elsewhere + " is still there" in r.err, r)

    # A profile on a disk that is not plugged in. Its data is out of reach, and it stays.
    box = Sandbox("uninstall-unplugged", own_binary=True)
    box.new_profiles("work")
    gone = os.path.join(box.home, "unplugged-disk", "ext")
    os.symlink(gone, box.profile_path("ext"))
    r = box.run("uninstall", "--yes")
    check("uninstall: a profile on a missing disk is named as kept, before and after", r.code == 0 and "kept:   " + gone + " " in r.err and gone + " is still there" in r.err, r)

    # Links that the user made between profiles, and one that leaves the data dir by a relative path.
    box = Sandbox("uninstall-inner-links", own_binary=True)
    box.new_profiles("a", "b", "c")
    outside = os.path.join(box.home, "outside-data")
    os.makedirs(outside)
    for name, target in (("b", "../a/config"), ("c", "../../../outside-data")):
        shutil.rmtree(box.profile_path(name, "config"))
        os.symlink(target, box.profile_path(name, "config"))
    os.symlink("a", box.profile_path("alias"))  # a second name for profile a
    r = box.run("uninstall", "--yes")
    check("uninstall: two names for one profile dir do not look like a running profile", r.code == 0 and not os.path.lexists(box.data), r)
    check("uninstall: a link that ends inside the data dir is not called kept", r.code == 0 and "a/config" not in r.err, r)
    check("uninstall: a kept dir is named by its full path", "kept:   " + outside + " " in r.err and outside + " is still there" in r.err and os.path.isdir(outside), r)

    # A profile that is made and started while the question is still open.
    box = Sandbox("uninstall-late", own_binary=True)
    box.new_profiles("work")
    asking = subprocess.Popen([box.mcc, "uninstall"], env=box._env("", None), stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, preexec_fn=fresh_signals)
    shown = b""
    while b"Continue?" not in shown:
        part = os.read(asking.stderr.fileno(), 4096)
        if not part:
            break
        shown += part
    box.new_profiles("late")
    late = box.start("late", case="hold")
    try:
        check("uninstall: (a profile is started while the question is open)", started_pids(box) != (0, 0))
        rest = asking.communicate(b"y\n", timeout=30)[1].decode()
        check("uninstall: a profile that was started while it asked stops it", asking.returncode == 1 and "'late' is running" in rest and os.path.isdir(box.profile_path("late")) and os.path.exists(box.mcc), (asking.returncode, rest))
    finally:
        write(box.record + ".release", "")
    check("uninstall: (that profile ends)", late.wait(timeout=40) == 0)

    # Removing the data stops half way. root can remove anything, so this needs a normal user.
    if os.getuid() != 0:
        box = Sandbox("uninstall-stuck", own_binary=True)
        box.new_profiles("work")
        stuck = box.profile_path("work", "config", "stuck")
        write(os.path.join(stuck, "file"), "x")
        os.chmod(stuck, 0o500)
        leftover = box.data + ".removing"
        try:
            r = box.run("uninstall", "--yes")
            check("uninstall: when a file cannot be removed, mcc says where the rest is and keeps the binary",
                  r.code == 1 and "failed to remove " + leftover in r.err and os.path.isdir(leftover) and not os.path.lexists(box.data) and os.path.exists(box.mcc) and "mcc uninstalled" not in r.err, r)
            # Removing takes time and deletes the lock files too. No profile may start meanwhile.
            started = box.run("work")
            check("uninstall: from its first step on, no profile can start", started.code == 1 and "does not exist" in started.err and started.claude is None, started)
        finally:
            for found in (os.path.join(leftover, "profiles", "work", "config", "stuck"), stuck):
                if os.path.isdir(found):
                    os.chmod(found, 0o700)
        r = box.run("uninstall", "--yes")
        check("uninstall: running it again finishes the job", r.code == 0 and not os.path.lexists(leftover) and not os.path.exists(box.mcc) and leftover in r.err, r)

        # The home dir is read-only, so the data dir cannot be moved out of the way, or removed.
        # Its files hold API keys and logins. They must go all the same.
        box = Sandbox("uninstall-fixed-place", own_binary=True)
        box.new_profiles("work")
        os.chmod(box.home, 0o500)
        try:
            r = box.run("uninstall", "--yes")
        finally:
            os.chmod(box.home, 0o700)
        check("uninstall: a data dir that cannot be moved is emptied where it is", r.code == 1 and os.listdir(box.data) == [] and "failed to remove " + box.data + ":" in r.err, (r, os.listdir(box.data)))


def test_installer():
    """The real install.sh, with a fake release to download."""
    box = Sandbox("installer")
    release = os.path.join(box.home, "release")
    os.makedirs(release)
    machine = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "x64", "amd64": "x64"}[os.uname().machine]
    asset = "mcc-%s-%s.tar.gz" % ("macos" if sys.platform == "darwin" else "linux", machine)
    archive = os.path.join(release, asset)
    sums = os.path.join(release, "SHA256SUMS")
    target = os.path.join(box.home, "bin")
    installed = os.path.join(target, "mcc")

    def publish(binary):
        """Put `binary` in the fake release, as the mcc of this machine. Gives its checksum."""
        with tarfile.open(archive, "w:gz") as tar, open(binary, "rb") as content:
            entry = tar.gettarinfo(binary, "mcc")
            # Like an archive from a build machine: the file belongs to some user there.
            entry.uid, entry.gid, entry.uname, entry.gname = 12345, 12345, "builder", "builder"
            tar.addfile(entry, content)
        with open(archive, "rb") as f:
            digest = hashlib.sha256(f.read()).hexdigest()
        write(sums, "%s  %s\n" % (digest, asset))
        return digest

    digest = publish(MCC)

    def install(**env):
        # A strict umask: the binary must still be one that everybody can run.
        return subprocess.run(
            [BASH, INSTALLER], env=dict(box.env, SMOKE_RELEASE_DIR=release, MCC_INSTALL_DIR=target, **env),
            capture_output=True, text=True, timeout=60, preexec_fn=lambda: os.umask(0o077),
        )

    def works():
        return subprocess.run([installed, "--version"], env=box.env, capture_output=True, text=True).stdout == "mcc %s\n" % VERSION

    r = install()
    check("installer: installs the binary of the latest release", r.returncode == 0 and "Checksum verified" in r.stdout and works(), r)
    about = os.stat(installed)
    check("installer: everybody can run it, and it belongs to who installed it", stat.S_IMODE(about.st_mode) == 0o755 and about.st_uid == os.getuid(), about)
    check("installer: nothing else is left in the install dir", os.listdir(target) == ["mcc"], os.listdir(target))

    write(installed, "old")
    r = install(MCC_VERSION="1.2.3")
    check("installer: replaces an older binary, also with a version given", r.returncode == 0 and works() and "/releases/download/v1.2.3/" in (read(box.curl_log) or ""), r)

    # From here on nothing may be installed. The "old" binary must stay.
    write(installed, "old")
    write(sums, "%s  %s\n" % ("0" * 64, asset))
    r = install()
    check("installer: a wrong checksum stops it", r.returncode == 1 and "checksum mismatch" in r.stderr and read(installed) == "old", r)
    write(sums, "%s  some-other-file.tar.gz\n" % digest)
    r = install()
    check("installer: so does a release without a checksum for this file", r.returncode == 1 and "no checksum for" in r.stderr and read(installed) == "old", r)
    os.remove(sums)
    r = install()
    check("installer: and a release without checksums", r.returncode == 1 and "could not download the checksums" in r.stderr and read(installed) == "old", r)
    check("installer: a stopped install leaves nothing behind", os.listdir(target) == ["mcc"], os.listdir(target))

    # A build for another machine: the download is fine, but it cannot start here.
    broken = os.path.join(box.home, "broken-mcc")
    write(broken, "#!/bin/sh\nexit 126\n")
    os.chmod(broken, 0o755)
    publish(broken)
    r = install()
    check("installer: a build that does not start here does not replace the one that does", r.returncode == 1 and "does not start on this machine" in r.stderr and read(installed) == "old" and os.listdir(target) == ["mcc"], (r, os.listdir(target)))

    publish(MCC)
    os.remove(installed)
    os.mkdir(installed)
    r = install()
    check("installer: a dir in the place of the binary is an error, and nothing is put into it", r.returncode == 1 and "is a directory" in r.stderr and os.listdir(target) == ["mcc"] and os.listdir(installed) == [], (r, os.listdir(target)))
    shutil.rmtree(installed)

    # `curl | bash` runs the script while it arrives. A download that stops half way must do nothing.
    with open(INSTALLER) as f:
        script = f.read()
    cuts = [at for at in range(1, len(script.rstrip("\n"))) if script[at - 1] == "\n"] + [len(script.rstrip("\n")) - 3]
    write(box.curl_log, "")
    acted = []
    for at in cuts:
        r = subprocess.run([BASH], input=script[:at], env=dict(box.env, SMOKE_RELEASE_DIR=release, MCC_INSTALL_DIR=target), capture_output=True, text=True, timeout=60)
        if r.stdout or read(box.curl_log) or os.listdir(target) or not os.path.isdir(target):
            acted.append((at, r.stdout[:200], read(box.curl_log)))
            break
    check("installer: a script that was cut off does nothing (%d cuts)" % len(cuts), len(cuts) > 100 and not acted, acted)


# ─── Runner ──────────────────────────────────────────────────────────────────

TESTS = (
    test_basics,
    test_new_is_one_step,
    test_odd_states,
    test_linked_dirs,
    test_launch,
    test_inside_a_session,
    test_run_lock,
    test_signals,
    test_terminal,
    test_openai_provider,
    test_provider_without_model,
    test_redirect,
    test_provider_faults,
    test_anthropic_provider,
    test_own_gateway,
    test_global_provider,
    test_loud_failures,
    test_ui,
    test_update_command,
    test_update_notice,
    test_update_question,
    test_uninstall,
    test_installer,
)


def leftover_proxies():
    """Proxy processes of this test run that are still alive."""
    processes = subprocess.run(["ps", "-e", "-ww", "-o", "args="], capture_output=True, text=True).stdout
    return [line for line in processes.splitlines() if " __proxy__" in line and (MCC in line or ROOT in line)]


def main():
    global VERBOSE, MCC, VERSION, ROOT, MOCK
    args = [arg for arg in sys.argv[1:] if arg != "-v"]
    VERBOSE = "-v" in sys.argv[1:]
    if len(args) != 1:
        sys.exit("usage: smoke.py <path to mcc> [-v]")
    MCC = os.path.realpath(args[0])
    VERSION = subprocess.run([MCC, "--version"], capture_output=True, text=True).stdout.strip().split(" ")[-1]

    with tempfile.TemporaryDirectory(prefix="mcc-smoke-") as tmp:
        # The real path: mcc reports its own location without symlinks.
        ROOT = os.path.realpath(tmp)
        MOCK = Mock()
        try:
            for test in TESTS:
                try:
                    test()
                except Exception:
                    check(test.__name__ + " ran to the end", False, traceback.format_exc())
        finally:
            MOCK.stop()
        check("no proxy process is left behind", leftover_proxies() == [], leftover_proxies())

    if failed:
        sys.exit("smoke: %d of %d checks FAILED" % (len(failed), passed + len(failed)))
    print("smoke: all %d checks passed" % passed)


if __name__ == "__main__":
    main()
