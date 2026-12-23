#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Kido. Edit only the JSON between the first two delimiter lines.
# KIDO NATIVE 1
# END NATIVE 1
set -eu
if ! command -v python3 >/dev/null; then
    printf '[%(%s)T] ERROR Install Python 3.10 or later to run Kido.\n' -1 >&2
    exit 1
fi
exec python3 -I -B /dev/fd/3 "$0" "$@" 4<<'KIDO_APP' 3<<'KIDO_ENGINE'
{}
KIDO_APP
# Kido engine API 1
VERSION = "0.1.0-dev.2"

import argparse
import contextlib
import fcntl
import hashlib
import json
import os
import platform
import re
import select
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

if sys.version_info < (3, 10) or not sys.platform.startswith("linux"):
    sys.exit("Kido needs Linux and Python 3.10 or later.")

os.umask(0o077)
SCRIPT = Path(sys.argv.pop(1)).resolve()
SRC = SCRIPT.parent
with open(4, "rb") as stream:
    APP_BYTES = stream.read()
SEPARATOR = b"\nKIDO_APP\n"
BEGIN = b" 4<<'KIDO_APP' 3<<'KIDO_ENGINE'\n"
END = b"\nKIDO_ENGINE\n"
ENGINE = b"# Kido engine API 1\n"
SLUG = r"[a-z][a-z0-9_-]{0,47}"
SEMVER = r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-dev\.(0|[1-9][0-9]*))?"


class Problem(Exception):
    pass


class Back(Exception):
    pass


class Quit(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Problem(message)


def clean(value):
    return "".join(c if c.isprintable() else ascii(c)[1:-1] for c in str(value))


def log(message):
    print(f"[{int(time.time())}] {clean(message)}", flush=True)


def ask(prompt):
    log("ACTION REQUIRED " + prompt)
    try:
        return input("> ").strip()
    except EOFError:
        raise Quit from None


def choice(prompt="Choose an option and press Enter."):
    key = ask(prompt).lower()
    if key == "q":
        raise Quit
    if key in ("", "b"):
        raise Back
    return key


def confirm(title, yes=False, phrase=None):
    if phrase:
        if ask(f"Type {phrase} to continue. Enter cancels.") != phrase:
            raise Back
    elif not yes and ask(title + " [y/N]").lower() not in ("y", "yes"):
        raise Back


def run(cmd, **kwargs):
    log("RUN " + shlex.join([str(x) for x in cmd]))
    p = subprocess.run(cmd, check=False, **kwargs)
    require(p.returncode == 0, f"{cmd[0]} exited with status {p.returncode}")
    return p


def version_key(text):
    m = re.fullmatch(SEMVER, text)
    require(m, f"Invalid version {text}")
    return tuple(int(x) for x in m.groups()[:3]) + (m[4] is None, int(m[4] or 0))


def digest(data):
    return hashlib.sha256(data).hexdigest()


def safe_relative(value):
    require(isinstance(value, str) and value and value.isprintable() and
            not Path(value).is_absolute() and ".." not in Path(value).parts
            and str(Path(value)) == value and value != ".", f"Invalid relative path {value}")
    return value


def array(value, label):
    require(isinstance(value, list) and all(isinstance(s, str) and s.isprintable()
            for s in value), f"Use an array of strings for {label}")
    return value


def config(raw):
    data = json.loads(raw)
    require(isinstance(data, dict), "The app settings must be a JSON object.")
    if not data:
        return data
    known = {"name", "id", "version", "entry", "arguments", "build", "packages",
             "check", "url", "data", "install", "timeout", "update_key", "native", "service_args"}
    require(not data.keys() - known, f"Unknown settings {sorted(data.keys()-known)}")
    for key in ("name", "id", "version", "entry"):
        require(isinstance(data.get(key), str) and data[key].strip() and data[key].isprintable(),
                f"Set {key} in the app settings.")
    require(re.fullmatch(SLUG, data["id"]), "Use a short lowercase app ID with letters, digits, - or _.")
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 ._-]{0,79}", data["name"]), "Invalid app name.")
    safe_relative(data["entry"])
    for field in ("arguments", "check", "service_args"):
        array(data.get(field, []), field)
    require(isinstance(data.get("build", []), list), "Use an array of commands for build.")
    for command in data.get("build", []):
        require(array(command, "build") and command[0], "Empty build command.")
    packages = data.get("packages", {})
    require(isinstance(packages, dict) and all(re.fullmatch(r"[\w+.-]+", cmd)
            and isinstance(pkg, str) and re.fullmatch(r"[a-z0-9][a-z0-9+.-]+", pkg)
            for cmd, pkg in packages.items()), "Map each required command to an apt package.")
    for field in ("url", "install", "data", "update_key"):
        require(field not in data or (isinstance(data[field], str) and data[field].isprintable()),
                f"Invalid {field}.")
    for k in ("data", "install"):
        if k in data:
            require(Path(data[k]).expanduser().is_absolute(), f"Use an absolute path for {k}.")
    timeout = data.get("timeout", 15)
    require(type(timeout) is int and 1 <= timeout <= 300, "Use a timeout between 1 and 300 seconds.")
    return data


def split_script(blob):
    require(blob.startswith(b"#!/usr/bin/env bash\n") and blob.count(BEGIN) == 1 and
            blob.count(SEPARATOR) == 1 and blob.endswith(END), "Unrecognised Kido file.")
    start, tail = blob.split(BEGIN)
    block, body = tail.split(SEPARATOR)
    require(body.startswith(ENGINE), "Incompatible Kido engine. Review the update manually.")
    config(block)
    match = re.match(rb'VERSION = "([^"]+)"\n', body[len(ENGINE):])
    require(match, "Missing Kido version.")
    version = match[1].decode()
    version_key(version)
    compile(body[:-len(END)], "Kido", "exec")
    return start + BEGIN, block, SEPARATOR + body, version


AREAS = [(b"# KIDO NATIVE 1\n", b"# END NATIVE 1\n"),
         (b"# KIDO PROBE 1\n", b"# END PROBE 1\n")]


def area(blob, pair):
    start, end = pair
    require(blob.count(start) == blob.count(end) == 1, "Invalid Kido application boundary.")
    first, rest = blob.split(start)
    text, last = rest.split(end)
    return first + start, text, end + last


def keep_app(current, incoming):
    for pair in AREAS:
        start, empty, end = area(incoming, pair)
        require(empty == b"", "Choose an unconfigured Kido file.")
        incoming = start + area(current, pair)[1] + end
    return incoming


def write_file(path, content, mode=0o600, replace=False):
    log(f"WRITE {path}")
    fd, tmp = tempfile.mkstemp(prefix=".kido-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(content)
            os.fchmod(handle.fileno(), mode)
            handle.flush()
            os.fsync(handle.fileno())
        if replace:
            os.replace(tmp, path)
        else:
            os.link(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)


def generate(name, app_id, entry, output=None, version="local", yes=False):
    app_id = app_id or re.sub("[^a-z0-9_-]", "", name.lower())
    block = json.dumps({"name": name, "id": app_id, "version": version, "entry": entry,
                        "arguments": [], "build": [], "packages": {}, "check": [], "url": ""},
                       indent=2).encode()
    config(block)
    target = Path(output or (app_id + ".sh")).absolute()
    require(not os.path.lexists(target), f"{target} already exists. Choose another file.")
    head, _, body, _ = split_script(SCRIPT.read_bytes())
    log(f"PLAN Create {target} for {name}. The program is {target.parent / entry}.")
    confirm("Create this launcher?", yes)
    write_file(target, head + block + body, 0o755)
    log(f"VERIFY Created {target}. Review the app settings before installing.")

# Update only Kido's engine. Never run a candidate during verification.
UPSTREAM = "effishen/Kido"


def download(url, limit):
    log(f"READ {url}")
    req = urllib.request.Request(url, headers={"User-Agent": "Kido/" + VERSION})
    with urllib.request.urlopen(req, timeout=8) as response:
        require(response.url.startswith("https://"), "Refused an insecure download.")
        blob = response.read(limit + 1)
    require(0 < len(blob) <= limit, f"Invalid download size from {url}")
    return blob


def latest():
    try:
        data = json.loads(download(f"https://api.github.com/repos/{UPSTREAM}/releases/latest", 1048576))
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            raise Problem("No published Kido release is available. Keeping the local launcher.") from None
        raise
    tag = data.get("tag_name", "")
    require(not data.get("prerelease") and not data.get("draft") and
            re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag), "Expected a stable Kido release.")
    log(f"CHECK Kido {VERSION} installed. Latest release {tag}.")
    return tag[1:]


def verify_signature(payload, signature, public_key):
    import base64
    require(shutil.which("openssl"), "Install OpenSSL with ML-DSA-65 support.")
    key = base64.b64decode(public_key, validate=True)
    with contextlib.ExitStack() as stack:
        def memory_file(data):
            handle = stack.enter_context(os.fdopen(os.memfd_create("kido"), "w+b"))
            handle.write(data)
            handle.seek(0)
            return handle.fileno()
        pub, sig, msg = [memory_file(x) for x in (key, signature, payload)]
        key_info = subprocess.check_output(
            ["openssl", "pkey", "-pubin", "-inform", "DER", "-in", f"/proc/self/fd/{pub}",
             "-text_pub", "-noout"], pass_fds=(pub,), timeout=10)
        require(b"ML-DSA-65" in key_info.upper(), "Expected an ML-DSA-65 public key.")
        log("VERIFY Kido release with the pinned ML-DSA-65 public key.")
        checked = subprocess.run(
            ["openssl", "pkeyutl", "-verify", "-pubin", "-keyform", "DER",
             "-inkey", f"/proc/self/fd/{pub}", "-rawin", "-in", f"/proc/self/fd/{msg}",
             "-sigfile", f"/proc/self/fd/{sig}"], pass_fds=(pub, sig, msg), timeout=15, check=False)
        require(checked.returncode == 0, "Kido signature verification failed.")


def upstream_main():
    """Resolve a reviewed GitHub merge once, then fetch the file by commit ID."""
    root = f"https://api.github.com/repos/{UPSTREAM}"
    metadata = json.loads(download(root + "/commits/main", 4194304))
    author = (metadata.get("author") or {}).get("login")
    committer = (metadata.get("committer") or {}).get("login")
    verified = metadata.get("commit", {}).get("verification", {}).get("verified")
    commit = metadata.get("sha", "")
    require(verified is True and committer == "web-flow" and author == "effishen"
            and re.fullmatch("[a-f0-9]{40}", commit),
            "Cannot verify the Kido main commit and owner on GitHub. Keeping the local launcher.")
    doc = json.loads(download(f"{root}/contents/kido.sh?ref={commit}", 2097152))
    import base64
    require(doc.get("type") == "file" and doc.get("encoding") == "base64", "Missing Kido file.")
    blob = base64.b64decode(doc["content"])
    require(len(blob) == doc.get("size") and 0 < len(blob) <= 1048576, "Incomplete Kido download.")
    obj = hashlib.sha1(b"blob " + str(len(blob)).encode() + b"\x00" + blob, usedforsecurity=False)
    require(obj.hexdigest() == doc.get("sha"), "Unexpected Git file identity.")
    log(f"VERIFY GitHub reports a verified owner commit {commit}. SHA-256 {digest(blob)}")
    return blob


def sync_engine(settings, source=None, sha256=None, yes=False, check=False, release=False):
    current = SCRIPT.read_bytes()
    _, block, _, version = split_script(current)
    require(SCRIPT.stat().st_nlink == 1 and version == VERSION and block + b"\n" == APP_BYTES,
            "Use an unchanged, regular launcher file.")
    key = settings.get("update_key")
    new = None
    official_main = False
    if source:
        item = Path(source).absolute()
        require(item.is_file() and item.stat().st_size <= 1048576, "Invalid Kido source file.")
        log(f"READ {item}")
        blob = item.read_bytes()
    elif release or key:
        new = latest()
        if version_key(new) <= version_key(version):
            log("KEEP The launcher is up to date.")
            return
        if check and not key and not sha256:
            log("AVAILABLE Supply a trusted SHA-256 with --release to apply the update.")
            return
        url = f"https://github.com/{UPSTREAM}/releases/download/v{new}/kido.sh"
        blob = download(url, 1048576)
    else:
        blob = upstream_main()
        official_main = True
    if key:
        signature = Path(str(item) + ".sig").read_bytes() if source else download(url + ".sig", 16384)
        verify_signature(blob, signature, key)
    if sha256:
        require(re.fullmatch("[0-9a-fA-F]{64}", sha256) and digest(blob) == sha256.lower(),
                "SHA-256 does not match the approved file.")
        log("VERIFY Kido matches the supplied SHA-256.")
    require(official_main or key or sha256, "Set update_key or supply --sha256 from a trusted source. No file changed.")
    head, upstream, body, candidate = split_script(blob)
    require(json.loads(upstream) == {} and (new is None or new == candidate),
            "Use the original Kido file with the matching release version.")
    if not source and version_key(candidate) <= version_key(version):
        log("KEEP No newer Kido version is available.")
        return
    require(version_key(candidate) > version_key(version), "The candidate must be newer.")
    merged = keep_app(current, head + block + body)
    require(split_script(merged)[1] == block, "App settings changed unexpectedly.")
    require(subprocess.run(["bash", "-n"], input=merged, check=False).returncode == 0, "Invalid Bash syntax.")
    log(f"PLAN Update Kido {VERSION} to {candidate} in {SCRIPT}. Preserve app settings and runtime.")
    if check:
        return
    if (SRC / ".git").exists():
        status = subprocess.check_output(["git", "--no-optional-locks", "-C", str(SRC), "status",
                                          "--porcelain", "--", SCRIPT.name], timeout=8)
        require(not status,
                "Commit or discard your own launcher edits before updating it.")
        if not yes:
            log("NOTICE This edits a tracked file. Prefer an application update to keep the checkout clean.")
    confirm("Replace this launcher?", yes)
    with lock(SCRIPT.parent):
        require(SCRIPT.read_bytes() == current and not SCRIPT.is_symlink(),
                "The launcher changed. Run the command again.")
        write_file(SCRIPT, merged, SCRIPT.stat().st_mode & 0o777, True)
        require(SCRIPT.read_bytes() == merged, "Read-back verification failed.")
    log(f"VERIFY Updated {SCRIPT}. Run it again for Kido {candidate}.")


@contextlib.contextmanager
def lock(folder):
    # Use the directory inode itself. Even a dry run needs no lock file.
    fd = os.open(folder, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Problem(f"Another operation holds {folder}. Wait and retry.") from None
        yield
    finally:
        os.close(fd)


def create_folder(path):
    if not path.is_dir():
        log(f"CREATE {path}")
        path.mkdir(parents=True, mode=0o700, exist_ok=True)


def owned_file(path, limit=65536):
    meta = path.lstat()
    require(stat.S_ISREG(meta.st_mode) and meta.st_uid == os.getuid() and meta.st_size <= limit,
            f"Unexpected file at {path}")
    return path.read_bytes()


def fingerprint(path):
    try:
        meta = path.lstat()
        return (meta.st_dev, meta.st_ino, meta.st_ctime_ns)
    except FileNotFoundError:
        return None


def overlaps(first, second):
    return first == second or first in second.parents or second in first.parents


def check_location(path, purpose):
    require(path.is_absolute() and str(path).isprintable() and ".." not in path.parts and
            path.resolve() == path, f"Use a full path without symbolic links for {purpose} at {path}")
    require(len(path.parts) >= 3 and path != Path.home() and path not in Path.home().parents,
            f"Unsafe {purpose} path {path}")
    if path.exists():
        require(path.is_dir() and path.stat().st_uid == os.getuid(), f"Check ownership of {path}")


def remove_tree(path):
    require(not path.is_symlink() and shutil.rmtree.avoids_symlink_attacks, f"Unsafe deletion at {path}")
    log(f"DELETE {path}")
    shutil.rmtree(path)


def proc_state(pid):
    # Field 22 is starttime. A comm field can contain spaces and parentheses.
    try:
        fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        if fields[0] in ("Z", "X"):
            return None
        return fields[19]
    except (FileNotFoundError, ProcessLookupError):
        return None


def boot_id():
    return Path("/proc/sys/kernel/random/boot_id").read_text().strip()


def unit_quote(value, argument=False):
    val = str(value).replace("\\", "\\\\").replace('"', '\\"').replace("%", "%%")
    return '"' + (val.replace("$", "$$") if argument else val) + '"'

def read_text(path, limit=4096):
    if not path.is_file():
        return ""
    with path.open("rb") as f:
        return f.read(limit).decode(errors="replace").strip()


def capture(cmd, timeout=6):
    result = subprocess.run(cmd, check=False, capture_output=True, text=True, timeout=timeout,
                            stdin=subprocess.DEVNULL, errors="replace")
    return result.stdout.strip() if result.returncode == 0 else ""


def find_process(marker):
    for folder in Path("/proc").glob("[0-9]*"):
        try:
            if folder.stat().st_uid != os.getuid():
                continue
            if os.getsid(int(folder.name)) != int(folder.name):
                continue
            if marker in (folder / "environ").read_bytes().split(b"\0"):
                return int(folder.name)
        except (OSError, ValueError):
            continue
    return 0


def check_binary(path):
    return path.is_file() and os.access(path, os.X_OK)


def replace_binary(source, target, existing=False):
    require(source.is_file() and not source.is_symlink(), f"Missing application file {source}")
    require(not target.is_symlink(), f"Refusing to replace link {target}")
    require(existing or not target.exists(), f"Preserving existing file {target}")
    log(f"COPY {source} to {target}")
    fd, tmp = tempfile.mkstemp(dir=target.parent)
    try:
        with os.fdopen(fd, "wb") as out, source.open("rb") as src:
            shutil.copyfileobj(src, out)
            os.fchmod(fd, 0o755)
            os.fsync(fd)
        if existing:
            os.replace(tmp, target)
        else:
            os.link(tmp, target)
    finally:
        Path(tmp).unlink(missing_ok=True)


class App:
    def __init__(self, settings):
        self.cfg = settings
        self.name = settings["name"]
        self.slug = settings["id"]
        self.home = Path.home()
        self.source = SRC / settings["entry"]
        self.binary = Path(settings["install"]).expanduser() if settings.get("install") else self.source
        self.data = Path(settings.get("data") or self.home / (self.name + "Data")).expanduser()
        self.version = settings["version"]
        self.url = settings.get("url", "")
        self.service_binary = self.binary
        self.unit = self.slug + ".service"
        self.unit_file = self.home / ".config/systemd/user" / self.unit
        self.ctl = ["systemctl", "--user"]
        self.system = False
        self.boot = "Disabled"
        self.active = False
        self.service_pid = 0
        self.invocation = ""
        self.pid = 0
        self.instance = None
        self.marker = ("KIDO_PROGRAM=" + str(self.binary)).encode()
        self.extra = ""
        self.transient_targets = []
        self.logfile = None
        self.hooks = {}
        self.binaries = []
        self.reason = ""
        self.resume = []
        self.recovery = ""
        self.purge_marker = None
        self.can_backup = True
        self.stale_path = None
        self.build_dir = None
        self.prepared_dir = None
        self.missing = [cmd for cmd in settings.get("packages", {}) if not shutil.which(cmd)]
        self.timeout = settings.get("timeout", 15)
        self.is_native = bool(settings.get("native"))
        if self.is_native:
            probe = globals().get("inspect_app")
            require(callable(probe), "Missing app probe.")
            probe(self)
        else:
            self.pid = find_process(self.marker)
            if self.binary != self.source:
                self.binaries = [self.binary]
        self.saved_boot = None
        if self.is_native and not self.reason:
            try:
                self.saved_boot = self.load_preference()
            except Problem as exc:
                self.reason = str(exc)
        self.service = os.path.lexists(self.unit_file)
        self.installed = check_binary(self.binary)
        self.load_unit()
        if self.pid:
            stamp = proc_state(self.pid)
            if stamp is not None:
                self.instance = (self.pid, stamp)
            else:
                self.pid = 0
        if self.active and self.pid and self.pid != self.service_pid:
            self.reason = "Two different processes were detected. Check the service and manual instance."
        self.running = bool(self.pid or self.active)
        self.can_move = "move-data" in self.hooks and not (self.reason or self.recovery)
        if self.service and not self.installed and not self.recovery:
            self.recovery = f"Missing executable {self.binary}. Select 9 then 2 to rebuild."
        self.targets = [p for p in self.binaries if os.path.lexists(p)] + self.transient_targets
        self.identity = (self.saved_boot, self.pid, self.instance, self.service_pid, self.invocation, self.active,
                         self.service, self.boot, fingerprint(self.unit_file), self.data,
                         self.data.resolve(), self.binary, fingerprint(self.binary),
                         [(p, fingerprint(p)) for p in self.targets], self.reason, self.recovery)

    def preference_path(self):
        return self.data / ("config/kido-service.json" if self.system else "kido-service.json")

    def load_preference(self):
        path = self.preference_path()
        if not os.path.lexists(path):
            return None
        try:
            cfg = json.loads(owned_file(path, 4096))
            if (isinstance(cfg, dict) and set(cfg) == {"app", "start_at_boot"}
                    and cfg["app"] == self.slug and type(cfg["start_at_boot"]) is bool):
                return cfg["start_at_boot"]
        except (OSError, ValueError, Problem):
            pass
        raise Problem(f"Invalid service preference at {path}. Keep the file and check its contents.")

    def save_preference(self, enabled):
        path = self.preference_path()
        if not path.parent.is_dir():
            log("KEEP The data folder has not been set up yet. No service preference saved.")
            return
        check_location(path.parent, "data")
        self.load_preference()
        value = json.dumps({"app": self.slug, "start_at_boot": enabled}, indent=2)
        write_file(path, (value + "\n").encode(), replace=True)

    def forget_preference(self):
        if self.load_preference() is not None:
            path = self.preference_path()
            log(f"DELETE {path}")
            path.unlink()

    def offer(self):
        if self.reason:
            return
        if self.recovery:
            if self.system:
                log("ACTION Select 9 to check repair options.")
        elif self.can_move:
            log("NEXT Select 8 then 3 to move the existing installation without reinstalling.")
        elif not self.service and self.saved_boot is not None:
            state = "enabled" if self.saved_boot else "disabled"
            log(f"FOUND Saved service settings. Select 7 then 5 to register here with start at boot {state}.")
        elif not self.installed and self.data.is_dir():
            log(f"FOUND Existing data at {self.data}. Select 1 to rebuild and reuse it.")
        elif not self.installed:
            log("NEXT Select 1 to install.")

    def unit_text(self):
        args = self.cfg.get("service_args", self.cfg.get("arguments", []))
        line = " ".join(unit_quote(s, True) for s in [self.service_binary, *args])
        return (f"# Kido user service {self.slug}\n[Unit]\nDescription={self.name}\n"
                "After=network.target\n\n[Service]\nType=exec\n"
                f"WorkingDirectory={self.home}\n"
                f"Environment={unit_quote('KIDO_DATA=' + str(self.data))}\n"
                f"ExecStart={line}\nRestart=on-failure\nRestartSec=5\n"
                f"TimeoutStopSec={max(self.timeout, 90)}\n\n[Install]\nWantedBy=default.target\n")

    def load_unit(self):
        if not self.service:
            if not self.system and (Path("/usr/lib/systemd/user") / self.unit).exists():
                self.reason = f"A system-provided user unit named {self.unit} exists. Check service ownership."
            return
        if self.unit_file.is_symlink() or not self.unit_file.is_file():
            self.reason = f"Unknown registration {self.unit_file}. No changes allowed."
            return
        if not self.system:
            existing = owned_file(self.unit_file)
            expected = self.unit_text().encode()
            if existing != expected:
                old = re.search(rb'^ExecStart="(/[a-zA-Z0-9._ /-]+)"', existing, re.MULTILINE)
                previous = Path(os.fsdecode(old[1])) if old else None
                if (previous and self.is_native and str(previous).endswith("/" + self.cfg["entry"])
                        and (not previous.exists() or previous == self.source) and existing == expected.replace(
                            unit_quote(self.service_binary, True).encode(), unit_quote(previous, True).encode(), 1)):
                    self.stale_path = previous
                    self.recovery = f"Old service path {previous}. Choose 9 then 2 to update it."
                else:
                    self.reason = f"Unrecognised user service {self.unit_file}. Check its contents."
                    return
        raw = capture([*self.ctl, "show", self.unit, "--no-pager",
                       "--property=ActiveState,SubState,MainPID,FragmentPath,UnitFileState,InvocationID"])
        info = dict(s.split("=", 1) for s in raw.splitlines() if "=" in s)
        self.boot = info.get("UnitFileState", "unknown").capitalize()
        if info.get("FragmentPath") != str(self.unit_file) or not info.get("ActiveState"):
            self.reason = f"Cannot verify {self.unit_file} with systemd. Check the service manager."
            return
        self.service_pid = int(info.get("MainPID", 0))
        self.invocation = info.get("InvocationID", "")
        state = info["ActiveState"]
        self.active = state in ("active", "activating", "reloading", "deactivating")
        if self.stale_path and self.active:
            self.recovery = f"Old service path {self.stale_path}. Choose 5 to stop, then 9 then 2 to repair."
        if self.active and not self.service_pid:
            self.recovery = self.recovery or f"The service is {state} ({info.get('SubState', 'unknown')})."
        if not self.system and self.boot == "Enabled":
            linger = capture(["loginctl", "show-user", str(os.getuid()), "-p", "Linger", "--value"])
            if linger != "yes":
                self.boot = "Login only" if linger == "no" else "Unknown"

    def show(self):
        print(f"\n  {self.name}    Kido {VERSION}\n")
        distro = platform.freedesktop_os_release().get("PRETTY_NAME", "Linux") if Path("/etc/os-release").exists() else "Linux"
        rows = [
            ("System", f"{platform.node()}  |  {distro}  |  {platform.machine()}"),
            ("Installation", "Incomplete" if self.recovery else "Installed" if self.installed else "Not installed"),
            ("Version", self.version),
            ("Application", "Unknown" if self.reason else "Running" if self.running else "Stopped"),
            ("Service", "Registered" if self.service else "Not installed"),
            ("Start at boot", self.boot if self.service else "Unavailable"),
            ("Dependencies", "Missing " + ", ".join(self.missing) if self.missing else "Basic checks passed"),
            ("Source", SRC), ("Executable", self.binary), ("Data", self.data)]
        if self.build_dir is not None:
            source, built, pending, advice = self.compare_build()
            rows[2:3] = [("Source version", source), ("Installed version", built)]
            if pending:
                rows.insert(4, ("Prepared version", pending))
        if self.url and self.running and not self.reason:
            rows.append(("Access", self.url))
        for label, value in rows:
            print(f"  {label:<17} {clean(value)}")
        if self.extra:
            print(f"  {clean(self.extra)}")
        if self.reason or self.recovery:
            log("ATTENTION " + (self.reason or self.recovery))
        self.offer()
        if self.build_dir is not None and advice and not (self.reason or self.recovery or self.can_move):
            log("RECOMMEND " + advice)

    def compare_build(self):
        # Never execute a program from a copied data folder to inspect its version.
        source = cargo_version()
        current = source_id()
        def describe(folder, fallback="Unknown"):
            stamp = read_text(folder / "SOURCE", 80)
            version = read_text(folder / "VERSION", 96) or fallback
            return version + ("  " + stamp[:12] if stamp else ""), stamp, version
        label = source + ("  " + current[:12] if current else "")
        if not self.installed:
            return label, "None", "", ""
        built, stamp, version = describe(self.build_dir, self.version)
        pending, advice = "", ""
        if self.prepared_dir:
            pending, ready, _ = describe(self.prepared_dir)
            if current and ready == current:
                return label, built, pending, "The update is ready. Select 6 to restart." if self.running else "The update is ready. Select 3 then 6 to apply it."
        if source != "Unknown" and (source != version or current != stamp or not stamp):
            why = "Source and installed program differ." if stamp or version not in (source, "Unknown") else "This older build has no source ID."
            advice = why + " Select 3 then 6 to rebuild from this checkout."
        elif self.pid and Path(f"/proc/{self.pid}/exe").exists():
            try:
                if not self.binary.samefile(f"/proc/{self.pid}/exe"):
                    advice = "An older program is running. Select 6 to restart."
            except OSError:
                pass
        return label, built, pending, advice

    def hook(self, action):
        cmd = self.hooks[action]
        run([str(SCRIPT), *cmd], cwd=SRC, env=dict(os.environ, KIDO_ACTION=action))

    def service_command(self, *args):
        run((["sudo"] if self.system else []) + self.ctl + list(args))

    def check_changes(self):
        current = App(self.cfg)
        require(not current.reason and self.identity == current.identity,
                "State changed during review. Refresh and review the action again.")

    def prepare(self):
        if "install" in self.hooks:
            self.hook("install")
            return
        if self.missing:
            packages = sorted({self.cfg["packages"][cmd] for cmd in self.missing})
            run(["sudo", "apt-get", "install", "--no-remove", "--no-install-recommends", "-y", *packages])
            require(all(shutil.which(cmd) for cmd in self.missing), "Dependencies are still missing.")
        for cmd in self.cfg.get("build", []):
            run(cmd, cwd=SRC)
        require(check_binary(self.source), f"Missing executable {self.source}")
        if self.binary != self.source:
            require(self.binary.is_absolute(), "Set install to an absolute executable path.")
            if self.binary.exists():
                require(self.binary.samefile(self.source) or
                        self.binary.read_bytes() == self.source.read_bytes(),
                        f"Different file at {self.binary}. Preserve it or uninstall first.")
            else:
                replace_binary(self.source, self.binary)

    def manual_start(self):
        if "start" in self.hooks:
            self.hook("start")
            return
        require(check_binary(self.binary), "Install the application first.")
        log(f"START {self.binary}")
        env = dict(os.environ, KIDO_DATA=str(self.data), KIDO_PROGRAM=str(self.binary))
        p = subprocess.Popen([self.binary, *self.cfg.get("arguments", [])], cwd=self.binary.parent,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, env=env, start_new_session=True)
        time.sleep(0.35)
        require(p.poll() is None, f"{self.binary} exited during startup. Check the foreground command.")

    def stop(self):
        if self.service and self.active:
            self.service_command("stop", self.unit)
        elif self.pid:
            require(self.instance and self.pid > 1 and self.pid != os.getpid(), "Cannot identify this process.")
            fd = os.pidfd_open(self.pid)
            try:
                require(proc_state(self.pid) == self.instance[1], "The process changed.")
                self.check_changes()
                log(f"STOP {self.name} PID {self.pid}")
                signal.pidfd_send_signal(fd, signal.SIGTERM)
                poll = select.poll()
                poll.register(fd, select.POLLIN)
                require(poll.poll(self.timeout * 1000), "Shutdown timed out. No files were removed.")
            finally:
                os.close(fd)
        require(not App(self.cfg).running, "The application is still running.")

    def start(self):
        require(not self.reason, self.reason)
        require(not self.running, "The application is already running.")
        if self.service:
            if "start_service" in self.hooks:
                self.hook("start_service")
            else:
                self.service_command("start", self.unit)
        else:
            self.manual_start()
        self.wait_started()

    def wait_started(self):
        deadline = time.monotonic() + min(self.timeout, 45)
        while True:
            now = App(self.cfg)
            ready = now.running and not now.reason and (not now.service or now.service_pid > 0)
            if now.service and now.is_native and not now.system:
                ready = ready and now.pid == now.service_pid
            if ready and self.cfg.get("check"):
                ready = subprocess.run(self.cfg["check"], cwd=SRC, check=False, timeout=5,
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
            if ready:
                return
            require(time.monotonic() < deadline, "Start could not be verified. Check Logs.")
            time.sleep(0.3)
    def add_service(self, boot=True):
        require(not self.service, "The service is already registered.")
        if "service-install" in self.hooks:
            if not self.installed:
                self.prepare()
            if not self.running:
                App(self.cfg).start()
            App(self.cfg).hook("service-install")
            if not boot:
                self.service_command("disable", self.unit)
        else:
            require(not self.system, "Use the system installer for this service.")
            if not self.installed:
                self.prepare()
            require(check_binary(self.binary), f"Missing executable {self.binary}")
            require(not capture([*self.ctl, "show", self.unit, "--value", "-p", "FragmentPath"]),
                    f"Another {self.unit} already exists.")
            run([*self.ctl, "show-environment"], stdout=subprocess.DEVNULL)
            create_folder(self.unit_file.parent)
            write_file(self.unit_file, self.unit_text().encode())
            try:
                self.service_command("daemon-reload")
                if boot:
                    self.service_command("enable", self.unit)
                    run(["loginctl", "enable-linger", str(os.getuid())])
                if self.pid:
                    current = App(self.cfg)
                    require(current.instance == self.instance, "The running process changed.")
                    current.stop()
                self.service_command("start", self.unit)
            except Exception:
                log("CHECK Registration did not finish. Check service management before retrying.")
                raise
        self.wait_started()
        now = App(self.cfg)
        require(now.service and now.active and now.boot == ("Enabled" if boot else "Disabled"),
                "Could not verify automatic startup. Check service management.")
        if self.is_native:
            now.save_preference(boot)

    def remove_service(self):
        if "service-remove" in self.hooks:
            self.hook("service-remove")
        else:
            require(self.service and not self.system and owned_file(self.unit_file) == self.unit_text().encode(),
                    "The service file changed. Refresh the menu.")
            self.service_command("disable", "--now", self.unit)
            require(not App(self.cfg).active, "The service is still active.")
            log(f"DELETE {self.unit_file}")
            self.unit_file.unlink()
            self.service_command("daemon-reload")
        require(not os.path.lexists(self.unit_file), "The service is still registered.")

    def uninstall(self, purge):
        if self.service:
            self.remove_service()
        elif self.running:
            self.stop()
        current = App(self.cfg)
        require(not current.running and not current.reason, "Shutdown could not be confirmed.")
        for path in self.targets:
            if not os.path.lexists(path):
                continue
            self.check_target(path)
            if path.is_dir():
                remove_tree(path)
            else:
                log(f"DELETE {path}")
                path.unlink()
        if purge:
            self.check_data()
            remove_tree(self.data)
        require(not any(os.path.lexists(p) for p in self.targets), "Some installed files remain.")

    def check_target(self, path):
        if path in self.transient_targets and not os.path.lexists(path):
            return
        require(path.is_absolute() and path.resolve() == path and path != SCRIPT and
                path != SRC and path not in SRC.parents and path != self.home and
                path not in self.home.parents and path.stat().st_uid == os.getuid() and
                (path.is_dir() or path.is_file()) and path != self.data and path not in self.data.parents,
                f"Cannot safely remove {path}. Preserve it and check its owner and location.")
        if not self.is_native:
            require(path != self.source and self.source.is_file() and not path.samefile(self.source)
                    and path.read_bytes() == self.source.read_bytes(), f"Preserving unrelated file {path}.")

    def check_data(self):
        check_location(self.data, "data")
        require(self.purge_marker and self.purge_marker.is_file() and not self.purge_marker.is_symlink()
                and not overlaps(self.data, SRC) and not self.data.is_mount(),
                f"Cannot verify a dedicated app data folder at {self.data}. Keep the data.")

    def plan(self, action):
        if action in ("install", "install-start", "service-install", "service-restore", "repair", "rebuild-service", "rebuild"):
            log(f"PLAN Check dependencies and prepare {self.name} from {SRC}.")
            log(f"USE Executable {self.binary}. Keep existing data at {self.data}.")
            if action == "rebuild":
                log("PLAN Build the local source without pulling changes. " +
                    ("Restart the app. This interrupts active work." if self.running else "Leave the app stopped."))
            if action == "rebuild-service":
                if self.stale_path:
                    log(f"REPLACE {self.stale_path} with {self.binary} in {self.unit_file}.")
                log(f"START Rebuilt service {self.unit}.")
            if self.missing:
                log("CHECK Missing commands " + ", ".join(self.missing))
            if self.is_native or self.missing:
                log("NOTICE Setup can install missing tools and packages. It may ask for sudo.")
        if action in ("stop", "restart", "uninstall", "purge", "service-remove", "service-install",
                      "rollback", "service-restore", "update-restart", "repair-service", "fresh-service") and self.running:
            log(f"NOTICE This will interrupt {self.name}.")
        if action in ("service-install", "service-restore"):
            boot = action == "service-install" or self.saved_boot
            log(f"CREATE {self.unit_file}. Start the service. Start at boot will be " + ("enabled." if boot else "disabled."))
            if self.is_native:
                log(f"SAVE Service preference at {self.preference_path()}.")
            if not self.system:
                if boot:
                    log("ENABLE User lingering so services can start before login. This affects the entire account.")
                if self.service_binary.is_relative_to(SRC):
                    log(f"NOTICE This service runs from {self.service_binary}. Rebuild after replacing the checkout.")
        elif action in ("enable", "disable"):
            if self.is_native:
                log(f"SAVE Service preference at {self.preference_path()}.")
            log(f"PLAN {action.capitalize()} automatic startup for {self.unit}. Keep the current process state.")
            if not self.system and action == "enable":
                log("ENABLE User lingering for this account.")
        if action in ("uninstall", "purge", "service-remove"):
            if self.service:
                log(f"REMOVE Service registration {self.unit_file}.")
                if action == "service-remove" and self.saved_boot is not None:
                    log(f"REMOVE Service preference {self.preference_path()}.")
            if action != "service-remove":
                require(self.targets or self.service, "No installed files to remove. Keep the source.")
                for p in self.targets:
                    self.check_target(p)
                    log(f"REMOVE {p}")
            if action == "purge":
                self.check_data()
                log(f"PERMANENTLY DELETE {self.data} and everything inside it.")
            else:
                log(f"KEEP Data {self.data}")
            log(f"KEEP Source {SRC}, shared packages and external storage.")
        if action in ("update", "update-restart"):
            log(f"PLAN Update the source at {SRC} and prepare the application. Dependencies may change.")
            if action == "update":
                log("KEEP Current process state. Use Start or Restart to apply the build.")
        if action == "install-start":
            log("START The manual process will run after installation. Automatic startup stays off.")
        if action == "fresh-service":
            log("NOTICE Recreate the registration with a fresh installation in an empty workspace.")
        if action == "repair-service":
            log("PLAN Repair the existing service with its saved settings.")

    def mutate(self, action, yes=False):
        require(not self.reason, self.reason)
        require(os.getuid() != 0, "Run Kido as the regular application user.")
        if action in ("stop", "restart"):
            require(self.running, "The application is stopped.")
        if action in ("start", "install-start"):
            require(not self.running, "The application is already running.")
        if action in ("service-remove", "disable", "enable"):
            require(self.service, "No service is registered.")
        if action in ("start", "restart", "update", "update-restart", "install", "install-start"):
            require(not self.recovery, "Check diagnostics and repair first.")
        if action == "start":
            require(self.installed, "Install the application first.")
            if not self.service:
                log("PLAN Start manually. Start at boot stays off. Use 7 to install a service.")
        if action == "service-remove" and self.service and self.pid and not self.active:
            raise Problem("Stop the manual process first.")
        if action in ("rollback", "fresh-service", "repair-service", "update", "update-restart"):
            require(action in self.hooks, "This application does not support that operation.")
        if action == "service-install":
            require(not self.service, "The service is already installed.")
        if action == "update-restart":
            require(self.running, "Use Prepare update, then Start.")
        if action == "rebuild":
            require("rebuild" in self.hooks and not self.recovery, "Check diagnostics and repair first.")
        self.plan(action)
        name = action.replace("-", " ").capitalize()
        confirm(f"{name} {self.name}?", yes, f"DELETE {self.name}" if action == "purge" else None)
        with lock(self.home):
            self.check_changes()
            if action in ("install", "install-start", "repair", "rebuild-service"):
                self.prepare()
                require(App(self.cfg).installed, "The build did not produce an executable.")
                if action == "rebuild-service" and self.stale_path:
                    current = App(self.cfg)
                    require(current.stale_path == self.stale_path and not current.active and
                            not current.reason, "Service changed during the build. Review it again.")
                    write_file(self.unit_file, self.unit_text().encode(), replace=True)
                    self.service_command("daemon-reload")
                if action in ("install-start", "rebuild-service"):
                    App(self.cfg).start()
            elif action == "rebuild":
                self.hook(action)
                now = App(self.cfg)
                require(now.installed and not now.reason and self.service == now.service and
                        self.instance == now.instance and self.invocation == now.invocation and
                        self.running == now.running, "State changed during the build. Check status before restarting.")
                if self.running:
                    if "restart" in now.hooks:
                        now.hook("restart")
                    elif now.service:
                        now.service_command("restart", now.unit)
                    else:
                        now.stop()
                        new = App(self.cfg)
                        if self.resume:
                            new.hooks["start"] = self.resume
                        new.start()
                    self.wait_started()
            elif action == "start":
                self.start()
            elif action == "stop":
                self.stop()
            elif action == "restart" or (action == "update-restart" and not self.system):
                if action == "update-restart":
                    self.hook("update")
                    current = App(self.cfg)
                    require(not current.reason and self.instance == current.instance and self.invocation == current.invocation,
                            "Application changed during the build. Review it before restarting.")
                if "restart" in self.hooks:
                    self.hook("restart")
                elif self.service:
                    self.service_command("restart", self.unit)
                else:
                    App(self.cfg).stop()
                    replacement = App(self.cfg)
                    if self.resume:
                        replacement.hooks["start"] = self.resume
                    replacement.start()
                self.wait_started()
            elif action in ("service-install", "service-restore"):
                require(action == "service-install" or self.saved_boot is not None, "No saved service preference.")
                self.add_service(action == "service-install" or self.saved_boot)
            elif action == "service-remove":
                self.remove_service()
                if self.is_native:
                    self.forget_preference()
            elif action in ("enable", "disable"):
                if action == "enable" and not self.system:
                    run(["loginctl", "enable-linger", str(os.getuid())])
                self.service_command(action, self.unit)
                require(App(self.cfg).boot == action.capitalize() + "d", "Boot setting did not change.")
                if self.is_native:
                    self.save_preference(action == "enable")
            elif action in ("uninstall", "purge"):
                self.uninstall(action == "purge")
            elif action in self.hooks:
                self.hook(action)
                after = App(self.cfg)
                if action in ("repair-service", "fresh-service"):
                    require(after.service and not after.recovery, "Service still needs repair.")
                    after.save_preference(after.boot == "Enabled")
            else:
                raise Problem("Unsupported command.")
        log(f"CHECK {name} finished. Refresh status to see the current state.")


def cargo_version():
    match = re.search(r'^version\s*=\s*"([^"]+)"', read_text(SRC / "Cargo.toml"), re.MULTILINE)
    return match[1] if match else "Unknown"


def source_id():
    """Hash build inputs, independent of checkout location, timestamps and Git history."""
    if not (SRC / "Cargo.toml").is_file():
        return ""
    inputs = [SRC / name for name in ("Cargo.toml", "Cargo.lock", "build.rs")]
    for name in ("src", "crates", "assets", "web/src", "web/public"):
        tree = SRC / name
        inputs.extend(p for p in tree.rglob("*") if "__pycache__" not in p.parts and
                      p.name != "apt_guard.py")
    inputs.extend(p for p in (SRC / "web").glob("*") if p.suffix in (".html", ".json", ".ts", ".js"))
    hasher = hashlib.sha256()
    for path in sorted(inputs):
        if path.is_file() and not path.is_symlink():
            hasher.update(os.fsencode(path.relative_to(SRC)) + b"\0")
            hasher.update(hashlib.sha256(path.read_bytes()).digest())
    return hasher.hexdigest()


# KIDO PROBE 1
# END PROBE 1

def transfer(app, action, archive, yes=False):
    require(not app.running and not app.reason, "Stop the application and verify its status first.")
    root = app.data.resolve()
    archive = Path(archive).expanduser().absolute()
    check_location(root, "data")
    require(not overlaps(root, archive.resolve()) and not overlaps(root, SRC),
            "Use a separate data folder and keep the backup outside it.")
    require(hasattr(tarfile, "data_filter"), "Update Python to a version with safe tar extraction.")
    if action == "backup":
        require(root.is_dir() and app.can_backup, f"Choose the app's dedicated data folder first. Check {root}")
        require(not os.path.lexists(archive), f"Preserving existing {archive}")
        log(f"PLAN Back up {root} to {archive}. The archive includes private data and keys.")
    else:
        require(archive.is_file() and not archive.is_symlink(), f"Cannot read {archive}")
        require(not os.path.lexists(app.data) and root == app.data and not app.service,
                "Restore to a missing data directory with no service registration. Preserve your existing copy.")
        log(f"PLAN Restore {archive} to {root}. Existing folders are never overwritten.")
    confirm(f"{action.capitalize()} {app.name}?", yes)
    with lock(app.home):
        app.check_changes()
        if action == "backup":
            def include(info):
                if info.issym():
                    dest = Path(info.linkname)
                    require(not dest.is_absolute() and
                            (root / Path(info.name).relative_to(app.slug).parent / dest).resolve().is_relative_to(root),
                            f"External link {info.name}. Check the data folder first.")
                require(info.isdir() or info.isfile() or info.issym(), f"Unsupported file {info.name}")
                return info
            with tempfile.NamedTemporaryFile(dir=archive.parent) as tmp:
                with tarfile.open(fileobj=tmp, mode="w:gz") as tar:
                    tar.add(root, arcname=app.slug, filter=include)
                tmp.flush()
                os.fsync(tmp.fileno())
                with tarfile.open(tmp.name, "r:gz") as check:
                    for item in check:
                        require(item.name.split("/")[0] == app.slug, "Archive verification failed.")
                os.link(tmp.name, archive)
            log(f"VERIFY Wrote {archive} ({archive.stat().st_size} bytes).")
        else:
            with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
                folder = Path(tmp) / app.slug
                with tarfile.open(archive, "r:gz") as tar:
                    for member in tar:
                        parts = Path(member.name).parts
                        require(parts and parts[0] == app.slug and ".." not in parts and
                                (member.isdir() or member.isfile() or member.issym()),
                                f"Invalid archive entry {member.name}")
                        tar.extract(member, tmp, filter="data")
                require(folder.is_dir() and not folder.is_symlink(), "This archive has no app folder.")
                for link in folder.rglob("*"):
                    if link.is_symlink():
                        require(link.resolve().is_relative_to(folder), f"Unsafe link {link.name}")
                require(not os.path.lexists(root), f"Preserving existing {root}")
                folder.rename(root)
            log(f"VERIFY Restored {root}. Review the files before starting the app.")


def logs(app):
    if app.service:
        cmd = ["journalctl"] + ([] if app.system else ["--user"]) + ["-u", app.unit, "--no-pager", "-n", "60"]
        run(cmd)
    elif app.logfile and app.logfile.is_file():
        run(["tail", "-n", "60", "--", app.logfile])
    else:
        log("CHECK No application log is available.")


def pick(title, rows):
    print(f"\n  {title}\n")
    options = {}
    for key, label, action in rows:
        if action:
            options[key.lower()] = action
            print(f"  [{key}] {label}")
    print("\n  [B] Back   [Q] Quit")
    key = choice()
    require(key in options, "Choose an option shown above.")
    return options[key]


def menu_action(app, key):
    if key == "1":
        if app.recovery:
            return "diagnostics"
        return pick("Install " + app.name, [
            ("1", "Install and start manually", "install-start" if not (app.running or app.service) else None),
            ("2", "Install as a service and start at boot", "service-install" if not app.service else None),
            ("3", "Build and install without starting", "install"),
            ("4", "Move existing installation", "move-data" if app.can_move else None)])
    if key == "2":
        return pick("Uninstall " + app.name, [
            ("1", "Uninstall and keep user data", "uninstall"),
            ("2", "Uninstall and delete user data", "purge" if app.purge_marker else None)])
    if key == "3":
        return pick("Updates", [
            ("1", "Prepare application update", "update" if "update" in app.hooks else None),
            ("2", "Update application and restart", "update-restart" if "update-restart" in app.hooks else None),
            ("3", "Check for a Kido update", "launcher-check"),
            ("4", "Verify and update Kido only", "launcher-update"),
            ("5", "Roll back application", "rollback" if "rollback" in app.hooks else None),
            ("6", "Rebuild from this checkout" + (" and restart" if app.running else ""),
             "rebuild" if "rebuild" in app.hooks and not app.recovery else None)])
    if key == "7":
        return pick("Service management", [
            ("1", "Install service and start at boot", "service-install" if not app.service else None),
            ("2", "Remove registration and keep application", "service-remove" if app.service else None),
            ("3", "Enable start at boot", "enable" if app.service and app.boot != "Enabled" else None),
            ("4", "Disable start at boot", "disable" if app.service and app.boot == "Enabled" else None),
            ("5", "Restore saved service settings and start", "service-restore" if not app.service and app.saved_boot is not None else None),
            ("H", "Manage separate Host helper", "host" if "host" in app.hooks else None)])
    if key == "8":
        return pick("Data management", [
            ("1", "Create a backup", "backup" if app.can_backup else None),
            ("2", "Restore into an unused location", "restore" if not app.can_move else None),
            ("3", "Move existing installation", "move-data" if app.can_move else None)])
    return {"4": "start", "5": "stop", "6": "restart", "9": "diagnostics",
            "l": "logs", "h": "host", "r": "refresh"}.get(key)


def diagnostics(app):
    log("CHECK " + (app.reason or app.recovery or "No installation conflict detected."))
    return pick("Diagnostics and repair", [
        ("1", "Check dependencies and installation", "doctor"),
        ("2", "Rebuild missing program and start service" if app.recovery else "Repair or rebuild the installation",
         ("rebuild-service" if app.service and not app.running else "repair") if app.recovery and not app.system
         else "repair" if not app.recovery else None),
        ("3", "Repair service with existing data", "repair-service" if app.recovery and "repair-service" in app.hooks else None),
        ("4", "Clean up old registration only", "service-remove" if app.recovery and app.service else None),
        ("5", "Fresh service in an empty workspace", "fresh-service" if app.recovery and "fresh-service" in app.hooks else None)])


def dispatch(app, action, yes=False, archive=None):
    if action in ("refresh", "status"):
        return
    if action == "logs":
        logs(app)
    elif action == "doctor":
        log(f"CHECK Executable {app.binary} " + ("available" if app.installed else "missing"))
        log(f"CHECK Service file {app.unit_file} " + ("present" if app.service else "absent"))
        require(not (app.reason or app.recovery), app.reason or app.recovery)
        require(not app.missing, "Missing commands " + ", ".join(app.missing))
    elif action == "host" and "host" in app.hooks:
        app.hook("host")
    elif action == "move-data":
        require(app.can_move and os.getuid() != 0, "Check installation status before moving.")
        with lock(app.home):
            app.check_changes()
            # The app displays its paths and asks once, immediately before the move.
            app.hook(action)
    elif action in ("backup", "restore"):
        path = archive or ask("Enter the archive path or press Enter to go back.")
        if not path:
            raise Back
        transfer(app, action, path, yes)
    elif action in ("launcher-update", "launcher-check"):
        sync_engine(app.cfg, check=action == "launcher-check")
    else:
        require(action, "Choose an available action.")
        app.mutate(action, yes)


def manager(settings):
    while True:
        try:
            app = App(settings)
            app.show()
            def item(num, label, why=""):
                print(f"  [{num}] {label}" + (f"  ({why})" if why else ""))
            print()
            item(1, "Install", "repair needed" if app.recovery else "")
            item(2, "Uninstall", "" if app.targets or app.service else "nothing installed")
            item(3, "Update")
            item(4, "Start", "already running" if app.running else "" if app.installed else "install first")
            item(5, "Stop", "" if app.running else "stopped")
            item(6, "Restart", "" if app.running else "stopped")
            item(7, "Service management")
            item(8, "Backup, restore and move" if app.can_move else "Backup and restore",
                 "stop first" if app.running and not app.can_move else "")
            item(9, "Diagnostics and repair")
            print("\n  [L] View logs   [R] Refresh status   [Q] Quit\n")
            key = ask("Select an option. Press Enter to quit without changes.").lower()
            if key in ("q", ""):
                return
            action = menu_action(app, key)
            if action == "diagnostics":
                action = diagnostics(app)
            dispatch(app, action)
            if action == "launcher-update":
                return
        except Back:
            log("CANCEL No action taken.")
        except ERRORS as exc:
            log(f"ERROR {exc}")
            if ask("Press Enter to return to the menu or Q to quit.").lower() != "q":
                continue
            return


def setup_menu():
    print(f"\n  Kido {VERSION}    Linux application launcher\n")
    print("  [1] Create an app launcher\n  [2] Check for Kido updates\n  [Q] Quit\n")
    key = choice()
    if key == "1":
        name = ask("Enter the application name.")
        entry = ask("Enter the executable path relative to the new launcher.")
        generate(name, None, entry)
    elif key == "2":
        sync_engine({}, check=True)
    else:
        raise Problem("Unknown option. Choose 1, 2 or Q.")


def main():
    cfg = config(APP_BYTES)
    if cfg and len(sys.argv) > 1:
        aliases = {"--menu": "menu", "--install-service": "service-install",
                   "--uninstall-service": "service-remove"}
        sys.argv[1] = aliases.get(sys.argv[1], sys.argv[1])
    parser = argparse.ArgumentParser(description="Kido Linux launcher.")
    parser.add_argument("--version", action="version", version="Kido " + VERSION)
    sub = parser.add_subparsers(dest="cmd")
    sub.add_parser("kido-version")
    sub.add_parser("kido-source-id")
    sub.add_parser("launcher-check")
    update = sub.add_parser("launcher-update")
    update.add_argument("--from", dest="source")
    update.add_argument("--sha256")
    update.add_argument("--release", action="store_true")
    update.add_argument("--yes", action="store_true")
    update.add_argument("--check", action="store_true")
    if not cfg:
        init = sub.add_parser("init", help="Create a launcher without overwriting any file.")
        init.add_argument("name")
        init.add_argument("--entry", required=True)
        init.add_argument("--id")
        init.add_argument("--output")
        init.add_argument("--app-version", default="local")
        init.add_argument("--yes", action="store_true")
    else:
        sub.add_parser("menu")
        sub.add_parser("kido-status", aliases=["status"])
        for action in ("install", "install-start", "uninstall", "purge", "service-install", "service-remove",
                       "enable", "disable", "start", "stop", "restart", "doctor", "logs", "backup", "restore"):
            cmd = sub.add_parser(action)
            if action in ("backup", "restore"):
                cmd.add_argument("archive")
            cmd.add_argument("--yes", action="store_true")
    args = parser.parse_args()
    if args.cmd == "kido-version":
        print("Kido " + VERSION)
    elif args.cmd == "kido-source-id":
        print(source_id())
    elif args.cmd == "init":
        generate(args.name, args.id, args.entry, args.output, args.app_version, args.yes)
    elif args.cmd == "launcher-check":
        sync_engine(cfg, check=True)
    elif args.cmd == "launcher-update":
        sync_engine(cfg, args.source, args.sha256, args.yes, args.check, args.release)
    elif not cfg:
        setup_menu()
    elif args.cmd in (None, "menu", "--menu"):
        manager(cfg)
    elif args.cmd in ("status", "kido-status"):
        app = App(cfg)
        app.show()
        return int(bool(app.reason or app.recovery))
    else:
        dispatch(App(cfg), args.cmd, args.yes, getattr(args, "archive", None))


ERRORS = (Problem, OSError, ValueError, subprocess.SubprocessError, tarfile.TarError, SyntaxError)
try:
    sys.exit(main())
except (Back, Quit):
    log("CANCEL No further action.")
except KeyboardInterrupt:
    log("CANCEL Interrupted. Refresh status before retrying.")
    sys.exit(130)
except ERRORS as error:
    log(f"ERROR {error}")
    sys.exit(1)
KIDO_ENGINE
