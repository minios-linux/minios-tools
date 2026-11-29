"""Resolve the effective MiniOS data directory without inspecting its contents."""

from contextlib import ExitStack
import os
from pathlib import Path
import stat
import sys


RUNTIME_DIR = Path("/run/initramfs")
SCOPES = ("data", "iso", "toram")
MAX_RECORD_SIZE = 4096
DIRECTORY_FLAGS = os.O_PATH | os.O_DIRECTORY | os.O_NOFOLLOW


class InvalidRuntimeState(ValueError):
    """An authoritative boot record or the selected directory is invalid."""


def at_or_below(path, scope):
    try:
        path.relative_to(scope)
    except ValueError:
        return False
    return True


def contains_controls(value):
    return any(byte < 0x20 or byte == 0x7F for byte in value)


def require_trusted(metadata, kind):
    if metadata.st_uid != 0 or metadata.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
        raise InvalidRuntimeState("{} has unsafe ownership or permissions".format(kind))


def read_record(runtime_fd, name):
    parts = name.split("/")
    with ExitStack() as stack:
        parent = runtime_fd
        try:
            # Open the protected log directory chain relative to the trusted
            # initramfs directory; do not follow even an in-tree symlink.
            for part in parts[:-1]:
                parent = os.open(part, DIRECTORY_FLAGS, dir_fd=parent)
                stack.callback(os.close, parent)
                require_trusted(os.fstat(parent), "boot record directory")
            fd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        except FileNotFoundError:
            return None
        with os.fdopen(fd, "rb") as record:
            metadata = os.fstat(record.fileno())
            if not stat.S_ISREG(metadata.st_mode):
                raise InvalidRuntimeState("boot record is not a regular file")
            require_trusted(metadata, "boot record")
            value = record.read(MAX_RECORD_SIZE + 1)
        if len(value) > MAX_RECORD_SIZE:
            raise InvalidRuntimeState("boot record is too long")
        if value.endswith(b"\n"):
            value = value[:-1]
        if not value or contains_controls(value):
            raise InvalidRuntimeState("boot record must contain exactly one path")
        return os.fsdecode(value)


def canonical_directory(candidate, scope):
    # Resolve even a missing target so a dangling symlink cannot hide an escape.
    directory = candidate.resolve()
    if not at_or_below(directory, scope) or contains_controls(os.fsencode(directory)):
        raise InvalidRuntimeState("data directory escapes its initramfs scope or is not a single line")
    try:
        mode = directory.stat().st_mode
    except FileNotFoundError:
        return None
    if not stat.S_ISDIR(mode):
        raise InvalidRuntimeState("data path is not a directory")
    return directory


def marker_directory(value, initramfs, runtime_dir):
    # Validate the recorded spelling in the runtime namespace as seen by
    # callers, even if the namespace itself has another canonical spelling.
    try:
        relative = Path(value).relative_to(initramfs)
    except ValueError:
        raise InvalidRuntimeState("data path marker is outside the initramfs") from None
    path = runtime_dir / relative
    memory = runtime_dir / "memory"
    if ".." not in path.parts:
        for name in SCOPES:
            scope = memory / name
            if at_or_below(path, scope):
                directory = canonical_directory(path, scope)
                if directory is None:
                    raise InvalidRuntimeState("recorded data directory does not exist")
                return directory
    raise InvalidRuntimeState("data path marker is not an absolute path in a supported scope")


def legacy_candidate(value, memory):
    if value == "../iso/minios":
        return memory / "iso/minios", memory / "iso"
    # Old initrds wrote the medium-relative `from` value, even with a leading /.
    relative = Path(value.lstrip("/"))
    if ".." in relative.parts:
        raise InvalidRuntimeState("unsupported parent traversal in from.log")
    scope = memory / "data"
    return scope / relative, scope


def resolve_data_path(initramfs=RUNTIME_DIR):
    """Return a canonical Path or None; raise InvalidRuntimeState on bad state."""
    try:
        initramfs = Path(initramfs)
        with ExitStack() as stack:
            try:
                runtime_fd = os.open(str(initramfs), DIRECTORY_FLAGS)
            except FileNotFoundError:
                return None
            stack.callback(os.close, runtime_fd)
            require_trusted(os.fstat(runtime_fd), "initramfs directory")
            runtime_dir = initramfs.resolve(strict=True)
            memory = runtime_dir / "memory"
            marker = read_record(runtime_fd, "minios-data-path")
            if marker is not None:
                return marker_directory(marker, initramfs, runtime_dir)

            legacy_paths = set()
            for log in ("var/log/from.log", "log/from.log"):
                value = read_record(runtime_fd, log)
                if value is not None:
                    legacy_paths.add(legacy_candidate(value, memory))
        if len(legacy_paths) > 1:
            raise InvalidRuntimeState("conflicting from.log records")

        selected = canonical_directory(*next(iter(legacy_paths))) if legacy_paths else None
        # The old log records the original medium, not the result of copy_to_ram.
        # The original path can legitimately be absent after a RAM boot.
        toram = memory / "toram"
        ram_data = canonical_directory(toram, toram)
        if ram_data is not None:
            return ram_data
        if legacy_paths:
            if selected is None:
                raise InvalidRuntimeState("data directory from from.log does not exist")
            return selected

        for name in ("data", "iso"):
            scope = memory / name
            directory = canonical_directory(scope / "minios", scope)
            if directory is not None:
                return directory
        return None
    except (OSError, RuntimeError) as error:
        raise InvalidRuntimeState("cannot resolve initramfs data directory") from error


def main(argv, initramfs=RUNTIME_DIR):
    if argv:
        print("Usage: minios-data-path", file=sys.stderr)
        return 2
    try:
        directory = resolve_data_path(initramfs)
    except InvalidRuntimeState as error:
        print("minios-data-path: {}".format(error), file=sys.stderr)
        return 2
    if directory is None:
        return 1
    sys.stdout.buffer.write(os.fsencode(directory) + b"\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
