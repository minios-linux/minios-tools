"""Identify package-state formats without reading the writable dpkg database."""

import errno
import os
import pwd
import re
import shutil
import stat
import subprocess
import tempfile
from contextlib import ExitStack


class PackageStateError(ValueError):
    pass


STATE_TOOL = "/usr/bin/minios-dpkg-state"


def require_state_tool(path=STATE_TOOL):
    if not os.access(path, os.X_OK):
        raise PackageStateError("format-1 package modules require minios-dpkg-state from current MiniOS Live Config")
    return path


def package_format(has_legacy, has_format1):
    if has_legacy and has_format1:
        raise PackageStateError("mixed legacy and format-1 package modules; rebuild the module chain")
    if has_legacy:
        return "legacy"
    if has_format1:
        return "format-1"
    return "none"


def chain_format(formats):
    present = set(formats)
    return package_format("legacy" in present, "format-1" in present)


def tree_format(root):
    fd = os.open(root, os.O_PATH | os.O_DIRECTORY)
    try:
        for component in ("var", "lib", "dpkg"):
            try:
                child = os.open(component, os.O_PATH | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            except FileNotFoundError:
                return "none"
            except OSError as error:
                if error.errno in (errno.ENOTDIR, errno.ELOOP):
                    raise PackageStateError("invalid module dpkg path in {}".format(os.fsdecode(root)))
                raise
            os.close(fd)
            fd = child

        formats = []
        for name, kind, value in (("status", stat.S_ISREG, "legacy"),
                                  ("status.d", stat.S_ISDIR, "format-1")):
            try:
                metadata = os.stat(name, dir_fd=fd, follow_symlinks=False)
            except FileNotFoundError:
                continue
            if not kind(metadata.st_mode):
                raise PackageStateError("invalid module dpkg {} in {}".format(name, os.fsdecode(root)))
            formats.append(value)
        return chain_format(formats)
    finally:
        os.close(fd)


def mounted_tree_formats(lowerdirs):
    """Resolve paths left behind by initramfs pivot_root."""
    for path in lowerdirs:
        for candidate in (path, b"/run/initramfs" + path, b"/lib/live/mount" + path):
            try:
                yield tree_format(candidate)
                break
            except FileNotFoundError:
                continue
        else:
            raise PackageStateError("unresolved module branch: {}".format(os.fsdecode(path)))


def live_module_lowers(lowerdirs):
    # Read-only persistence layers can carry a writable-session status file.
    # Only module branches determine which format should be published.
    return [path for path in lowerdirs if os.path.basename(os.path.dirname(path)) == b"bundles"]


def archive_format(unsquashfs, image, pass_fds=(), check_ancestors=False):
    prefix = b"__MINIOS_DPKG__"
    db = prefix + b"/var/lib/dpkg"
    command = [unsquashfs, "-ll", "-d", prefix, image]
    if not check_ancestors:
        command.extend(["var/lib/dpkg/status", "var/lib/dpkg/status.d"])
    # A targeted listing includes the root even when neither requested path exists.
    entry = re.compile(br"^(.).{9}\s+\S+\s+.+?\s+\d{4}-\d\d-\d\d \d\d:\d\d (.*)$")
    directories = (prefix, prefix + b"/var", prefix + b"/var/lib", db)
    wanted = directories + (db + b"/status", db + b"/status.d")
    kinds = {}
    with subprocess.Popen(command, stdout=subprocess.PIPE, pass_fds=pass_fds,
                          env={"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C"}) as process:
        for line in process.stdout:
            match = entry.match(line)
            if match is None:
                continue
            kind, path = match.groups()
            if kind == b"l":
                path = path.split(b" -> ", 1)[0]
            if path in wanted:
                if path in kinds:
                    raise PackageStateError("ambiguous SquashFS package-state listing: {}".format(os.fsdecode(image)))
                kinds[path] = kind
        if process.wait():
            raise PackageStateError("cannot read SquashFS package state: {}".format(os.fsdecode(image)))
    if kinds.get(prefix) != b"d":
        raise PackageStateError("invalid SquashFS package-state listing: {}".format(os.fsdecode(image)))
    for path in directories:
        if path in kinds and kinds[path] != b"d":
            raise PackageStateError("invalid module dpkg path: {}".format(os.fsdecode(image)))
    legacy = kinds.get(db + b"/status")
    format1 = kinds.get(db + b"/status.d")
    if legacy not in (None, b"-") or format1 not in (None, b"d"):
        raise PackageStateError("invalid module dpkg status: {}".format(os.fsdecode(image)))
    return package_format(legacy is not None, format1 is not None)


def validate_format1_archive(unsquashfs, fd, archive_kind):
    """Run the format-1 validator on the archive's dpkg metadata alone."""
    state_tool = require_state_tool()
    paths = ["var/lib/dpkg/" + name for name in (
        "status.d", "status", "updates", "status-old", ".wh.status",
        ".wh.status-old", ".minios-build", ".minios-merge")]
    image = "/proc/self/fd/{}".format(fd)
    env = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C"}
    with tempfile.TemporaryDirectory(prefix="minios-package-state-", dir="/tmp") as work, ExitStack() as stack:
        destination = os.path.join(work, "extract")
        os.mkdir(destination, 0o700)
        drop_privileges = None
        if os.geteuid() == 0:
            unprivileged = pwd.getpwnam("nobody")
            os.chown(destination, unprivileged.pw_uid, unprivileged.pw_gid)

            def drop_privileges():
                os.setgroups([])
                os.setgid(unprivileged.pw_gid)
                os.setuid(unprivileged.pw_uid)

            # Unsquashfs must reopen the input. An inherited descriptor does
            # not grant the extractor read access when the archive is private.
            if subprocess.call(["/usr/bin/test", "-r", image], pass_fds=(fd,),
                               preexec_fn=drop_privileges, env=env) != 0:
                snapshot = stack.enter_context(tempfile.TemporaryFile(dir=work))
                with os.fdopen(os.dup(fd), "rb") as source:
                    source.seek(0)
                    shutil.copyfileobj(source, snapshot)
                snapshot.flush()
                os.fchmod(snapshot.fileno(), 0o644)
                path = "/proc/self/fd/{}".format(snapshot.fileno())
                fd = stack.enter_context(open(path, "rb")).fileno()
                image = "/proc/self/fd/{}".format(fd)

        # cwd is reached before dropping privileges. The outer directory
        # remains private to the caller, even from other nobody processes.
        result = subprocess.run(
            [unsquashfs, "-no-xattrs", "-d", "root", image] + paths,
            cwd=destination, pass_fds=(fd,), preexec_fn=drop_privileges,
            env=env, stdout=subprocess.DEVNULL)
        root = os.path.join(destination, "root")
        if result.returncode or tree_format(root) != archive_kind:
            raise PackageStateError("cannot extract SquashFS package metadata for validation")
        if subprocess.call([state_tool, "validate", root]) != 0:
            raise PackageStateError("invalid format-1 module package state")
