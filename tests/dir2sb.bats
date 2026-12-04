#!/usr/bin/env bats

setup() {
    DIR2SB="$BATS_TEST_DIRNAME/../bin/dir2sb"
    SB2DIR="$BATS_TEST_DIRNAME/../bin/sb2dir"
    STUBS="$BATS_TEST_DIRNAME/stubs"
    SYSTEM_PATH=$PATH
    TEST_ROOT="${MINIOS_TOOLS_TEST_TMPDIR:-${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-${TMPDIR:-/tmp}}}}/dir2sb job $BATS_TEST_NUMBER"
    SRC="$TEST_ROOT/source tree"
    OUT="$TEST_ROOT/output dir"
    STATE="$TEST_ROOT/state"
    TOOLS="$TEST_ROOT/tools"
    mkdir -p "$SRC" "$OUT" "$TOOLS"
    chmod 0700 "$TEST_ROOT" "$OUT"
    cp -- "$STUBS/mksquashfs" "$TOOLS/mksquashfs"
    cp -- "$STUBS/unsquashfs" "$TOOLS/unsquashfs"
    chmod 0755 "$TOOLS/mksquashfs" "$TOOLS/unsquashfs"
}

@test "raw dpkg status cannot be published as an old-format module" {
    mkdir -p "$SRC/var/lib/dpkg"
    printf 'Package: fixture\nVersion: 1\n\n' >"$SRC/var/lib/dpkg/status"
    run "$DIR2SB" "$SRC" "$OUT/old-format.sb"
    [ "$status" -ne 0 ]
    [[ $output == *'Monolithic module status is not supported'* ]]
    [ ! -e "$OUT/old-format.sb" ]
}

@test "format-preserving repack validates provenance and ignores live inventory only for known formats" {
    local lib="$BATS_TEST_DIRNAME/../lib"
    local tool=${MINIOS_DPKG_STATE_TEST_TOOL:-$(command -v minios-dpkg-state)}
    python3 -IB - "$lib" "$SRC" "$tool" <<'PY'
import contextlib
import io
import json
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
import minios_convert_engine as engine
from minios_package_state import PackageStateError

root = Path(sys.argv[2])
db = root / "var/lib/dpkg"
db.mkdir(parents=True)
status = db / "status"
status.write_text("Package: example\nStatus: install ok installed\nArchitecture: amd64\nVersion: 1\n\n")
record = root / engine.MODULE_ORIGIN_FILE
origin = {"product": "minios-extracted-module", "schema_version": 1,
          "ownership_preserved": True, "source_sha256": "a" * 64}

def check():
    with contextlib.redirect_stdout(io.StringIO()) as result:
        engine.command_check_directory_package_state([str(root)])
    return result.getvalue().strip()

def fails_with(message):
    try:
        check()
    except (engine.EngineError, PackageStateError) as error:
        assert message in str(error), error
    else:
        raise AssertionError("invalid source accepted")

# A record without the new field still requires the live-base check.
with patch.object(engine, "running_package_format", return_value="none") as live:
    fails_with("without a legacy MiniOS base")
    record.write_text(json.dumps(origin))
    record.chmod(0o644)
    fails_with("without a legacy MiniOS base")
    assert live.call_count == 2
with patch.object(engine, "running_package_format", return_value="legacy"):
    assert check() == ""

with patch.object(engine, "running_package_format", side_effect=AssertionError("consulted live root")):
    origin["package_state_format"] = "legacy"
    record.write_text(json.dumps(origin))
    with patch.object(engine, "require_state_tool", side_effect=AssertionError("used converter for legacy")):
        assert check() == "legacy"
    record.chmod(0o666)
    fails_with("untrusted")
    record.chmod(0o644)
    origin["package_state_format"] = "none"
    record.write_text(json.dumps(origin))
    fails_with("differs from the original module")

    subprocess.check_call([sys.argv[3], "split", "/dev/null", str(status), str(db / "status.d")])
    status.unlink()
    origin["package_state_format"] = "format-1"
    record.write_text(json.dumps(origin))
    with patch.object(engine, "require_state_tool", return_value=sys.argv[3]):
        assert check() == "format-1"
        next((db / "status.d/records").iterdir()).write_text("malformed record\n")
        fails_with("Invalid module package state")
PY
}

@test "staged archive must preserve the format even if the source tree changes during compression" {
    require_real_tools
    local workspace="$OUT/repack-workspace" identity device inode
    mkdir -m 0700 "$workspace"
    mkdir -p "$SRC/var/lib/dpkg"
    printf 'Package: legacy\nVersion: 1\n\n' >"$SRC/var/lib/dpkg/status"
    printf 'minios-cumulative-status 1\n' >"$SRC/var/lib/dpkg/.minios-cumulative-status"
    mksquashfs "$SRC" "$workspace/module" -comp gzip -noappend -no-progress >/dev/null
    identity=$(stat -Lc '%d %i' "$workspace")
    IFS=' ' read -r device inode <<<"$identity"
    local helper="$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    local unsquashfs
    unsquashfs=$(command -v unsquashfs)

    run python3 -IB "$helper" publish-file "$OUT" repack-workspace "$device" "$inode" \
        module repacked.sb gzip "" 0 --package-format none "$unsquashfs"
    [ "$status" -eq 5 ]
    [[ $output == *'format differs from the original module'* ]]
    [ ! -e "$OUT/repacked.sb" ]
    [ -f "$workspace/module" ]

    run python3 -IB "$helper" publish-file "$OUT" repack-workspace "$device" "$inode" \
        module repacked.sb gzip "" 0 --package-format legacy "$unsquashfs"
    [ "$status" -eq 0 ]
    local marker=var/lib/dpkg/.minios-cumulative-status
    run "$unsquashfs" -no-xattrs -d "$OUT/repacked-marker" "$OUT/repacked.sb" "$marker"
    [ "$status" -eq 0 ]
    cmp "$SRC/$marker" "$OUT/repacked-marker/$marker"

    local format1="$TEST_ROOT/format-1 tree" record tool
    local db="$format1/var/lib/dpkg"
    mkdir -p "$db"
    tool=${MINIOS_DPKG_STATE_TEST_TOOL:-$(command -v minios-dpkg-state)}
    printf 'Package: example\nStatus: install ok installed\nArchitecture: amd64\nVersion: 1\n\n' \
        >"$TEST_ROOT/status"
    "$tool" split /dev/null "$TEST_ROOT/status" "$db/status.d"
    mkdir -m 0700 "$workspace"
    mksquashfs "$format1" "$workspace/module" -comp gzip -noappend -no-progress >/dev/null
    identity=$(stat -Lc '%d %i' "$workspace")
    IFS=' ' read -r device inode <<<"$identity"
    run python3 -IB "$helper" publish-file "$OUT" repack-workspace "$device" "$inode" \
        module valid-format1.sb gzip "" 0 --package-format format-1 "$unsquashfs"
    if [[ $status -ne 0 ]]; then
        printf 'Valid format-1 archive was rejected (exit %s):\n%s\n' "$status" "$output" >&2
        return 1
    fi
    [ -f "$OUT/valid-format1.sb" ]

    record=$(find "$db/status.d/records" -type f -print -quit)
    printf 'malformed record\n' >"$record"
    mkdir -m 0700 "$workspace"
    mksquashfs "$format1" "$workspace/module" -comp gzip -noappend -no-progress >/dev/null
    identity=$(stat -Lc '%d %i' "$workspace")
    IFS=' ' read -r device inode <<<"$identity"

    run python3 -IB "$helper" publish-file "$OUT" repack-workspace "$device" "$inode" \
        module invalid.sb gzip "" 0 --package-format format-1 "$unsquashfs"
    if [[ $status -ne 3 || $output != *'minios-dpkg-state: invalid field in '* ||
          $output != *'invalid format-1 module package state'* ]]; then
        printf 'Expected rejection of the malformed package record (exit 3); got exit %s:\n%s\n' \
            "$status" "$output" >&2
        return 1
    fi
    [ ! -e "$OUT/invalid.sb" ]
}

write_file() {
    local path=$1
    shift
    mkdir -p "${path%/*}"
    printf '%s\n' "$*" >"$path"
}

require_real_tools() {
    command -v mksquashfs >/dev/null 2>&1 || skip 'mksquashfs is not installed'
    command -v unsquashfs >/dev/null 2>&1 || skip 'unsquashfs is not installed'
}

run_stub() {
    run env PATH="$TOOLS:$SYSTEM_PATH" NO_COLOR=1 MKSQUASHFS_STATE="$STATE" \
        "$DIR2SB" "$@"
}

run_real() {
    run env PATH="$SYSTEM_PATH" NO_COLOR=1 "$DIR2SB" "$@"
}

# --- argument and validation surface -------------------------------------

@test "missing operands print usage and fail" {
    run_stub
    [ "$status" -eq 1 ]
    [[ $output == *Usage:* ]]
}

@test "one-argument creation appends the bundle extension to an ordinary directory" {
    local source="$TEST_ROOT/selected directory"
    write_file "$source/keep.txt" keep
    run_stub "$source///"
    [ "$status" -eq 0 ]
    [ -f "$source.sb" ]
    [ "$(cat "$source/keep.txt")" = keep ]
    [ "$(cat "$STATE/tree/keep.txt")" = keep ]
    run_stub --bext bundle "$source"
    [ "$status" -eq 0 ]
    [ -f "$source.bundle" ]
}

@test "a Thunar .sb directory requires root for in-place creation" {
    (( EUID != 0 )) || skip 'requires an unprivileged user'
    local source="$TEST_ROOT/selected directory.sb"
    write_file "$source/keep.txt" keep
    run_stub "$source"
    [ "$status" -eq 1 ]
    [[ $output == *"In-place conversion requires root"* ]]
    [ "$(cat "$source/keep.txt")" = keep ]
    [ ! -e "$source.sb" ]
}

@test "in-place creation failure leaves the original directory at its original path" {
    (( EUID == 0 )) || skip 'requires root for in-place conversion'
    local source="$TEST_ROOT/module.sb"
    write_file "$source/keep.txt" keep
    chmod 0755 "$source"
    MKSQUASHFS_INVALID_OUTPUT=true run_stub "$source"
    [ "$status" -eq 5 ]
    [[ $output == *"failed SquashFS validation"* ]]
    [ "$(cat "$source/keep.txt")" = keep ]
    [ -z "$(find "$TEST_ROOT" -maxdepth 1 -name '.dir2sb.*')" ]
}

@test "real tools extract edit and recreate the same .sb path for Thunar" {
    (( EUID == 0 )) || skip 'requires root for in-place conversion'
    require_real_tools
    local source="$OUT/module with spaces.sb"
    write_file "$SRC/document" original
    mkdir -m0755 "$SRC/nested"
    ln "$SRC/document" "$SRC/nested/hardlink"
    ln -s "$OUT/outside" "$SRC/nested/symlink"
    write_file "$OUT/outside" outside
    chmod 0755 "$SRC"
    chmod 0640 "$SRC/document"
    run_real --comp gzip "$SRC" "$source"
    [ "$status" -eq 0 ]

    [[ -f $source && $source == *.sb ]]
    run "$SB2DIR" "$source"
    [ "$status" -eq 0 ]
    [[ -d $source && $source == *.sb ]]
    [ -z "$(find "$OUT" -maxdepth 1 -name '.sb2dir.*')" ]
    printf 'edited\n' >"$source/document"
    run_real --comp gzip "$source"
    [ "$status" -eq 0 ]
    [ -f "$source" ]
    [ ! -e "$source.sb" ]

    run unsquashfs -d "$OUT/verified" "$source"
    [ "$status" -eq 0 ]
    [ "$(cat "$OUT/verified/document")" = edited ]
    [ "$(stat -c %a "$OUT/verified/document")" = 640 ]
    [ "$(stat -c %i "$OUT/verified/document")" = "$(stat -c %i "$OUT/verified/nested/hardlink")" ]
    [ "$(readlink "$OUT/verified/nested/symlink")" = "$OUT/outside" ]
    [ "$(cat "$OUT/outside")" = outside ]
    [ ! -e "$OUT/verified/.minios-module-origin.json" ]
    [ -z "$(find "$OUT" -maxdepth 1 -name '.dir2sb.*')" ]
}

@test "in-place conversion retains the complete backup when a subdirectory is shared" {
    (( EUID == 0 )) || skip 'requires root for in-place conversion'
    require_real_tools
    local source="$OUT/shared.sb"
    write_file "$source/unchanged" original
    write_file "$source/shared/file" shared
    chmod 0755 "$source"
    chmod 0775 "$source/shared"
    run_real --comp gzip "$source"
    [ "$status" -eq 0 ]
    [ -f "$source" ]
    [[ $output == *"cleanup stopped"* && $output == *"directory writable by other users"* ]]
    local backup=("$OUT"/.dir2sb.*/module)
    [ "$(cat "${backup[0]}/unchanged")" = original ]
    [ "$(cat "${backup[0]}/shared/file")" = shared ]
}

@test "in-place exchange restores the original on a post-exchange sync failure" {
    local engine="$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    run env ENGINE="$engine" PARENT="$OUT" python3 -c '
import errno
import os
import sys
sys.path.insert(0, os.path.dirname(os.environ["ENGINE"]))
import minios_convert_engine as engine
from unittest import mock

parent = os.environ["PARENT"]
os.mkdir(os.path.join(parent, "archive.sb"), 0o755)
with open(os.path.join(parent, "archive.sb", "edit"), "wb") as stream:
    stream.write(b"editable original")
workspace = os.path.join(parent, "workspace")
os.mkdir(workspace, 0o700)
with open(os.path.join(workspace, "module"), "wb") as stream:
    stream.write(b"staged result")

parent_fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY)
work_fd = os.open(workspace, os.O_RDONLY | os.O_DIRECTORY)
source_fd = os.open(b"archive.sb", os.O_RDONLY | os.O_DIRECTORY, dir_fd=parent_fd)
identity = engine.entry_identity(work_fd, b"module")
snapshot = engine.snapshot_original(source_fd, True)[0]
with mock.patch.object(engine, "fsync_directory",
                       side_effect=[None, None, OSError(errno.EIO, "sync"), None, None]):
    try:
        engine.publish_in_place(parent_fd, b"archive.sb", b"workspace", work_fd,
                                b"module", identity, source_fd, True, snapshot)
    except OSError as error:
        assert error.errno == errno.EIO
    else:
        raise AssertionError("in-place publication unexpectedly succeeded")
assert open(os.path.join(parent, "archive.sb", "edit"), "rb").read() == b"editable original"
assert open(os.path.join(workspace, "module"), "rb").read() == b"staged result"
assert not os.path.lexists(os.path.join(workspace, engine.KEEP_WORKSPACE))
'
    [ "$status" -eq 0 ]
}

@test "in-place cleanup keeps the whole original if an entry changed during conversion" {
    local engine="$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    run env ENGINE="$engine" PARENT="$OUT" python3 -c '
import os
from pathlib import Path
import sys
sys.path.insert(0, os.path.dirname(os.environ["ENGINE"]))
import minios_convert_engine as engine

parent = Path(os.environ["PARENT"])
archive = parent / "archive.sb"
archive.mkdir(mode=0o755)
entry = archive / "document"
entry.write_text("before")
(archive / "unchanged").write_text("keep")
workspace = parent / "workspace"
workspace.mkdir(mode=0o700)
staged = workspace / "module"
staged.write_text("verified result")

parent_fd = os.open(str(parent), os.O_RDONLY | os.O_DIRECTORY)
work_fd = os.open(str(workspace), os.O_RDONLY | os.O_DIRECTORY)
source_fd = os.open(str(archive), os.O_RDONLY | os.O_DIRECTORY)
identity = engine.entry_identity(work_fd, b"module")
snapshot = engine.snapshot_original(source_fd, True)[0]
replacement = archive / "replacement"
replacement.write_text("edited during conversion")
replacement.replace(entry)
engine.publish_in_place(parent_fd, b"archive.sb", b"workspace", work_fd,
                        b"module", identity, source_fd, True, snapshot)
assert archive.read_text() == "verified result"
assert (staged / "document").read_text() == "edited during conversion"
assert (staged / "unchanged").read_text() == "keep"
assert (workspace / engine.KEEP_WORKSPACE).is_file()
'
    [ "$status" -eq 0 ]
    [[ $output == *"original changed during conversion"* ]]
}

@test "one-argument creation refuses an occupied default target" {
    write_file "$SRC/keep.txt" keep
    ln -s "$TEST_ROOT/missing" "$SRC.sb"
    run_stub "$SRC"
    [ "$status" -eq 4 ]
    [ "$(readlink "$SRC.sb")" = "$TEST_ROOT/missing" ]
    [ "$(cat "$SRC/keep.txt")" = keep ]
}

@test "json creation still requires an explicit target and writes no stdout on usage errors" {
    local result=0
    "$DIR2SB" --json "$SRC" >"$OUT/stdout" 2>"$OUT/stderr" || result=$?
    [ "$result" -eq 1 ]
    [ ! -s "$OUT/stdout" ]
    grep -q 'Usage:' "$OUT/stderr"
    [ ! -e "$SRC.sb" ]
}

@test "unknown option is rejected" {
    run_stub --bogus "$SRC" "$OUT/x.sb"
    [ "$status" -eq 1 ]
    [[ $output == *"Unknown option"* ]]
}

@test "invalid compression type is rejected before any work" {
    run_stub --comp bogus "$SRC" "$OUT/x.sb"
    [ "$status" -eq 1 ]
    [[ $output == *"Invalid compression"* ]]
    [ ! -e "$OUT/x.sb" ]
}

@test "version prints the program name and version" {
    run_stub --version
    [ "$status" -eq 0 ]
    [[ $output == "dir2sb "* ]]
}

@test "privileged flags require root" {
    (( EUID == 0 )) && skip 'requires an unprivileged user'
    run_stub --keep-ownership "$SRC" "$OUT/x.sb"
    [ "$status" -eq 1 ]
    [[ $output == *"requires root"* ]]
}

# --- non-destructive contract --------------------------------------------

@test "an existing target is never overwritten" {
    write_file "$SRC/file.txt" data
    printf 'original\n' >"$OUT/exists.sb"
    run_stub "$SRC" "$OUT/exists.sb"
    [ "$status" -eq 4 ]
    [ "$(cat "$OUT/exists.sb")" = original ]
}

@test "a missing source directory is reported" {
    run_stub "$TEST_ROOT/absent" "$OUT/x.sb"
    [ "$status" -eq 2 ]
    [[ $output == *"not a directory"* ]]
}

@test "the source tree is left unchanged" {
    write_file "$SRC/keep.txt" keep
    local before
    before=$(find "$SRC" | sort)
    run_stub "$SRC" "$OUT/module.sb"
    [ "$status" -eq 0 ]
    [ "$before" = "$(find "$SRC" | sort)" ]
}

@test "source path replacement cannot redirect the compressor" {
    write_file "$SRC/keep.txt" original
    run env PATH="$TOOLS:$SYSTEM_PATH" NO_COLOR=1 MKSQUASHFS_STATE="$STATE" \
        MKSQUASHFS_REPLACE_SOURCE="$SRC" \
        "$DIR2SB" "$SRC" "$OUT/module.sb"
    [ "$status" -eq 0 ]
    [ "$(cat "$STATE/tree/keep.txt")" = original ]
    [ ! -e "$STATE/tree/not-source.txt" ]
}

# --- list-argv and root-tree semantics -----------------------------------

@test "the mksquashfs invocation uses selective ownership actions" {
    write_file "$SRC/weird name.txt" spaced
    run_stub "$SRC" "$OUT/space out.sb"
    [ "$status" -eq 0 ]
    [ -e "$OUT/space out.sb" ]
    mapfile -d '' -t args <"$STATE/args"
    local joined="${args[*]}"
    [[ $joined == *-noappend* ]]
    [[ $joined != *-all-root* ]]
    [[ $joined == *'uid_range(1000,60000)'* ]]
    [[ $joined == *zstd* ]]
    # The resolved source and the reserved staging file are passed positionally.
    [[ ${args[0]} == . ]]
    [[ ${args[1]} == *"/.dir2sb."* ]]
}

@test "keep-ownership omits the all-root normalization" {
    (( EUID == 0 )) || skip 'requires root to preserve ownership'
    write_file "$SRC/file.txt" data
    run_stub --keep-ownership "$SRC" "$OUT/owned.sb"
    [ "$status" -eq 0 ]
    mapfile -d '' -t args <"$STATE/args"
    [[ ${args[*]} != *-all-root* ]]
    [[ ${args[*]} != *-action* ]]
}

# --- machine-readable result and phases ----------------------------------

@test "json mode emits ordered phases and an identity/digest result" {
    write_file "$SRC/file.txt" data
    run_stub --json "$SRC" "$OUT/module.sb"
    [ "$status" -eq 0 ]
    [[ $output == *'"phase":"prepare"'* ]]
    [[ $output == *'"phase":"compress"'* ]]
    [[ $output == *'"phase":"verify"'* ]]
    [[ $output == *'"phase":"publish"'* ]]
    [[ $output == *'"phase":"complete"'* ]]
    [[ $output == *'"product": "dir2sb"'* ]]
    [[ $output == *'"sha256":'* ]]
    [[ $output == *'"inode":'* ]]
}

@test "json mode emits only JSON objects" {
    write_file "$SRC/file.txt" data
    run_stub --json "$SRC" "$OUT/module.sb"
    [ "$status" -eq 0 ]
    while IFS= read -r line; do
        env LINE="$line" python3 -c 'import json, os; assert isinstance(json.loads(os.environ["LINE"]), dict)'
    done <<<"$output"
}

# --- failure and cancellation --------------------------------------------

@test "a failing mksquashfs leaves no output or staging file" {
    write_file "$SRC/file.txt" data
    run env PATH="$TOOLS:$SYSTEM_PATH" NO_COLOR=1 MKSQUASHFS_FAIL=true \
        "$DIR2SB" "$SRC" "$OUT/module.sb"
    [ "$status" -eq 5 ]
    [ ! -e "$OUT/module.sb" ]
    run find "$OUT" -name '.dir2sb.*'
    [ -z "$output" ]
}

@test "an invalid staged module is never published" {
    write_file "$SRC/file.txt" data
    run env PATH="$TOOLS:$SYSTEM_PATH" NO_COLOR=1 \
        MKSQUASHFS_INVALID_OUTPUT=true \
        "$DIR2SB" "$SRC" "$OUT/module.sb"
    [ "$status" -eq 5 ]
    [ ! -e "$OUT/module.sb" ]
    run find "$OUT" -name '.dir2sb.*'
    [ -z "$output" ]
}

@test "post-build verification rejects newly introduced special files" {
    write_file "$SRC/file.txt" data
    run env PATH="$TOOLS:$SYSTEM_PATH" NO_COLOR=1 \
        MKSQUASHFS_INJECT_SPECIAL=true \
        "$DIR2SB" "$SRC" "$OUT/module.sb"
    [ "$status" -eq 5 ]
    [[ $output == *"special files"* ]]
    [ ! -e "$OUT/module.sb" ]
    run find "$OUT" -name '.dir2sb.*'
    [ -z "$output" ]
}

@test "post-build verification fails closed when its log cannot be created" {
    write_file "$SRC/file.txt" data
    cat >"$TOOLS/mktemp" <<'SH'
#!/bin/sh
case "$*" in
*.dir2sb-verify.*) exit 1 ;;
esac
exec /usr/bin/mktemp "$@"
SH
    chmod 0755 "$TOOLS/mktemp"

    run env PATH="$TOOLS:$SYSTEM_PATH" NO_COLOR=1 \
        "$DIR2SB" "$SRC" "$OUT/module.sb"
    [ "$status" -eq 5 ]
    [[ $output == *"temporary verification log"* ]]
    [ ! -e "$OUT/module.sb" ]
}

@test "a leader-exit compressor group is terminated before publication" {
    write_file "$SRC/file.txt" data
    local marker="$TEST_ROOT/leader-marker"
    run env PATH="$TOOLS:$SYSTEM_PATH" NO_COLOR=1 \
        MKSQUASHFS_SLEEP=true MKSQUASHFS_LEADER_EXIT=true \
        MKSQUASHFS_SLEEP_MARKER="$marker" \
        "$DIR2SB" "$SRC" "$OUT/module.sb"
    [ "$status" -eq 5 ]
    local descendant
    descendant=$(sed -n '2p' "$marker")
    for _ in {1..100}; do kill -0 "$descendant" 2>/dev/null || break; sleep 0.05; done
    ! kill -0 "$descendant" 2>/dev/null
    [ ! -e "$OUT/module.sb" ]
}

@test "SIGTERM cancels the conversion, cleans up, and reaps the tool" {
    write_file "$SRC/file.txt" data
    local marker="$TEST_ROOT/marker"
    env PATH="$TOOLS:$SYSTEM_PATH" NO_COLOR=1 \
        MKSQUASHFS_SLEEP=true MKSQUASHFS_SLEEP_MARKER="$marker" \
        "$DIR2SB" "$SRC" "$OUT/module.sb" &
    local pid=$!
    for _ in {1..100}; do [ -s "$marker" ] && break; sleep 0.05; done
    local child
    child=$(head -n1 "$marker")
    kill -TERM "$pid"
    local status=0
    wait "$pid" || status=$?
    [ "$status" -eq 130 ]
    for _ in {1..100}; do kill -0 "$child" 2>/dev/null || break; sleep 0.05; done
    ! kill -0 "$child" 2>/dev/null
    [ ! -e "$OUT/module.sb" ]
    run find "$OUT" -name '.dir2sb.*'
    [ -z "$output" ]
}

@test "caller marker cancels a privileged compressor across the UID boundary" {
    (( EUID != 0 )) || skip 'requires an unprivileged caller'
    command -v sudo >/dev/null || skip 'sudo unavailable'
    sudo -n /usr/bin/test 1 = 1 2>/dev/null || skip 'passwordless sudo unavailable'
    write_file "$SRC/file.txt" data
    local ready="$TEST_ROOT/ready" cancel="$TEST_ROOT/cancel"
    sudo -n env PATH="$TOOLS:$SYSTEM_PATH" NO_COLOR=1 \
        MKSQUASHFS_SLEEP=true MKSQUASHFS_SLEEP_MARKER="$ready" \
        "$DIR2SB" --cancel-file "$cancel" "$SRC" "$OUT/module.sb" &
    local pid=$!
    for _ in {1..100}; do [ -s "$ready" ] && break; sleep 0.05; done
    [ -s "$ready" ]
    touch "$cancel"
    local status=0
    wait "$pid" || status=$?
    [ "$status" -eq 130 ]
    [ ! -e "$OUT/module.sb" ]
    run find "$OUT" -name '.dir2sb.*'
    [ -z "$output" ]
}

# --- special-object rejection --------------------------------------------

@test "device nodes, sockets, and FIFOs are rejected rootlessly" {
    write_file "$SRC/file.txt" data
    mkfifo "$SRC/pipe" 2>/dev/null || skip 'the test filesystem disallows FIFOs'
    run_stub "$SRC" "$OUT/module.sb"
    [ "$status" -eq 3 ]
    [ ! -e "$OUT/module.sb" ]
}

# --- real-tool round-trip conformance ------------------------------------

@test "real tools normalize user IDs except home and opt while preserving service IDs" {
    require_real_tools
    (( EUID == 0 )) || skip 'requires root to create mixed-owner fixtures'
    local path
    for path in usr/bin/tool etc/user.conf boot/file root/file lib64/file \
        opt/app/file home/user/file var/lib/app/file srv/app/file custom/file; do
        write_file "$SRC/$path" data
    done
    chown -R 1000:1001 "$SRC"
    write_file "$SRC/etc/service.conf" service
    chown 33:44 "$SRC/etc/service.conf"
    write_file "$SRC/usr/bin/nobody-file" nobody
    chown 65534:65534 "$SRC/usr/bin/nobody-file"
    write_file "$SRC/usr/bin/dynamic-file" dynamic
    chown 61184:61184 "$SRC/usr/bin/dynamic-file"
    write_file "$SRC/etc/mixed.conf" mixed
    chown 1000:44 "$SRC/etc/mixed.conf"
    chmod 0640 "$SRC/etc/mixed.conf"
    ln -s ../../home/user/file "$SRC/usr/bin/link"
    chown -h 1000:1001 "$SRC/usr/bin/link"
    ln "$SRC/home/user/file" "$SRC/usr/bin/hardlink"
    local before
    before=$(find "$SRC" -printf '%P %U:%G %m %l\n' | sort)
    run_real --comp gzip "$SRC" "$OUT/owners.sb"
    [ "$status" -eq 0 ]
    [ "$before" = "$(find "$SRC" -printf '%P %U:%G %m %l\n' | sort)" ]
    run unsquashfs -no-progress -d "$OUT/owners" "$OUT/owners.sb"
    [ "$status" -eq 0 ]
    for path in . usr usr/bin usr/bin/tool etc etc/user.conf boot boot/file \
        root root/file lib64 lib64/file opt home var srv usr/bin/link usr/bin/hardlink \
        var/lib var/lib/app/file srv/app srv/app/file custom custom/file; do
        [ "$(stat -c '%u:%g' "$OUT/owners/$path")" = 0:0 ]
    done
    for path in opt/app opt/app/file home/user home/user/file; do
        local owner
        owner=$(stat -c '%u:%g' "$OUT/owners/$path")
        [ "$owner" = 1000:1001 ] || { printf '%s: %s\n' "$path" "$owner"; return 1; }
    done
    [ "$(stat -c '%u:%g' "$OUT/owners/etc/service.conf")" = 33:44 ]
    [ "$(stat -c '%u:%g' "$OUT/owners/usr/bin/nobody-file")" = 65534:65534 ]
    [ "$(stat -c '%u:%g' "$OUT/owners/usr/bin/dynamic-file")" = 61184:61184 ]
    [ "$(stat -c '%u:%g:%a' "$OUT/owners/etc/mixed.conf")" = 0:44:640 ]
    [ "$(readlink "$OUT/owners/usr/bin/link")" = ../../home/user/file ]
}

@test "real keep-ownership preserves even standard system directory owners" {
    require_real_tools
    (( EUID == 0 )) || skip 'requires root to create mixed-owner fixtures'
    write_file "$SRC/usr/bin/tool" data
    chown -R 1000:1001 "$SRC"
    run_real --comp gzip --keep-ownership "$SRC" "$OUT/owners.sb"
    [ "$status" -eq 0 ]
    run unsquashfs -no-progress -d "$OUT/owners" "$OUT/owners.sb"
    [ "$status" -eq 0 ]
    [ "$(stat -c '%u:%g' "$OUT/owners")" = 1000:1001 ]
    [ "$(stat -c '%u:%g' "$OUT/owners/usr/bin/tool")" = 1000:1001 ]
}

@test "extracted modules automatically preserve metadata through a real round-trip" {
    require_real_tools
    (( EUID == 0 )) || skip 'requires privileged extraction and mixed-owner fixtures'
    write_file "$SRC/etc/private/key" secret
    write_file "$SRC/var/lib/service/data" service
    write_file "$SRC/usr/bin/user-owned" user
    write_file "$SRC/opt/app/file" opt
    chown -R 33:44 "$SRC/var/lib/service"
    chown 1234:2345 "$SRC/usr/bin/user-owned" "$SRC/opt/app/file"
    chmod 0700 "$SRC/etc/private"
    chmod 0600 "$SRC/etc/private/key"
    chmod 4750 "$SRC/usr/bin/user-owned"
    ln "$SRC/var/lib/service/data" "$SRC/var/lib/service/link"
    ln -s var/lib/service "$SRC/service-link"
    mkdir "$SRC/empty"
    find "$SRC" -exec touch -h -d @1700000000 {} +
    local before
    before=$(find "$SRC" -printf '%P %U:%G %m %y %l %T@\n' | sort)
    run mksquashfs "$SRC" "$OUT/original.sb" -comp gzip -noappend -no-progress
    [ "$status" -eq 0 ]
    run "$SB2DIR" --keep-ownership --allow-special "$OUT/original.sb" "$OUT/extracted"
    [ "$status" -eq 0 ]
    [ -f "$OUT/extracted/.minios-module-origin.json" ]
    # No --keep-ownership here: provenance must select preservation itself.
    run_real --comp gzip "$OUT/extracted" "$OUT/repacked.sb"
    [ "$status" -eq 0 ]
    run unsquashfs -no-progress -d "$OUT/restored" "$OUT/repacked.sb"
    [ "$status" -eq 0 ]
    [ ! -e "$OUT/restored/.minios-module-origin.json" ]
    [ "$before" = "$(find "$OUT/restored" -printf '%P %U:%G %m %y %l %T@\n' | sort)" ]
    [ "$(stat -c %i "$OUT/restored/var/lib/service/data")" = \
      "$(stat -c %i "$OUT/restored/var/lib/service/link")" ]
    [ "$(cat "$OUT/restored/etc/private/key")" = secret ]
}

@test "rootless extraction is marked and cannot silently become a system module" {
    require_real_tools
    (( EUID != 0 )) || skip 'requires unprivileged extraction'
    write_file "$SRC/file" data
    run_real --comp gzip "$SRC" "$OUT/original.sb"
    [ "$status" -eq 0 ]
    run "$SB2DIR" "$OUT/original.sb" "$OUT/extracted"
    [ "$status" -eq 0 ]
    run_real --comp gzip "$OUT/extracted" "$OUT/repacked.sb"
    [ "$status" -eq 3 ]
    [[ $output == *'extracted without preserving ownership'* ]]
    [ ! -e "$OUT/repacked.sb" ]
}

@test "privileged module round-trip preserves capabilities xattrs and devices" {
    require_real_tools
    (( EUID == 0 )) || skip 'requires privileged filesystem attributes'
    local tool
    for tool in setfattr getfattr setcap getcap; do
        command -v "$tool" >/dev/null || skip "$tool is unavailable"
    done
    write_file "$SRC/usr/bin/tool" executable
    chmod 0755 "$SRC/usr/bin/tool"
    setcap cap_net_bind_service=ep "$SRC/usr/bin/tool"
    setfattr -n user.minios-test -v preserved "$SRC/usr/bin/tool"
    mkdir "$SRC/dev"
    mknod "$SRC/dev/test-null" c 1 3 || skip 'device nodes unsupported'
    mkfifo "$SRC/dev/test-pipe"
    local attrs
    attrs=$(getfattr --only-values -n security.capability "$SRC/usr/bin/tool" | base64)
    run mksquashfs "$SRC" "$OUT/original.sb" -comp gzip -noappend -no-progress
    [ "$status" -eq 0 ]
    run "$SB2DIR" --keep-ownership --allow-special "$OUT/original.sb" "$OUT/extracted"
    [ "$status" -eq 0 ]
    run_real --comp gzip "$OUT/extracted" "$OUT/repacked.sb"
    [ "$status" -eq 0 ]
    run unsquashfs -no-progress -d "$OUT/restored" "$OUT/repacked.sb"
    [ "$status" -eq 0 ]
    [ "$attrs" = "$(getfattr --only-values -n security.capability "$OUT/restored/usr/bin/tool" | base64)" ]
    [ "$(getfattr --only-values -n user.minios-test "$OUT/restored/usr/bin/tool")" = preserved ]
    [ "$(stat -c '%t:%T:%a:%u:%g' "$SRC/dev/test-null")" = \
      "$(stat -c '%t:%T:%a:%u:%g' "$OUT/restored/dev/test-null")" ]
    [ -p "$OUT/restored/dev/test-pipe" ]
}

@test "invalid or linked origin records are never silently excluded" {
    write_file "$SRC/.minios-module-origin.json" '{}'
    run_stub "$SRC" "$OUT/invalid.sb"
    [ "$status" -eq 3 ]
    [ ! -e "$OUT/invalid.sb" ]
    rm "$SRC/.minios-module-origin.json"
    ln -s /dev/null "$SRC/.minios-module-origin.json"
    run_stub "$SRC" "$OUT/linked.sb"
    [ "$status" -ne 0 ]
    [ ! -e "$OUT/linked.sb" ]
}

@test "real tools round-trip files, modes, links, and empty directories" {
    require_real_tools
    write_file "$SRC/top.txt" top
    write_file "$SRC/nested/deep.txt" deep
    chmod 0640 "$SRC/top.txt"
    ln -s top.txt "$SRC/link"
    mkdir -p "$SRC/empty"
    run_real --json "$SRC" "$OUT/module.sb"
    [ "$status" -eq 0 ]
    run env PATH="$SYSTEM_PATH" NO_COLOR=1 "$SB2DIR" "$OUT/module.sb" "$OUT/restored"
    [ "$status" -eq 0 ]
    run diff -r --exclude=.minios-module-origin.json "$SRC" "$OUT/restored"
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$OUT/restored/top.txt")" = 640 ]
    [ -L "$OUT/restored/link" ]
    [ -d "$OUT/restored/empty" ]
}

@test "real tools place the source contents at the module root" {
    require_real_tools
    write_file "$SRC/marker.txt" marker
    run_real "$SRC" "$OUT/module.sb"
    [ "$status" -eq 0 ]
    run env PATH="$SYSTEM_PATH" unsquashfs -ll "$OUT/module.sb"
    [ "$status" -eq 0 ]
    # No accidental extra top-level directory named after the source.
    [[ $output == *"/marker.txt"* ]]
    [[ $output != *"/source tree/"* ]]
}

@test "real round-trip preserves user extended attributes" {
    require_real_tools
    command -v setfattr >/dev/null 2>&1 || skip 'setfattr is unavailable'
    write_file "$SRC/file.txt" data
    setfattr -n user.demo -v value "$SRC/file.txt" 2>/dev/null ||
        skip 'the test filesystem disallows user xattrs'
    run_real "$SRC" "$OUT/module.sb"
    [ "$status" -eq 0 ]
    run env PATH="$SYSTEM_PATH" NO_COLOR=1 "$SB2DIR" "$OUT/module.sb" "$OUT/restored"
    [ "$status" -eq 0 ]
    run getfattr --absolute-names -n user.demo --only-values "$OUT/restored/file.txt"
    [ "$status" -eq 0 ]
    [ "$output" = value ]
}
