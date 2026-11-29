#!/usr/bin/env bats

setup() {
    WORK="${MINIOS_TOOLS_TEST_TMPDIR:-${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-${TMPDIR:-/tmp}}}}/data-path-$BATS_TEST_NUMBER"
    mkdir -p "$WORK"
    umask 022
    RUNTIME="$WORK/initramfs"
    MEMORY="$RUNTIME/memory"
    MARKER="$RUNTIME/minios-data-path"
    FROM="$RUNTIME/var/log/from.log"
    HELPER="$BATS_TEST_DIRNAME/../lib/minios_data_path.py"
    COMMAND="$BATS_TEST_DIRNAME/../bin/minios-data-path"
}

resolve() {
    python3 -I -c '
import os, runpy, sys
from types import SimpleNamespace
module = runpy.run_path(sys.argv[1])
actual_fstat = os.fstat
bad_owner = sys.argv[3] if len(sys.argv) > 3 else None
def fstat(fd):
    metadata = actual_fstat(fd)
    path = os.readlink("/proc/self/fd/{}".format(fd))
    return SimpleNamespace(st_uid=int(path == bad_owner), st_mode=metadata.st_mode)
os.fstat = fstat
sys.exit(module["main"]([], sys.argv[2]))
' "$HELPER" "$RUNTIME" "$@" 2>"$WORK/stderr"
}

@test "selected marker wins over old logs, RAM copy and default paths" {
    data="$MEMORY/data/portable MiniOS"
    mkdir -p "$data" "$MEMORY/toram" "$MEMORY/data/minios" "$(dirname "$FROM")"
    printf '%s\n' "$data" >"$MARKER"
    printf '%s\n' bad old log >"$FROM"

    run resolve
    [ "$status" -eq 0 ]
    [ "$output" = "$data" ]
    [ ! -s "$WORK/stderr" ]
    resolve >"$WORK/stdout"
    printf '%s\n' "$data" | cmp - "$WORK/stdout"
}

@test "marker can select the ISO or RAM root without inspecting its contents" {
    mkdir -p "$MEMORY/iso/minios" "$MEMORY/toram"
    for data in "$MEMORY/iso/minios" "$MEMORY/toram"; do
        printf '%s' "$data" >"$MARKER"
        run resolve
        [ "$status" -eq 0 ]
        [ "$output" = "$data" ]
    done
}

@test "resolver reports a canonical directory rather than an in-scope symlink" {
    mkdir -p "$MEMORY/data/real tree"
    ln -s 'real tree' "$MEMORY/data/alias"
    printf '%s\n' "$MEMORY/data/alias" >"$MARKER"

    run resolve
    [ "$status" -eq 0 ]
    [ "$output" = "$MEMORY/data/real tree" ]
}

@test "bad authoritative markers never select the legacy or default root" {
    mkdir -p "$MEMORY/data/minios" "$MEMORY/perch/minios" "$MEMORY/data-other/minios" \
        "$(dirname "$FROM")"
    printf '%s\n' minios >"$FROM"
    ln -s "$MEMORY/perch/minios" "$MEMORY/data/escape"
    ln -s "$WORK/missing" "$MEMORY/data/dangling"
    for bad in '' 'data/minios' "$MEMORY" "$MEMORY/perch/minios" \
        "$MEMORY/data/../perch/minios" "$MEMORY/data-other/minios" \
        "$MEMORY/data/escape" "$MEMORY/data/dangling" "$MEMORY/data/missing" \
        "$MEMORY/data/minios"$'\nsecond-line' "$MEMORY/data/minios"$'\r' \
        "$MEMORY/data/minios"$'\t'; do
        printf '%s\n' "$bad" >"$MARKER"
        run resolve
        [ "$status" -eq 2 ]
        [ -z "$output" ]
    done
    printf '%s\0\n' "$MEMORY/data/minios" >"$MARKER"
    run resolve
    [ "$status" -eq 2 ]
    [ -z "$output" ]
}

@test "resolver does not follow line records through symlinks or read special files" {
    mkdir -p "$MEMORY/data/minios" "$(dirname "$FROM")"
    printf '%s\n' "$MEMORY/data/minios" >"$WORK/elsewhere"
    ln -s "$WORK/elsewhere" "$MARKER"
    run resolve
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    rm "$MARKER"
    mkfifo "$FROM"
    run resolve
    [ "$status" -eq 2 ]
    [ -z "$output" ]
}

@test "resolver trusts only owner-controlled records and directories" {
    mkdir -p "$MEMORY/data/minios" "$(dirname "$FROM")"
    printf '%s\n' "$MEMORY/data/minios" >"$MARKER"
    printf '%s\n' minios >"$FROM"
    chmod 0444 "$MARKER"
    run resolve
    [ "$status" -eq 0 ]
    [ "$output" = "$MEMORY/data/minios" ]

    for mode in 0664 0646; do
        chmod "$mode" "$MARKER"
        run resolve
        [ "$status" -eq 2 ]
        [ -z "$output" ]
    done
    chmod 0644 "$MARKER"
    run resolve "$MARKER"
    [ "$status" -eq 2 ]
    [ -z "$output" ]

    chmod 0775 "$RUNTIME"
    run resolve
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    chmod 0755 "$RUNTIME"
    rm "$MARKER"

    run resolve "$FROM"
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    chmod 0666 "$FROM"
    run resolve
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    chmod 0644 "$FROM"

    chmod 0777 "$(dirname "$FROM")"
    run resolve
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    chmod 0755 "$(dirname "$FROM")"
    mv "$(dirname "$FROM")" "$RUNTIME/log"
    ln -s ../log "$(dirname "$FROM")"
    run resolve
    [ "$status" -eq 2 ]
    [ -z "$output" ]
}

@test "legacy log uses medium-relative paths including a leading slash" {
    data="$MEMORY/data/portable tree/system"
    mkdir -p "$data" "$MEMORY/data/minios" "$(dirname "$FROM")"
    for from in "portable tree/system" "/portable tree/system/"; do
        printf '%s\n' "$from" >"$FROM"
        run resolve
        [ "$status" -eq 0 ]
        [ "$output" = "$data" ]
    done
}

@test "legacy ISO marker is supported at either log location" {
    mkdir -p "$MEMORY/data/minios" "$MEMORY/iso/minios" "$RUNTIME/log" "$(dirname "$FROM")"
    printf '%s\n' '../iso/minios' >"$RUNTIME/log/from.log"
    run resolve
    [ "$status" -eq 0 ]
    [ "$output" = "$MEMORY/iso/minios" ]

    cp "$RUNTIME/log/from.log" "$FROM"
    run resolve
    [ "$status" -eq 0 ]
    [ "$output" = "$MEMORY/iso/minios" ]

    printf '%s\n' minios >"$FROM"
    run resolve
    [ "$status" -eq 2 ]
    [ -z "$output" ]
}

@test "invalid legacy records never fall back to RAM or default data" {
    mkdir -p "$MEMORY/data/minios" "$MEMORY/toram" "$MEMORY/iso/minios" "$(dirname "$FROM")"
    ln -s ../iso/minios "$MEMORY/data/escape"
    for bad in '' '../iso/other' '/../iso/minios' '../iso/minios/../minios' \
        'foo/../minios' '../toram' 'escape' $'minios\nminios'; do
        printf '%s\n' "$bad" >"$FROM"
        run resolve
        [ "$status" -eq 2 ]
        [ -z "$output" ]
    done
    rmdir "$MEMORY/toram"
    printf '%s\n' missing >"$FROM"
    run resolve
    [ "$status" -eq 2 ]
    [ -z "$output" ]
}

@test "legacy RAM data can be selected after the original ISO disappears" {
    mkdir -p "$MEMORY/toram" "$MEMORY/data/minios" "$(dirname "$FROM")"
    printf '%s\n' '../iso/minios' >"$FROM"
    run resolve
    [ "$status" -eq 0 ]
    [ "$output" = "$MEMORY/toram" ]
}

@test "without boot records only the fixed MiniOS paths are selected" {
    run resolve
    [ "$status" -eq 1 ]
    [ -z "$output" ]
    mkdir -p "$MEMORY/bundles" "$MEMORY/perch/minios"
    run resolve
    [ "$status" -eq 1 ]
    [ -z "$output" ]
    mkdir -p "$MEMORY/iso/minios"
    run resolve
    [ "$status" -eq 0 ]
    [ "$output" = "$MEMORY/iso/minios" ]
    mkdir -p "$MEMORY/data/minios"
    run resolve
    [ "$status" -eq 0 ]
    [ "$output" = "$MEMORY/data/minios" ]
}

@test "executable rejects extra arguments without printing a path" {
    run "$COMMAND" unexpected
    [ "$status" -eq 2 ]
    [ "$output" = "Usage: minios-data-path" ]
}
