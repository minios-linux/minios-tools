#!/usr/bin/env python3
# Filesystem engine for MiniOS Tools converters and module-store operations.
# Validates staged content, computes identities, and performs no-follow,
# no-replace filesystem mutations.
from __future__ import print_function

import ctypes
import errno
import fcntl
import hashlib
import json
import os
import pwd
import shutil
import signal
import stat
import subprocess
import sys
import sysconfig
import tempfile

if __package__ in (None, ""):
    sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
from minios_package_state import (
    PackageStateError, archive_format, chain_format, live_module_lowers,
    mounted_tree_formats, require_state_tool, tree_format, validate_format1_archive,
)


BLOCK_SIZE = 1024 * 1024
RENAME_NOREPLACE = 1
RENAME_EXCHANGE = 2
MODULE_ORIGIN_FILE = '.minios-module-origin.json'
KEEP_WORKSPACE = '.keep-original'


def read_module_origin(root_fd):
    try:
        descriptor = os.open(MODULE_ORIGIN_FILE, os.O_RDONLY | os.O_NOFOLLOW |
                             os.O_NONBLOCK, dir_fd=root_fd)
    except FileNotFoundError:
        return None
    try:
        metadata = os.fstat(descriptor)
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_size > 4096:
            fail(3, 'invalid extracted-module origin record')
        with os.fdopen(os.dup(descriptor), 'r', encoding='utf-8') as stream:
            value = json.load(stream)
    except (ValueError, UnicodeError):
        fail(3, 'invalid extracted-module origin record')
    finally:
        os.close(descriptor)
    if (not isinstance(value, dict) or
            value.get('product') != 'minios-extracted-module' or
            type(value.get('schema_version')) is not int or
            value.get('schema_version') != 1 or
            type(value.get('ownership_preserved')) is not bool or
            not isinstance(value.get('source_sha256'), str) or
            len(value['source_sha256']) != 64 or
             any(ch not in '0123456789abcdef' for ch in value['source_sha256'])):
        fail(3, 'invalid extracted-module origin record')
    if 'package_state_format' in value:
        if value['package_state_format'] not in ('none', 'legacy', 'format-1'):
            fail(3, 'invalid package-state format in extracted-module origin record')
        if value['ownership_preserved'] and (
                metadata.st_uid != os.geteuid() or metadata.st_mode & 0o022):
            fail(3, 'untrusted extracted-module package-state provenance')
    return value


def command_source_origin(arguments):
    if len(arguments) != 1:
        fail(2, 'source-origin requires SOURCE_DIR')
    root_fd = os.open(arguments[0], os.O_RDONLY | os.O_DIRECTORY)
    try:
        origin = read_module_origin(root_fd)
    finally:
        os.close(root_fd)
    if origin is None:
        print('folder')
    elif not origin['ownership_preserved']:
        fail(3, 'source was extracted without preserving ownership; '
             'extract the original module again as root with '
             'sb2dir --keep-ownership before repackaging')
    else:
        print('module')


def write_module_origin(root_fd, source_digest):
    """Publish provenance with the tree, without changing root attributes."""
    origin = {
        'product': 'minios-extracted-module',
        'schema_version': 1,
        'source_sha256': source_digest,
        'ownership_preserved': os.geteuid() == 0,
    }
    try:
        # Inspect the private tree produced from the retained archive. An
        # unusual tree may still be extracted for inspection without granting
        # it the format-preserving repack path.
        origin['package_state_format'] = tree_format("/proc/self/fd/{}".format(root_fd))
    except PackageStateError:
        pass
    metadata = os.fstat(root_fd)
    try:
        os.fchmod(root_fd, stat.S_IMODE(metadata.st_mode) | stat.S_IWUSR)
        descriptor = os.open(MODULE_ORIGIN_FILE,
                             os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                             0o644, dir_fd=root_fd)
        with os.fdopen(descriptor, 'w', encoding='utf-8') as stream:
            json.dump(origin, stream, sort_keys=True)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
    except FileExistsError:
        fail(3, 'module contains reserved origin record ' + MODULE_ORIGIN_FILE)
    finally:
        os.fchmod(root_fd, stat.S_IMODE(metadata.st_mode))
        os.utime(root_fd, ns=(metadata.st_atime_ns, metadata.st_mtime_ns))

# MiniOS reserves 1000..60000 for ordinary users/groups. Keep service,
# dynamic-system and nobody IDs. Home and optional application data are exempt.
PRESERVED_OWNERSHIP_TREES = ('home', 'opt')
ROOT_OWNED_DIRECTORIES = (
    'usr', 'etc', 'bin', 'sbin', 'lib', 'lib32', 'lib64', 'libx32', 'boot', 'root',
    'dev', 'home', 'media', 'mnt', 'opt', 'proc', 'run', 'srv', 'sys', 'tmp', 'var',
)


def module_ownership(relative_path, metadata):
    """Ownership in the module; never change the source inode."""
    parts = relative_path.split('/') if relative_path else []
    uid, gid = metadata.st_uid, metadata.st_gid
    if not parts or (len(parts) == 1 and parts[0] in ROOT_OWNED_DIRECTORIES
                     and (stat.S_ISDIR(metadata.st_mode)
                          or stat.S_ISLNK(metadata.st_mode))):
        return 0, 0
    if parts[0] not in PRESERVED_OWNERSHIP_TREES:
        uid = 0 if 1000 <= uid <= 60000 else uid
        gid = 0 if 1000 <= gid <= 60000 else gid
    return uid, gid


def ownership_hardlink_conflict(root_fd):
    """One SquashFS inode cannot have different owners at different paths."""
    owners = {}

    def visit(directory_fd, prefix):
        for name in os.listdir(directory_fd):
            metadata = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
            path = prefix + name
            if stat.S_ISDIR(metadata.st_mode):
                child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                                dir_fd=directory_fd)
                try:
                    if visit(child, path + '/'):
                        return True
                finally:
                    os.close(child)
            elif metadata.st_nlink > 1:
                identity = metadata.st_dev, metadata.st_ino
                owner = module_ownership(path, metadata)
                if identity in owners and owners[identity] != owner:
                    return True
                owners[identity] = owner
        return False

    return visit(root_fd, '')


def command_ownership_options(arguments):
    if len(arguments) != 1:
        fail(2, 'ownership-options requires SOURCE_DIR')
    # dir2sb passes its retained /proc/PID/fd/N directory, so follow that
    # reference directly rather than resolving its potentially renamed path.
    root_fd = os.open(arguments[0], os.O_RDONLY | os.O_DIRECTORY)
    try:
        conflict = ownership_hardlink_conflict(root_fd)
    finally:
        os.close(root_fd)
    normalize = ' && '.join('!subpathname(/{})'.format(path)
                           for path in PRESERVED_OWNERSHIP_TREES)
    directories = ' || '.join('pathname(/{})'.format(path)
                             for path in ROOT_OWNED_DIRECTORIES)
    for action in (
            'uid(0)@uid_range(1000,60000) && ({})'.format(normalize),
            'gid(0)@gid_range(1000,60000) && ({})'.format(normalize),
            'guid(0,0)@pathname(/) || ((type(d) || type(l)) && ({}))'.format(
                directories)):
        print('-action')
        print(action)
    if conflict:
        # Actions operate on shared inodes. Split links only for an input with
        # conflicting ownership rules, or /usr could also change a /home file.
        # SquashFS data deduplication still avoids duplicating file contents.
        print('-no-hardlinks')


class EngineError(Exception):
    """A recoverable converter failure with a stable exit status."""

    def __init__(self, status, message):
        super(EngineError, self).__init__(message)
        self.status = status
        self.message = message


def fail(status, message):
    raise EngineError(status, message)


def emit_error(message):
    sys.stderr.write("E: {}\n".format(message))
    sys.stderr.flush()


def open_absolute_directory(path):
    """Open an absolute directory without ever following a symlink component."""
    path_bytes = os.path.abspath(os.fsencode(path))
    descriptor = os.open(b"/", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for component in path_bytes.split(b"/"):
            if not component:
                continue
            next_descriptor = os.open(
                component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                dir_fd=descriptor)
            os.close(descriptor)
            descriptor = next_descriptor
        return descriptor
    except OSError:
        os.close(descriptor)
        raise


def _syscall_abi(machine=None, multiarch=None, pointer_size=None):
    machine = machine or os.uname().machine
    if multiarch is None:
        multiarch = sysconfig.get_config_var("MULTIARCH") or ""
    pointer_size = pointer_size or ctypes.sizeof(ctypes.c_void_p)
    token = multiarch.split("-", 1)[0]
    aliases = {
        "amd64": "x86_64",
        "arm64": "aarch64",
        "armv7l": "arm",
        "i386": "i386",
        "i486": "i386",
        "i586": "i386",
        "i686": "i386",
        "powerpc64le": "ppc64le",
    }
    if token in aliases:
        return aliases[token]
    if token in ("aarch64", "arm", "ppc64", "ppc64le", "riscv64", "s390x",
                 "x86_64"):
        return token
    if machine in ("i386", "i486", "i586", "i686", "x86_64"):
        return "x86_64" if pointer_size == 8 else "i386"
    return aliases.get(machine, machine)


def _load_renameat2(force_syscall=False):
    try:
        libc = ctypes.CDLL(None, use_errno=True)
    except OSError:
        return None
    if not force_syscall:
        try:
            symbol = libc.renameat2
        except AttributeError:
            pass
        else:
            symbol.restype = ctypes.c_int
            symbol.argtypes = [
                ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p,
                ctypes.c_uint]
            return symbol

    numbers = {
        "aarch64": 276,
        "arm": 382,
        "i386": 353,
        "ppc64": 357,
        "ppc64le": 357,
        "riscv64": 276,
        "s390x": 347,
        "x86_64": 316,
    }
    number = numbers.get(_syscall_abi())
    if number is None:
        return None
    syscall = libc.syscall
    syscall.restype = ctypes.c_long

    def call(source_fd, source, target_fd, target, flags):
        return syscall(
            ctypes.c_long(number), ctypes.c_int(source_fd),
            ctypes.c_char_p(source), ctypes.c_int(target_fd),
            ctypes.c_char_p(target), ctypes.c_uint(flags))

    return call


_RENAMEAT2 = _load_renameat2()


def rename_noreplace(source_fd, source, target_fd, target, allow_link_fallback):
    """Atomically publish ``source`` as ``target`` refusing to overwrite.

    Uses ``renameat2(RENAME_NOREPLACE)`` when the kernel and filesystem
    support it. If permitted, a hard link also publishes a regular file
    without overwriting the target, but removing the old name is a separate
    operation. Callers that cannot expose both names must use a true rename.
    """
    source_bytes = source if isinstance(source, bytes) else os.fsencode(source)
    target_bytes = target if isinstance(target, bytes) else os.fsencode(target)
    if _RENAMEAT2 is not None:
        result = _RENAMEAT2(source_fd, source_bytes, target_fd,
                            target_bytes, RENAME_NOREPLACE)
        if result == 0:
            return
        code = ctypes.get_errno()
        if code == errno.EEXIST:
            fail(4, "output path already exists: {}".format(
                os.fsdecode(target_bytes)))
        if code not in (errno.ENOSYS, errno.EINVAL, errno.ENOTTY):
            raise OSError(code, os.strerror(code))
    if allow_link_fallback:
        source_metadata = os.stat(
            source_bytes, dir_fd=source_fd, follow_symlinks=False)
        source_identity = (source_metadata.st_dev, source_metadata.st_ino)
        try:
            os.link(source_bytes, target_bytes, src_dir_fd=source_fd,
                    dst_dir_fd=target_fd, follow_symlinks=False)
        except FileExistsError:
            fail(4, "output path already exists: {}".format(
                os.fsdecode(target_bytes)))
        try:
            os.unlink(source_bytes, dir_fd=source_fd)
        except OSError:
            target_metadata = os.stat(
                target_bytes, dir_fd=target_fd, follow_symlinks=False)
            if ((target_metadata.st_dev, target_metadata.st_ino) ==
                    source_identity):
                os.unlink(target_bytes, dir_fd=target_fd)
            raise
        return
    fail(5, "atomic no-replace rename is unsupported")


def hash_regular_fd(descriptor):
    digest = hashlib.sha256()
    total = 0
    os.lseek(descriptor, 0, os.SEEK_SET)
    while True:
        block = os.read(descriptor, BLOCK_SIZE)
        if not block:
            break
        total += len(block)
        digest.update(block)
    return total, digest.hexdigest()


def scan_tree(root_fd, sync_contents=False):
    """Walk ``root_fd`` and return (entries, bytes, special_found)."""
    entries = 0
    total_bytes = 0
    stack = [root_fd]
    opened = [root_fd]
    special = False
    try:
        while stack:
            current = stack.pop()
            if sync_contents:
                fsync_directory(current)
            for name in os.listdir(current):
                metadata = os.stat(name, dir_fd=current, follow_symlinks=False)
                mode = metadata.st_mode
                entries += 1
                if stat.S_ISDIR(mode):
                    child = os.open(
                        name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                        dir_fd=current)
                    opened.append(child)
                    stack.append(child)
                elif stat.S_ISREG(mode):
                    total_bytes += metadata.st_size
                    if sync_contents:
                        content_fd = os.open(
                            name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                            dir_fd=current)
                        try:
                            content = os.fstat(content_fd)
                            if (not stat.S_ISREG(content.st_mode) or
                                    (content.st_dev, content.st_ino) !=
                                    (metadata.st_dev, metadata.st_ino)):
                                fail(5, "staged file identity changed")
                            os.fsync(content_fd)
                        finally:
                            os.close(content_fd)
                elif stat.S_ISLNK(mode):
                    continue
                elif (stat.S_ISBLK(mode) or stat.S_ISCHR(mode) or
                      stat.S_ISFIFO(mode) or stat.S_ISSOCK(mode)):
                    special = True
        return entries, total_bytes, special
    finally:
        for descriptor in reversed(opened[1:]):
            try:
                os.close(descriptor)
            except OSError:
                pass


def remove_tree(parent_fd, name):
    """Recursively remove an object below a private directory."""
    try:
        metadata = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return True
    if not stat.S_ISDIR(metadata.st_mode):
        try:
            current = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
            if ((current.st_dev, current.st_ino) !=
                    (metadata.st_dev, metadata.st_ino)):
                return False
            os.unlink(name, dir_fd=parent_fd)
        except FileNotFoundError:
            pass
        return True
    try:
        directory_fd = os.open(
            name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
            dir_fd=parent_fd)
    except FileNotFoundError:
        return True
    try:
        opened = os.fstat(directory_fd)
        if ((opened.st_dev, opened.st_ino) !=
                (metadata.st_dev, metadata.st_ino)):
            return False
        for child in os.listdir(directory_fd):
            if not remove_tree(directory_fd, child):
                return False
    finally:
        os.close(directory_fd)
    try:
        current = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
        if ((current.st_dev, current.st_ino) !=
                (metadata.st_dev, metadata.st_ino)):
            return False
        os.rmdir(name, dir_fd=parent_fd)
    except FileNotFoundError:
        pass
    return True


def parse_identity(device_text, inode_text):
    try:
        return int(device_text), int(inode_text)
    except ValueError:
        fail(2, "invalid workspace identity")


def open_workspace(parent_fd, name, expected):
    name_bytes = os.fsencode(name)
    if not name or b"/" in name_bytes or name in (".", ".."):
        fail(2, "invalid workspace name")
    descriptor = os.open(
        name_bytes, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
        dir_fd=parent_fd)
    metadata = os.fstat(descriptor)
    if ((metadata.st_dev, metadata.st_ino) != expected or
            metadata.st_uid != os.geteuid() or
            stat.S_IMODE(metadata.st_mode) != 0o700):
        os.close(descriptor)
        fail(5, "workspace identity or permissions changed")
    return descriptor


def remove_workspace(parent_fd, name, expected, lock=False):
    descriptor = open_workspace(parent_fd, name, expected)
    try:
        if lock:
            fcntl.flock(descriptor, fcntl.LOCK_EX)
        children = os.listdir(descriptor)
        if KEEP_WORKSPACE in children:
            fail(5, "workspace holds an in-place conversion backup")
        for child in children:
            if not remove_tree(descriptor, child):
                fail(5, "workspace cleanup failed")
    finally:
        os.close(descriptor)
    current = os.stat(os.fsencode(name), dir_fd=parent_fd,
                      follow_symlinks=False)
    if (current.st_dev, current.st_ino) != expected:
        fail(5, "workspace identity changed during cleanup")
    os.rmdir(os.fsencode(name), dir_fd=parent_fd)


def command_create_workspace(arguments):
    if len(arguments) != 2:
        fail(2, "create-workspace requires PARENT PREFIX")
    parent, prefix = arguments
    prefix_bytes = os.fsencode(prefix)
    if not prefix or b"/" in prefix_bytes:
        fail(2, "invalid workspace prefix")
    parent_fd = open_absolute_directory(parent)
    try:
        parent_metadata = os.fstat(parent_fd)
        mode = stat.S_IMODE(parent_metadata.st_mode)
        if mode & 0o022 and not mode & stat.S_ISVTX:
            fail(5, "workspace parent is writable without sticky protection")
        for _ in range(128):
            name = prefix + os.urandom(12).hex()
            try:
                os.mkdir(os.fsencode(name), 0o700, dir_fd=parent_fd)
            except FileExistsError:
                continue
            descriptor = os.open(
                os.fsencode(name),
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                dir_fd=parent_fd)
            try:
                os.fchmod(descriptor, 0o700)
                metadata = os.fstat(descriptor)
            finally:
                os.close(descriptor)
            print("{} {} {}".format(
                name, metadata.st_dev, metadata.st_ino))
            return
    finally:
        os.close(parent_fd)
    fail(4, "cannot reserve a private workspace")


def command_cleanup_workspace(arguments):
    if len(arguments) not in (4, 5) or (len(arguments) == 5 and arguments[4] != "in-place"):
        fail(2, "cleanup-workspace requires PARENT NAME DEVICE INODE [in-place]")
    parent, name, device_text, inode_text = arguments[:4]
    parent_fd = open_absolute_directory(parent)
    try:
        remove_workspace(
            parent_fd, name, parse_identity(device_text, inode_text),
            lock=len(arguments) == 5)
        fsync_directory(parent_fd)
    finally:
        os.close(parent_fd)


def require_absent(parent_fd, name):
    try:
        os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    fail(4, "output path already exists: {}".format(os.fsdecode(name)))


def rollback_published(parent_fd, name, expected, directory):
    try:
        current = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    if (current.st_dev, current.st_ino) != expected:
        fail(5, "published output identity changed; refusing rollback")
    if directory:
        if not remove_tree(parent_fd, name):
            fail(5, "published directory rollback failed")
    else:
        os.unlink(name, dir_fd=parent_fd)
    fsync_directory(parent_fd)


def fsync_directory(parent_fd):
    try:
        os.fsync(parent_fd)
    except OSError as error:
        if error.errno not in (errno.EINVAL, errno.ENOTSUP, getattr(
                errno, "EOPNOTSUPP", errno.ENOTSUP)):
            raise


def entry_identity(parent_fd, name):
    metadata = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    return metadata.st_dev, metadata.st_ino


def rename_exchange(parent_fd, target, workspace_fd, staged):
    if _RENAMEAT2 is not None:
        if _RENAMEAT2(parent_fd, target, workspace_fd, staged, RENAME_EXCHANGE) == 0:
            return
        code = ctypes.get_errno()
        if code not in (errno.EINVAL, errno.EOPNOTSUPP, errno.ENOSYS):
            raise OSError(code, os.strerror(code))
    fail(5, "cannot exchange the source and result atomically on this filesystem; "
         "specify a separate, non-existing output path")


def mount_id(descriptor):
    with open("/proc/self/fdinfo/{}".format(descriptor), "rb") as stream:
        for line in stream:
            if line.startswith(b"mnt_id:"):
                return line.split()[1]
    fail(5, "cannot determine source mount identity")


def backup_signature(metadata, root=False):
    # renameat2 changes the root inode's ctime even when its contents stay put.
    return (metadata.st_dev, metadata.st_ino, metadata.st_mode, metadata.st_uid,
            metadata.st_gid, metadata.st_size, metadata.st_mtime_ns,
            0 if root else metadata.st_ctime_ns)


def check_backup_directory(descriptor, filesystem_mount):
    metadata = os.fstat(descriptor)
    if mount_id(descriptor) != filesystem_mount:
        fail(5, "backup directory crosses a mount")
    if metadata.st_uid != os.geteuid() or metadata.st_mode & 0o022:
        fail(5, "backup contains a directory writable by other users")


def open_backup_directory(parent_fd, name, identity, filesystem_mount):
    descriptor = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                         dir_fd=parent_fd)
    try:
        metadata = os.fstat(descriptor)
        if (metadata.st_dev, metadata.st_ino) != identity:
            fail(5, "backup directory identity changed")
        check_backup_directory(descriptor, filesystem_mount)
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def snapshot_backup_tree(descriptor, digest, filesystem_mount, plan):
    entries = {} if plan else None
    for name in sorted(os.listdir(descriptor)):
        metadata = os.stat(name, dir_fd=descriptor, follow_symlinks=False)
        signature = backup_signature(metadata)
        digest.update(os.fsencode(name) + b'\0' + repr(signature).encode('ascii') + b'\0')
        children = None
        if stat.S_ISDIR(metadata.st_mode):
            child_fd = open_backup_directory(descriptor, name, signature[:2],
                                             filesystem_mount)
            try:
                children = snapshot_backup_tree(child_fd, digest, filesystem_mount, plan)
            finally:
                os.close(child_fd)
        if plan:
            entries[name] = (signature, children)
    digest.update(b'\0')
    return entries


def snapshot_original(descriptor, directory, plan=False):
    metadata = os.fstat(descriptor)
    digest = hashlib.sha256(repr(backup_signature(metadata, root=True)).encode('ascii'))
    entries = None
    filesystem_mount = mount_id(descriptor)
    if directory:
        check_backup_directory(descriptor, filesystem_mount)
        from minios_savechanges_engine import CaptureError, nested_mount_paths
        pathname = os.readlink(os.fsencode("/proc/self/fd/{}".format(descriptor)))
        try:
            if nested_mount_paths("/proc/self/mountinfo", pathname):
                fail(5, "backup contains a mount")
        except CaptureError as error:
            fail(5, str(error))
        entries = snapshot_backup_tree(descriptor, digest, filesystem_mount, plan)
    return digest.hexdigest(), entries, filesystem_mount


def purge_backup_tree(descriptor, entries, filesystem_mount):
    check_backup_directory(descriptor, filesystem_mount)
    if set(os.listdir(descriptor)) != entries.keys():
        fail(5, "backup directory entries changed")
    for name, (signature, children) in entries.items():
        current = os.stat(name, dir_fd=descriptor, follow_symlinks=False)
        # Unlinking another name for a hard link changes ctime; the inode,
        # type, metadata and data size/mtime must still match.
        if backup_signature(current)[:-1] != signature[:-1]:
            fail(5, "backup entry changed before cleanup")
        if children is None:
            # unlink never follows a symlink and the kernel rejects mounted files.
            os.unlink(name, dir_fd=descriptor)
        else:
            child_fd = open_backup_directory(descriptor, name, signature[:2],
                                             filesystem_mount)
            try:
                purge_backup_tree(child_fd, children, filesystem_mount)
                if entry_identity(descriptor, name) != signature[:2]:
                    fail(5, "backup directory identity changed before removal")
                os.rmdir(name, dir_fd=descriptor)
            finally:
                os.close(child_fd)


def discard_original(parent_fd, target, published_identity, workspace_name,
                     workspace_fd, staged, source_fd, source_is_directory,
                     source_identity, saved_snapshot):
    if entry_identity(workspace_fd, staged) != source_identity:
        fail(5, "original identity changed before cleanup")
    snapshot, entries, filesystem_mount = snapshot_original(
        source_fd, source_is_directory, plan=True)
    if snapshot != saved_snapshot:
        fail(5, "original changed during conversion, or could not be verified before it")
    if set(os.listdir(workspace_fd)) != {os.fsdecode(staged), KEEP_WORKSPACE}:
        fail(5, "private workspace contains unexpected entries")
    if entry_identity(parent_fd, target) != published_identity:
        fail(5, "published result changed before cleanup")

    # Before this point cancellation leaves the whole backup. Once deletion
    # starts, defer ordinary termination signals until the cleanup finishes.
    deferred = {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}
    old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, deferred)
    try:
        if signal.sigpending() & deferred:
            fail(5, "cleanup was interrupted")
        if entry_identity(workspace_fd, staged) != source_identity:
            fail(5, "original identity changed after cleanup validation")
        if source_is_directory:
            purge_backup_tree(source_fd, entries, filesystem_mount)
            if entry_identity(workspace_fd, staged) != source_identity:
                fail(5, "original identity changed before removal")
            os.rmdir(staged, dir_fd=workspace_fd)
        else:
            os.unlink(staged, dir_fd=workspace_fd)
        fsync_directory(workspace_fd)
        workspace = os.fstat(workspace_fd)
        if entry_identity(parent_fd, workspace_name) != (workspace.st_dev, workspace.st_ino):
            fail(5, "workspace identity changed before removal")
        os.unlink(KEEP_WORKSPACE, dir_fd=workspace_fd)
        os.rmdir(workspace_name, dir_fd=parent_fd)
        fsync_directory(parent_fd)
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)


def check_in_place(parent_fd, target, source_fd, source_is_directory):
    if not target or b"/" in target or target in (b".", b".."):
        fail(2, "invalid in-place target name")
    parent = os.fstat(parent_fd)
    source = os.fstat(source_fd)
    expected_type = stat.S_ISDIR if source_is_directory else stat.S_ISREG
    if (parent.st_uid != os.geteuid() or parent.st_mode & 0o022 or
            source.st_uid != os.geteuid() or not expected_type(source.st_mode)):
        fail(5, "in-place conversion requires an owned source in an owned, "
             "non-shared parent directory; specify a separate, non-existing "
             "output path instead")
    if mount_id(source_fd) != mount_id(parent_fd):
        fail(5, "in-place conversion cannot replace a mount point")
    source_identity = (source.st_dev, source.st_ino)
    if entry_identity(parent_fd, target) != source_identity:
        fail(5, "source path changed before in-place publication")
    if source_is_directory:
        from minios_savechanges_engine import CaptureError, nested_mount_paths
        parent_path = os.readlink(os.fsencode("/proc/self/fd/{}".format(parent_fd)))
        try:
            mounted = nested_mount_paths("/proc/self/mountinfo",
                                         os.path.join(parent_path, target))
        except CaptureError as error:
            fail(5, str(error))
        if mounted:
            fail(5, "in-place conversion cannot replace a directory containing mounts")
    return source_identity


def command_check_in_place(arguments):
    if len(arguments) != 4 or arguments[3] not in ("file", "directory"):
        fail(2, "check-in-place requires PARENT TARGET SOURCE file|directory")
    parent, target, source, kind = arguments
    parent_fd = open_absolute_directory(parent)
    try:
        source_fd = os.open(source, os.O_RDONLY | os.O_NONBLOCK)
        try:
            check_in_place(parent_fd, os.fsencode(target), source_fd,
                           kind == "directory")
            try:
                print(snapshot_original(source_fd, kind == "directory")[0])
            except (EngineError, OSError, RecursionError):
                # The conversion can still commit; the original then stays put
                # in the private workspace rather than being purged.
                print("keep")
        finally:
            os.close(source_fd)
    finally:
        os.close(parent_fd)


def publish_in_place(parent_fd, target, workspace_name, workspace_fd, staged,
                     staged_identity, source_fd, source_is_directory, saved_snapshot):
    """Exchange the verified result with the opened input, then retire the input."""
    fcntl.flock(parent_fd, fcntl.LOCK_EX)
    fcntl.flock(workspace_fd, fcntl.LOCK_EX)
    source_identity = check_in_place(parent_fd, target, source_fd, source_is_directory)

    # Protect the original from the shell's ordinary workspace cleanup, even
    # if this process is interrupted between the exchange and its return.
    marker = os.open(KEEP_WORKSPACE, os.O_CREAT | os.O_EXCL | os.O_WRONLY,
                     0o600, dir_fd=workspace_fd)
    os.close(marker)
    exchanged = False
    backup_identity = None
    backup_path = os.path.join(
        os.readlink("/proc/self/fd/{}".format(workspace_fd)), os.fsdecode(staged))
    try:
        fsync_directory(workspace_fd)
        fsync_directory(parent_fd)
        rename_exchange(parent_fd, target, workspace_fd, staged)
        exchanged = True
        backup_identity = entry_identity(workspace_fd, staged)
        if (backup_identity != source_identity or
                entry_identity(parent_fd, target) != staged_identity):
            fail(5, "source or result changed during in-place publication")
        fsync_directory(workspace_fd)
        fsync_directory(parent_fd)
    except BaseException:
        if exchanged:
            try:
                if (backup_identity is None or
                        entry_identity(workspace_fd, staged) != backup_identity or
                        entry_identity(parent_fd, target) != staged_identity):
                    fail(5, "in-place conversion paths changed; refusing rollback")
                rename_exchange(parent_fd, target, workspace_fd, staged)
                fsync_directory(workspace_fd)
                fsync_directory(parent_fd)
            except BaseException:
                emit_error("in-place rollback could not finish; retained workspace: "
                           + os.path.dirname(backup_path))
                raise
        os.unlink(KEEP_WORKSPACE, dir_fd=workspace_fd)
        raise
    # This is after the durable commit. Cleanup can never roll back the new
    # result, even if an I/O failure leaves some of the original in staging.
    try:
        discard_original(parent_fd, target, staged_identity, workspace_name,
                         workspace_fd, staged, source_fd, source_is_directory,
                         source_identity, saved_snapshot)
    except (EngineError, OSError, RecursionError) as error:
        print("Conversion committed; cleanup stopped: {}. "
              "Any remaining original data is in: {}".format(error, backup_path),
              file=sys.stderr)


def command_scan_specials(arguments):
    if len(arguments) != 1:
        fail(2, "scan-specials requires SOURCE_DIR")
    source = os.path.realpath(os.fsencode(arguments[0]))
    root_fd = os.open(source, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        metadata = os.fstat(root_fd)
        entries, total_bytes, special = scan_tree(root_fd)
    finally:
        os.close(root_fd)
    if special:
        fail(3, "source contains device nodes, sockets, or FIFOs that cannot "
                "be packaged rootlessly")
    print(json.dumps({
        "entries": entries,
        "bytes": total_bytes,
        "device": metadata.st_dev,
        "inode": metadata.st_ino,
    }))


def command_publish_file(arguments):
    repack = None
    if len(arguments) in (12, 14) and arguments[-3] == "--package-format":
        repack = arguments[-2:]
        arguments = arguments[:-3]
    if len(arguments) not in (9, 11):
        fail(2, "publish-file requires PARENT WORK DEV INO TEMP TARGET COMP "
                "ENTRIES JSON [IN_PLACE_SOURCE SNAPSHOT] [--package-format FORMAT UNSQUASHFS]")
    parent, work_name, device_text, inode_text, temp_name, target_name, \
        compression, entries_text, json_text = arguments[:9]
    emit_json = json_text == "1"
    in_place = len(arguments) == 11
    if in_place and emit_json:
        fail(2, "in-place publication does not support JSON")
    expected_workspace = parse_identity(device_text, inode_text)
    parent_fd = open_absolute_directory(parent)
    workspace_fd = -1
    descriptor = -1
    published_identity = None
    try:
        if not in_place:
            require_absent(parent_fd, os.fsencode(target_name))
        workspace_fd = open_workspace(
            parent_fd, work_name, expected_workspace)
        descriptor = os.open(
            os.fsencode(temp_name), os.O_RDONLY | os.O_NOFOLLOW,
            dir_fd=workspace_fd)
        staged = os.fstat(descriptor)
        if not stat.S_ISREG(staged.st_mode):
            fail(5, "staged module is not a regular file")
        named = os.stat(os.fsencode(temp_name), dir_fd=workspace_fd,
                        follow_symlinks=False)
        if ((named.st_dev, named.st_ino) !=
                (staged.st_dev, staged.st_ino)):
            fail(5, "staged module identity changed")
        os.fchmod(descriptor, 0o644)
        if repack is not None:
            expected_format, unsquashfs = repack
            validate_archive_package_state(unsquashfs, descriptor, expected_format,
                                           preserve_format=True)
        size, digest = hash_regular_fd(descriptor)
        os.fsync(descriptor)
        identity = (staged.st_dev, staged.st_ino)
        if in_place:
            source_fd = os.open(arguments[9], os.O_RDONLY | os.O_DIRECTORY)
            try:
                publish_in_place(parent_fd, os.fsencode(target_name),
                                 os.fsencode(work_name), workspace_fd,
                                 os.fsencode(temp_name), identity, source_fd, True,
                                 arguments[10])
            finally:
                os.close(source_fd)
            return
        rename_noreplace(
            workspace_fd, os.fsencode(temp_name), parent_fd,
            os.fsencode(target_name), True)
        published_identity = identity
        published = os.stat(os.fsencode(target_name), dir_fd=parent_fd,
                            follow_symlinks=False)
        if (published.st_dev, published.st_ino) != identity:
            fail(5, "published module identity changed")
        fsync_directory(parent_fd)
        os.close(workspace_fd)
        workspace_fd = -1
        remove_workspace(parent_fd, work_name, expected_workspace)
        fsync_directory(parent_fd)
    except BaseException:
        if published_identity is not None:
            rollback_published(
                parent_fd, os.fsencode(target_name),
                published_identity, False)
        raise
    finally:
        if descriptor >= 0:
            os.close(descriptor)
        if workspace_fd >= 0:
            os.close(workspace_fd)
        os.close(parent_fd)
    if emit_json:
        result = {
            "product": "dir2sb",
            "output": os.path.join(parent, target_name),
            "device": published.st_dev,
            "inode": published.st_ino,
            "size": size,
            "sha256": digest,
            "compression": compression,
        }
        try:
            result["source_entries"] = int(entries_text)
        except ValueError:
            pass
        print(json.dumps(result))


def command_publish_dir(arguments):
    if len(arguments) not in (9, 10):
        fail(2, "publish-dir requires PARENT WORK DEV INO TEMP TARGET SOURCE "
                "ALLOW JSON [IN_PLACE_SNAPSHOT]")
    parent, work_name, device_text, inode_text, temp_name, target_name, \
        source_file, allow_text, json_text = arguments[:9]
    allow_special = allow_text == "1"
    emit_json = json_text == "1"
    in_place = len(arguments) == 10
    if in_place and emit_json:
        fail(2, "in-place publication does not support JSON")
    expected_workspace = parse_identity(device_text, inode_text)
    parent_fd = open_absolute_directory(parent)
    workspace_fd = -1
    directory_fd = -1
    published_identity = None
    try:
        if not in_place:
            require_absent(parent_fd, os.fsencode(target_name))
        workspace_fd = open_workspace(
            parent_fd, work_name, expected_workspace)
        directory_fd = os.open(
            os.fsencode(temp_name), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
            dir_fd=workspace_fd)
        staged = os.fstat(directory_fd)
        if in_place and staged.st_uid != os.geteuid():
            fail(5, "the extracted directory has a different owner; "
                 "specify a new target for extraction")
        named = os.stat(os.fsencode(temp_name), dir_fd=workspace_fd,
                        follow_symlinks=False)
        if ((named.st_dev, named.st_ino) !=
                (staged.st_dev, staged.st_ino)):
            fail(5, "staged directory identity changed")
        entries, total_bytes, special = scan_tree(directory_fd, sync_contents=in_place)
        fsync_directory(directory_fd)
        if special and not allow_special:
            fail(3, "extracted tree contains device nodes, sockets, or FIFOs; "
                 "re-run with the privileged special-object mode")
        source_descriptor = os.open(os.fsencode(source_file), os.O_RDONLY)
        try:
            source_meta = os.fstat(source_descriptor)
            if not stat.S_ISREG(source_meta.st_mode):
                fail(5, "source module is not a regular file")
            source_size, source_digest = hash_regular_fd(source_descriptor)
            if module_stamp(os.fstat(source_descriptor)) != module_stamp(source_meta):
                fail(5, "source module changed while recording its provenance")
            write_module_origin(directory_fd, source_digest)
            fsync_directory(directory_fd)
            identity = (staged.st_dev, staged.st_ino)
            if in_place:
                publish_in_place(parent_fd, os.fsencode(target_name),
                                 os.fsencode(work_name), workspace_fd,
                                 os.fsencode(temp_name), identity, source_descriptor,
                                 False, arguments[9])
                return
        finally:
            os.close(source_descriptor)
        rename_noreplace(
            workspace_fd, os.fsencode(temp_name), parent_fd,
            os.fsencode(target_name), False)
        published_identity = identity
        published = os.stat(os.fsencode(target_name), dir_fd=parent_fd,
                            follow_symlinks=False)
        if (published.st_dev, published.st_ino) != identity:
            fail(5, "published directory identity changed")
        fsync_directory(parent_fd)
        os.close(workspace_fd)
        workspace_fd = -1
        remove_workspace(parent_fd, work_name, expected_workspace)
        fsync_directory(parent_fd)
    except BaseException:
        if published_identity is not None:
            rollback_published(
                parent_fd, os.fsencode(target_name),
                published_identity, True)
        raise
    finally:
        if directory_fd >= 0:
            os.close(directory_fd)
        if workspace_fd >= 0:
            os.close(workspace_fd)
        os.close(parent_fd)
    if emit_json:
        result = {
            "product": "sb2dir",
            "output": os.path.join(parent, target_name),
            "device": published.st_dev,
            "inode": published.st_ino,
            "entries": entries,
            "bytes": total_bytes,
            "source_size": source_size,
            "source_sha256": source_digest,
        }
        print(json.dumps(result))


def command_check_workspace(arguments):
    if len(arguments) != 4:
        fail(2, "check-workspace requires PARENT NAME DEVICE INODE")
    parent, name, device_text, inode_text = arguments
    parent_fd = open_absolute_directory(parent)
    descriptor = -1
    try:
        descriptor = open_workspace(
            parent_fd, name, parse_identity(device_text, inode_text))
    finally:
        if descriptor >= 0:
            os.close(descriptor)
        os.close(parent_fd)


def command_ensure_directory(arguments):
    if len(arguments) != 2:
        fail(2, "ensure-directory requires ROOT RELATIVE")
    root, relative = arguments
    parts = [os.fsencode(item) for item in relative.split("/") if item]
    if not parts or any(item in (b".", b"..") for item in parts):
        fail(2, "invalid relative directory")
    descriptors = [open_absolute_directory(root)]
    try:
        for component in parts:
            parent_fd = descriptors[-1]
            created = False
            try:
                os.mkdir(component, 0o755, dir_fd=parent_fd)
                created = True
            except FileExistsError:
                pass
            child_fd = os.open(
                component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                dir_fd=parent_fd)
            descriptors.append(child_fd)
            if created:
                fsync_directory(parent_fd)
        fsync_directory(descriptors[-1])
    finally:
        for descriptor in reversed(descriptors):
            os.close(descriptor)


def command_remove_file(arguments):
    if len(arguments) != 1:
        fail(2, "remove-file requires PATH")
    source = os.path.abspath(os.fsencode(arguments[0]))
    parent, name = os.path.split(source)
    if not name:
        fail(2, "invalid file path")
    parent_fd = open_absolute_directory(parent)
    try:
        metadata = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
        if not (stat.S_ISREG(metadata.st_mode) or stat.S_ISLNK(metadata.st_mode)):
            fail(5, "path is not a file")
        os.unlink(name, dir_fd=parent_fd)
        fsync_directory(parent_fd)
    finally:
        os.close(parent_fd)


def command_move_file(arguments):
    if len(arguments) != 2:
        fail(2, "move-file requires SOURCE TARGET")
    source, target = (os.path.abspath(os.fsencode(path)) for path in arguments)
    source_parent, source_name = os.path.split(source)
    target_parent, target_name = os.path.split(target)
    if not source_name or not target_name:
        fail(2, "invalid file path")
    source_fd = open_absolute_directory(source_parent)
    target_fd = -1
    try:
        target_fd = open_absolute_directory(target_parent)
        metadata = os.stat(
            source_name, dir_fd=source_fd, follow_symlinks=False)
        if not stat.S_ISREG(metadata.st_mode):
            fail(5, "source path is not a regular file")
        rename_noreplace(
            source_fd, source_name, target_fd, target_name, True)
        fsync_directory(source_fd)
        if target_fd != source_fd:
            fsync_directory(target_fd)
    finally:
        if target_fd >= 0:
            os.close(target_fd)
        os.close(source_fd)


def caller_identity(uid_text):
    if not uid_text:
        return None
    try:
        uid = int(uid_text)
    except ValueError:
        fail(2, "invalid caller uid")
    try:
        return pwd.getpwuid(uid)
    except KeyError:
        fail(2, "caller uid does not exist")


def open_as_caller(path, flags, uid_text, mode=0o666, dir_fd=None):
    account = caller_identity(uid_text)
    if account is None:
        return os.open(path, flags, mode, dir_fd=dir_fd)
    original_euid = os.geteuid()
    original_egid = os.getegid()
    original_groups = os.getgroups()
    try:
        os.initgroups(account.pw_name, account.pw_gid)
        os.setegid(account.pw_gid)
        os.seteuid(account.pw_uid)
        return os.open(path, flags, mode, dir_fd=dir_fd)
    finally:
        os.seteuid(original_euid)
        os.setgroups(original_groups)
        os.setegid(original_egid)


def open_source_for_caller(path, uid_text, directory=False):
    path_bytes = os.path.realpath(os.fsencode(path))
    flags = os.O_RDONLY | os.O_NOFOLLOW
    if directory:
        flags |= os.O_DIRECTORY
    return open_as_caller(path_bytes, flags, uid_text)


def open_child_for_caller(parent_fd, name, flags, uid_text):
    before = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    descriptor = open_as_caller(name, flags, uid_text, dir_fd=parent_fd)
    after = os.fstat(descriptor)
    if (before.st_dev, before.st_ino) != (after.st_dev, after.st_ino):
        os.close(descriptor)
        fail(5, "source entry changed during copy")
    return descriptor, before


def remove_destination_entry(parent_fd, name, allow_directory=False):
    try:
        metadata = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    if stat.S_ISDIR(metadata.st_mode):
        if allow_directory:
            return
        fail(5, "cannot replace destination directory with a non-directory")
    os.unlink(name, dir_fd=parent_fd)


def apply_regular_metadata(descriptor, metadata):
    os.fchmod(descriptor, stat.S_IMODE(metadata.st_mode))
    os.fchown(descriptor, metadata.st_uid, metadata.st_gid)
    try:
        os.utime(descriptor, ns=(metadata.st_atime_ns, metadata.st_mtime_ns))
    except (AttributeError, OSError):
        pass


def copy_regular_entry(source_fd, target_fd, name, metadata, caller_uid):
    source, current = open_child_for_caller(
        source_fd, name, os.O_RDONLY | os.O_NOFOLLOW, caller_uid)
    try:
        if not stat.S_ISREG(current.st_mode):
            fail(5, "source entry type changed during copy")
        remove_destination_entry(target_fd, name)
        destination = os.open(
            name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            0o600, dir_fd=target_fd)
        try:
            while True:
                block = os.read(source, BLOCK_SIZE)
                if not block:
                    break
                offset = 0
                while offset < len(block):
                    offset += os.write(destination, block[offset:])
            apply_regular_metadata(destination, metadata)
            os.fsync(destination)
        finally:
            os.close(destination)
    finally:
        os.close(source)


def copy_symlink_entry(source_fd, target_fd, name, metadata):
    target = os.readlink(name, dir_fd=source_fd)
    current = os.stat(name, dir_fd=source_fd, follow_symlinks=False)
    if (current.st_dev, current.st_ino) != (metadata.st_dev, metadata.st_ino):
        fail(5, "source symlink changed during copy")
    remove_destination_entry(target_fd, name)
    os.symlink(target, name, dir_fd=target_fd)
    try:
        os.chown(
            name, metadata.st_uid, metadata.st_gid,
            dir_fd=target_fd, follow_symlinks=False)
    except (NotImplementedError, OSError):
        pass


def open_or_create_target_directory(target_fd, name, metadata):
    try:
        current = os.stat(name, dir_fd=target_fd, follow_symlinks=False)
    except FileNotFoundError:
        current = None
    if current is not None and not stat.S_ISDIR(current.st_mode):
        os.unlink(name, dir_fd=target_fd)
        current = None
    if current is None:
        os.mkdir(name, 0o700, dir_fd=target_fd)
    descriptor = os.open(
        name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
        dir_fd=target_fd)
    os.fchmod(descriptor, stat.S_IMODE(metadata.st_mode))
    os.fchown(descriptor, metadata.st_uid, metadata.st_gid)
    return descriptor


def copy_tree_contents(source_fd, target_fd, caller_uid):
    for name_text in os.listdir(source_fd):
        name = os.fsencode(name_text)
        metadata = os.stat(name, dir_fd=source_fd, follow_symlinks=False)
        if stat.S_ISREG(metadata.st_mode):
            copy_regular_entry(source_fd, target_fd, name, metadata, caller_uid)
        elif stat.S_ISLNK(metadata.st_mode):
            copy_symlink_entry(source_fd, target_fd, name, metadata)
        elif stat.S_ISDIR(metadata.st_mode):
            child_source, current = open_child_for_caller(
                source_fd, name,
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, caller_uid)
            try:
                if not stat.S_ISDIR(current.st_mode):
                    fail(5, "source directory changed during copy")
                child_target = open_or_create_target_directory(
                    target_fd, name, metadata)
                try:
                    copy_tree_contents(child_source, child_target, caller_uid)
                    fsync_directory(child_target)
                finally:
                    os.close(child_target)
            finally:
                os.close(child_source)
        else:
            fail(3, "source tree contains unsupported special files")
    fsync_directory(target_fd)


def command_copy_tree(arguments):
    if len(arguments) != 3:
        fail(2, "copy-tree requires SOURCE TARGET CALLER_UID")
    source, target, caller_uid = arguments
    source_fd = open_source_for_caller(source, caller_uid, directory=True)
    target_fd = open_absolute_directory(target)
    try:
        copy_tree_contents(source_fd, target_fd, caller_uid)
    finally:
        os.close(source_fd)
        os.close(target_fd)


def command_copy_module(arguments):
    if len(arguments) not in (5, 6):
        fail(2, "copy-module requires SOURCE TARGET_DIR TARGET_NAME UNSQUASHFS CALLER_UID [CHAIN_FORMAT]")
    source, target_dir, target_name, unsquashfs, caller_uid = arguments[:5]
    target_raw = os.fsencode(target_name)
    if not target_name or b"/" in target_raw or target_name in (".", ".."):
        fail(2, "invalid target filename")

    parent_fd = open_absolute_directory(target_dir)
    expected = arguments[5] if len(arguments) == 6 else "none"
    try:
        with os.fdopen(open_source_for_caller(source, caller_uid), "rb") as stream:
            copy_and_publish_module(stream, parent_fd, target_raw, unsquashfs, expected)
    finally:
        os.close(parent_fd)


def module_stamp(metadata):
    return (metadata.st_dev, metadata.st_ino, metadata.st_size,
            metadata.st_mtime_ns, metadata.st_ctime_ns)


def copy_and_publish_module(source, parent_fd, target, unsquashfs, expected):
    metadata = os.fstat(source.fileno())
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_size <= 0:
        fail(2, "source module is not a nonempty regular file")
    require_absent(parent_fd, target)
    parent = "/proc/self/fd/{}".format(parent_fd)
    identity = None
    published = False
    try:
        with tempfile.TemporaryDirectory(prefix=".minios-module-", suffix=".tmp", dir=parent) as workspace:
            stage_fd = os.open(workspace, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                stage = os.fstat(stage_fd)
                if stage.st_uid != os.geteuid() or stage.st_mode & 0o022:
                    fail(4, "cannot secure temporary module workspace")
                # The root-owned workspace protects the temporary name until
                # the exact validated file is atomically published.
                name = b"module"
                fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=stage_fd)
                with os.fdopen(fd, "wb") as staged:
                    shutil.copyfileobj(source, staged, BLOCK_SIZE)
                    staged.flush()
                    os.fchmod(fd, 0o644)
                    os.fsync(fd)
                if module_stamp(os.fstat(source.fileno())) != module_stamp(metadata):
                    fail(5, "source module changed during copy")

                fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=stage_fd)
                try:
                    validate_archive_package_state(unsquashfs, fd, expected)
                    checked = os.fstat(fd)
                    identity = (checked.st_dev, checked.st_ino)
                    rename_noreplace(stage_fd, name, parent_fd, target, True)
                    published = True
                    if entry_identity(parent_fd, target) != identity:
                        fail(5, "published module identity changed")
                    fsync_directory(parent_fd)
                finally:
                    os.close(fd)
            finally:
                os.close(stage_fd)
    except BaseException:
        if published:
            rollback_published(parent_fd, target, identity, False)
        raise


def command_restore_module(arguments):
    if len(arguments) != 4:
        fail(2, "restore-module requires SOURCE TARGET UNSQUASHFS CHAIN_FORMAT")
    source, target, unsquashfs, expected = arguments
    source_parent, source_name = os.path.split(os.path.abspath(os.fsencode(source)))
    target_parent, target_name = os.path.split(os.path.abspath(os.fsencode(target)))
    source_dir = open_absolute_directory(source_parent)
    target_dir = -1
    try:
        target_dir = open_absolute_directory(target_parent)
        require_absent(target_dir, target_name)
        fd = os.open(source_name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=source_dir)
        try:
            metadata = os.fstat(fd)
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_size <= 0:
                fail(2, "disabled module is not a nonempty regular file")
            before = module_stamp(metadata)
            validate_archive_package_state(unsquashfs, fd, expected)
            os.fsync(fd)
            current = os.stat(source_name, dir_fd=source_dir, follow_symlinks=False)
            if module_stamp(current) != before:
                fail(5, "disabled module changed during validation")

            # Never expose both active and disabled names, even if killed.
            rename_noreplace(source_dir, source_name, target_dir, target_name, False)
            if entry_identity(target_dir, target_name) != before[:2]:
                fail(5, "restored module identity changed")
            fsync_directory(target_dir)
            fsync_directory(source_dir)
        finally:
            os.close(fd)
    finally:
        if target_dir >= 0:
            os.close(target_dir)
        os.close(source_dir)


def validate_archive_package_state(unsquashfs, fd, expected, preserve_format=False):
    # A filtered listing can omit a symlink at an ancestor of the dpkg tree.
    # Inspect the candidate's full metadata listing without extracting its files.
    current = archive_format(unsquashfs, "/proc/self/fd/{}".format(fd), (fd,), check_ancestors=True)
    if preserve_format and current != expected:
        fail(5, "staged module package-state format differs from the original module")
    chain_format((expected, current))
    if "format-1" in (expected, current):
        validate_format1_archive(unsquashfs, fd, current)


def command_archive_chain_format(arguments):
    if len(arguments) not in (1, 2):
        fail(2, "archive-chain-format requires UNSQUASHFS [EXCLUDED_PATH]")
    excluded = os.fsencode(arguments[1]) if len(arguments) == 2 else None
    fields = sys.stdin.buffer.read().split(b"\0")
    if fields.pop() or len(fields) % 3:
        fail(2, "invalid module candidate list")
    # Omit the moved path before collapsing overrides: an older candidate with
    # the same basename can become the selected module.
    paths = {os.path.basename(path): path for path in fields[::3] if path != excluded}
    print(chain_format(archive_format(arguments[0], path) for path in paths.values()))


def command_tree_chain_format(arguments):
    if arguments:
        fail(2, "tree-chain-format takes module paths from stdin")
    paths = sys.stdin.buffer.read().split(b"\0")
    if paths.pop():
        fail(2, "invalid module branch list")
    print(chain_format(tree_format(path) for path in paths))


def command_prepare_package_state(arguments):
    if len(arguments) != 2:
        fail(2, "prepare-package-state requires BUILD_ROOT LOWERDIRS")
    root, lowerdirs = arguments
    paths = [path[:-3] if path.endswith("=ro") else path for path in lowerdirs.split(":")]
    if chain_format(tree_format(path) for path in paths) != "legacy":
        if subprocess.call([require_state_tool(), "prepare-lowers", root, lowerdirs]) != 0:
            fail(3, "cannot prepare module package state")
    # MiniOS 5 build chroots used the full status already visible in the union.
    elif tree_format(root) != "legacy":
        fail(3, "legacy build union does not expose a regular dpkg status file")


def running_package_format():
    if not any(os.path.isdir(path) for path in
               ("/run/initramfs/memory/bundles", "/lib/live/mount/bundles")):
        return "none"
    from minios_savechanges_engine import CaptureError, read_root_mount
    manifest = "/run/initramfs/minios-aufs-branches"
    try:
        _fstype, _upper, lowers = read_root_mount(
            "/proc/self/mountinfo", "/sys/fs/aufs", "/",
            manifest if os.path.isfile(manifest) else None)
    except CaptureError as error:
        fail(3, str(error))
    return chain_format(mounted_tree_formats(live_module_lowers(lowers)))


def command_check_directory_package_state(arguments):
    if len(arguments) != 1:
        fail(2, "check-directory-package-state requires SOURCE")
    root = arguments[0]
    source_format = tree_format(root)
    root_fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        origin = read_module_origin(root_fd)
    finally:
        os.close(root_fd)
    original_format = origin.get('package_state_format') if origin and origin['ownership_preserved'] else None
    if original_format is not None:
        if source_format != original_format:
            fail(3, "source package-state format differs from the original module")
    elif source_format != "none":
        base = running_package_format()
        chain_format((base, source_format))
        if source_format == "legacy" and base != "legacy":
            fail(3, "Monolithic module status is not supported without a legacy MiniOS base; "
                    "run minios-dpkg-state pack on a private tree with its build baseline.")
    if source_format == "format-1" and subprocess.call([require_state_tool(), "validate", root]) != 0:
        fail(3, "Invalid module package state; run minios-dpkg-state pack on a private tree with its build baseline.")
    if original_format is not None:
        print(original_format)


class Flock64(ctypes.Structure):
    _fields_ = [
        ("l_type", ctypes.c_short),
        ("l_whence", ctypes.c_short),
        ("l_start", ctypes.c_int64),
        ("l_len", ctypes.c_int64),
        ("l_pid", ctypes.c_int),
    ]


def command_locked_legacy(arguments):
    if len(arguments) < 2:
        fail(2, "locked-legacy requires DPKG_DIRECTORY COMMAND [ARGUMENT ...]")
    db, command = arguments[0], arguments[1:]
    # On i386 the OFD command takes the 64-bit-offset struct as well.
    # Python 3.6 does not necessarily expose the Linux F_OFD_SETLK constant.
    ofd_setlk = getattr(fcntl, "F_OFD_SETLK", 37)
    lock = bytes(Flock64(l_type=fcntl.F_WRLCK, l_whence=os.SEEK_SET))
    db_fd = open_absolute_directory(db)
    held = []
    try:
        for name, envvar in (("lock-frontend", "MINIOS_DPKG_FRONTEND_FD"),
                             ("lock", "MINIOS_DPKG_DB_FD")):
            fd = os.open(name, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK,
                         0o660, dir_fd=db_fd)
            try:
                # Move above the descriptors Bash uses. Keep the OFD locks
                # inherited through sb and the synchronous dpkg refresh.
                locked = fcntl.fcntl(fd, fcntl.F_DUPFD, 64)
            finally:
                os.close(fd)
            held.append(locked)
            if not stat.S_ISREG(os.fstat(locked).st_mode):
                fail(3, "invalid dpkg lock file: {}".format(name))
            try:
                fcntl.fcntl(locked, ofd_setlk, lock)
            except OSError as error:
                if error.errno in (errno.EACCES, errno.EAGAIN):
                    fail(3, "dpkg database is busy: {}".format(os.path.join(db, name)))
                raise
            os.set_inheritable(locked, True)
            os.environ[envvar] = str(locked)
        os.environ["MINIOS_DPKG_LOCKED"] = "1"
        os.execv(command[0], command)
    finally:
        for descriptor in held:
            os.close(descriptor)
        os.close(db_fd)


def command_check_input(arguments):
    if len(arguments) != 3:
        fail(2, "check-input requires TYPE SOURCE CALLER_UID")
    kind, source, caller_uid = arguments
    if kind not in ("file", "directory"):
        fail(2, "invalid input type")
    descriptor = open_source_for_caller(
        source, caller_uid, directory=kind == "directory")
    try:
        metadata = os.fstat(descriptor)
        if kind == "file" and not stat.S_ISREG(metadata.st_mode):
            fail(2, "source is not a regular file")
        if kind == "directory" and not stat.S_ISDIR(metadata.st_mode):
            fail(2, "source is not a directory")
    finally:
        os.close(descriptor)


def command_copy_input(arguments):
    if len(arguments) != 3:
        fail(2, "copy-input requires SOURCE TARGET CALLER_UID")
    source, target, caller_uid = arguments
    target_raw = os.path.abspath(os.fsencode(target))
    parent, name = os.path.split(target_raw)
    if not name:
        fail(2, "invalid target path")
    source_fd = open_source_for_caller(source, caller_uid)
    parent_fd = open_absolute_directory(parent)
    target_fd = -1
    identity = None
    try:
        source_meta = os.fstat(source_fd)
        if not stat.S_ISREG(source_meta.st_mode):
            fail(2, "source is not a regular file")
        require_absent(parent_fd, name)
        target_fd = os.open(
            name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            0o644, dir_fd=parent_fd)
        created = os.fstat(target_fd)
        identity = (created.st_dev, created.st_ino)
        while True:
            block = os.read(source_fd, BLOCK_SIZE)
            if not block:
                break
            offset = 0
            while offset < len(block):
                offset += os.write(target_fd, block[offset:])
        os.fsync(target_fd)
        fsync_directory(parent_fd)
    except BaseException:
        if identity is not None:
            try:
                current = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
                if (current.st_dev, current.st_ino) == identity:
                    os.unlink(name, dir_fd=parent_fd)
                    fsync_directory(parent_fd)
            except FileNotFoundError:
                pass
        raise
    finally:
        if target_fd >= 0:
            os.close(target_fd)
        os.close(source_fd)
        os.close(parent_fd)


COMMANDS = {
    "create-workspace": command_create_workspace,
    "cleanup-workspace": command_cleanup_workspace,
    "check-workspace": command_check_workspace,
    "check-in-place": command_check_in_place,
    "scan-specials": command_scan_specials,
    "ownership-options": command_ownership_options,
    "source-origin": command_source_origin,
    "publish-file": command_publish_file,
    "publish-dir": command_publish_dir,
    "ensure-directory": command_ensure_directory,
    "remove-file": command_remove_file,
    "move-file": command_move_file,
    "restore-module": command_restore_module,
    "copy-module": command_copy_module,
    "archive-chain-format": command_archive_chain_format,
    "tree-chain-format": command_tree_chain_format,
    "prepare-package-state": command_prepare_package_state,
    "check-directory-package-state": command_check_directory_package_state,
    "locked-legacy": command_locked_legacy,
    "check-input": command_check_input,
    "copy-input": command_copy_input,
    "copy-tree": command_copy_tree,
}


def main(argv):
    if len(argv) < 2 or argv[1] not in COMMANDS:
        emit_error("unknown converter engine command")
        return 2
    try:
        COMMANDS[argv[1]](argv[2:])
    except EngineError as error:
        emit_error(error.message)
        return error.status
    except PackageStateError as error:
        emit_error(str(error))
        return 3
    except FileNotFoundError as error:
        emit_error("missing path: {}".format(error))
        return 2
    except OSError as error:
        emit_error("filesystem error: {}".format(error))
        return 5
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
