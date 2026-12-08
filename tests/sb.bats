#!/usr/bin/env bats

setup() {
    SB="$BATS_TEST_DIRNAME/../bin/sb"
    TEST_ROOT="${MINIOS_TOOLS_TEST_TMPDIR:-${BATS_TEST_TMPDIR:-${BATS_TMPDIR:-${TMPDIR:-/tmp}}}}/sb job $BATS_TEST_NUMBER"
    mkdir -p "$TEST_ROOT"
    export MINIOS_AUFS_BRANCH_LOCK="$TEST_ROOT/aufs-branches.lock"
    : >"$MINIOS_AUFS_BRANCH_LOCK"
}

load_sb_functions() {
    local source_file="$TEST_ROOT/sb-functions"
    sed -e '/^if \[\[ $# -eq 0 \]\]; then$/,$d' \
        -e 's@/usr/lib/live/module-cache-groups.sh@"$TEST_ROOT/cache-selector"@g' \
        -e 's@/usr/sbin/minios-update-users@"$TEST_ROOT/users-helper"@g' \
        -e 's@/usr/sbin/minios-update-cache@"$TEST_ROOT/cache-helper"@g' \
        "$SB" >"$source_file"
    set --
    # shellcheck disable=SC1090
    source "$source_file"
    LIVE="$TEST_ROOT/live"
    protocol_helper_path() {
        printf '%s\n' "$BATS_TEST_DIRNAME/../lib/minios_protocol.py"
    }
    converter_engine_path() {
        printf '%s\n' "$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    }
}

mock_next_boot_mounts() {
    data_source=/dev/data-alias
    data_device=8:1
    perch_source=/dev/perch-alias
    perch_device=8:2
    findmnt() {
        # Bats 0.4 leaves IFS set to newline after run. Match the actual argv.
        [[ $# == 6 && $1 == -rn && $2 == --nofsroot && $5 == -o && $6 == SOURCE ]] || return 1
        case "$3:$4" in
        "--mountpoint:$LIVE/perch")
            [ -n "$perch_source" ] && printf '%s\n' "$perch_source" ;;
        "--target:$data")
            [ -n "$data_source" ] && printf '%s\n' "$data_source" ;;
        *) return 1 ;;
        esac
    }
    stat() {
        case "${!#}" in
        /dev/data-alias) printf 'block special file:%s\n' "$data_device" ;;
        /dev/perch-alias) printf 'block special file:%s\n' "$perch_device" ;;
        *) return 1 ;;
        esac
    }
}

@test "help and version remain rootless queries" {
    run "$SB" help
    [ "$status" -eq 0 ]
    [[ $output == *"Usage:"* ]]

    run "$SB" version
    [ "$status" -eq 0 ]
    [[ $output == "sb 1.1.0" ]]
}
@test "list reaches the read-only live-state path before privilege checks" {
    run "$SB" list --json
    [[ $output != *"This script must be run as root."* ]]
}

@test "runtime refresh uses the documented live module mode setting" {
    load_sb_functions
    PACKAGE_FORMAT=legacy
    LIVE_MODULE_MODE=simple
    function /usr/sbin/minios-update-dpkg { printf '%s\n' "$3"; }
    run refresh_dpkg
    [ "$status" -eq 0 ]
    [ -z "$output" ]

    LIVE_MODULE_MODE=merged
    run refresh_dpkg
    [ "$status" -eq 0 ]
    [ "$output" = merged ]

    PACKAGE_FORMAT=format-1
    LIVE_MODULE_MODE=simple
    run refresh_dpkg
    [ "$status" -eq 0 ]
    [ "$output" = simple ]
}

@test "module mode follows boot configuration and command-line precedence" {
    load_sb_functions
    local config="$TEST_ROOT/config" cmdline="$TEST_ROOT/cmdline"
    unset LIVE_MODULE_MODE LIVE_CONFIG_CMDLINE
    mkdir -p "$config/config.conf.d"
    : >"$cmdline"

    read_mode() {
        load_module_mode "$config" "$cmdline"
        printf '%s\n' "$LIVE_MODULE_MODE"
    }

    run read_mode
    [ "$output" = simple ]

    printf '%s\n' 'LIVE_MODULE_MODE=merged' >"$config/config.conf"
    run read_mode
    [ "$output" = merged ]

    printf '%s\n' 'LIVE_MODULE_MODE=merged' >"$config/config.conf.d/10-first.conf"
    printf '%s\n' 'LIVE_MODULE_MODE=simple' >"$config/config.conf.d/20-last.conf"
    run read_mode
    [ "$output" = simple ]

    printf '%s\n' 'LIVE_CONFIG_CMDLINE="module-mode=simple' \
        'live-config.module-mode=merged"' >>"$config/config.conf.d/20-last.conf"
    run read_mode
    [ "$output" = merged ]

    printf '%s\n' 'live-config.module-mode=merged module-mode=simple' >"$cmdline"
    run read_mode
    [ "$output" = simple ]
}

@test "tools can be installed with the legacy live-config and without the state tool" {
    control="$BATS_TEST_DIRNAME/../debian/control"
    run grep -E '^(Depends|Recommends):.*(minios-live-config|minios-dpkg-state)|^Breaks:.*minios-live-config' "$control"
    [ "$status" -ne 0 ]
    grep -Fxq 'Breaks: minios-dpkg-state (<< 12.0.1)' "$control"
}

@test "legacy fallback locks both dpkg files across exec without the state tool" {
    local helper="$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    local db="$TEST_ROOT/dpkg"
    mkdir "$db"
    python3 -I - "$helper" "$db" <<'PY'
import fcntl
import os
import subprocess
import sys

helper, db = sys.argv[1:]
lock = [sys.executable, "-I", helper, "locked-legacy", db]
with open(os.path.join(db, "lock"), "w") as file:
    fcntl.lockf(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
    attempt = subprocess.run(lock + ["/bin/true"], stderr=subprocess.PIPE)
    assert attempt.returncode != 0 and b"dpkg database is busy" in attempt.stderr

with subprocess.Popen(lock + ["/bin/sh", "-c", 'echo "$MINIOS_DPKG_LOCKED"; read -r line'],
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as held:
    assert held.stdout.readline() == b"1\n"
    for name in ("lock-frontend", "lock"):
        with open(os.path.join(db, name), "r+") as file:
            try:
                fcntl.lockf(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError("{} was not locked across exec".format(name))
    assert held.communicate(b"\n")[0] == b""
    assert held.returncode == 0
PY
}

@test "nested activation refresh inherits the OFD-locked dpkg descriptors" {
    load_sb_functions
    local helper="$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    local state_tool=${MINIOS_DPKG_STATE_TEST_TOOL:-$(command -v minios-dpkg-state)}
    local root="$TEST_ROOT/locked-root" db="$TEST_ROOT/locked-root/var/lib/dpkg"
    local script="$TEST_ROOT/activate-refresh"
    mkdir -p "$db"
    cat >"$script" <<'SH'
set -e
SB_FUNCTIONS=$1
DPKG_FIXTURE=$2
. "$SB_FUNCTIONS"
LIVE_MODULE_MODE=merged
BUNDLES=$DPKG_FIXTURE/bundles
CHANGES=$DPKG_FIXTURE/changes
activate() {
    have_dpkg_locks "$DPKG_FIXTURE"
    ACTIVATION_PENDING=$DPKG_FIXTURE/extra.sb
    touch "$ACTIVATION_PENDING"
}
function /usr/sbin/minios-update-dpkg {
    [[ $* == "$BUNDLES $CHANGES merged" ]] || return 1
    /bin/bash -c '. "$1"; have_dpkg_locks "$2"' _ "$SB_FUNCTIONS" "$DPKG_FIXTURE"
}
fix_system() {
    refresh_dpkg
    release_dpkg_locks
}
restart_xfce_panel() { :; }
activate_and_refresh extra.sb
! have_dpkg_locks "$DPKG_FIXTURE"
SH

    run python3 -I "$helper" locked-legacy "$db" /bin/bash "$script" "$TEST_ROOT/sb-functions" "$db"
    [ "$status" -eq 0 ]
    [[ $output == *'MiniOS bundle activated: extra.sb'* ]]

    run "$state_tool" locked "$root" /usr/bin/env MINIOS_DPKG_LOCKED=1 \
        /bin/bash "$script" "$TEST_ROOT/sb-functions" "$db"
    [ "$status" -eq 0 ]
    [[ $output == *'MiniOS bundle activated: extra.sb'* ]]
}

@test "dpkg lock validation rejects stale descriptors and non-dpkg flock locks" {
    load_sb_functions
    local db="$TEST_ROOT/dpkg"
    mkdir "$db"
    MINIOS_DPKG_LOCKED=1 MINIOS_DPKG_FRONTEND_FD=64 MINIOS_DPKG_DB_FD=65
    run have_dpkg_locks "$db"
    [ "$status" -ne 0 ]

    exec 64>"$db/lock-frontend" 65>"$db/lock"
    flock -x 64
    flock -x 65
    run have_dpkg_locks "$db"
    [ "$status" -ne 0 ]
    exec 64>&- 65>&-
}

@test "JSON list preserves order and delimiter-sensitive paths" {
    load_sb_functions
    root_union_type() { printf '%s\n' aufs; }
    print_branches() {
        [ "$1" = "nul" ] || return 1
        printf '%s\0%s\0' '/run/initramfs/memory/bundles/00 core.sb' '/media/source with space/00 core.sb'
        printf '%s\0%s\0' '/run/initramfs/memory/bundles/01-tab.sb' $'/media/source\twith-tab/01-tab.sb'
        printf '%s\0%s\0' '/run/initramfs/memory/bundles/02-null-source.sb' ''
    }

    run print_branches_json
    [ "$status" -eq 0 ]

    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["schema_version"] == 1; assert d["union_backend"] == "aufs"; assert [m["name"] for m in d["modules"]] == ["00 core.sb","01-tab.sb","02-null-source.sb"]; assert d["modules"][1]["source"] == "/media/source\twith-tab/01-tab.sb"; assert d["modules"][2]["source"] is None' "$output"
    [ "$status" -eq 0 ]
}
@test "JSON list publishes no result after producer failure" {
    load_sb_functions
    root_union_type() { printf '%s\n' overlayfs; }
    print_branches() {
        printf '%s\0%s\0' '/run/initramfs/memory/bundles/00-core.sb' '/source/00-core.sb'
        printf '%s\n' 'injected branch failure' >&2
        return 1
    }

    run print_branches_json
    [ "$status" -ne 0 ]
    [[ $output == *"injected branch failure"* ]]
    [[ $output != *'"type":"result"'* ]]
}

@test "runtime mutation gate uses the mounted root instead of kernel support" {
    load_sb_functions
    root_union_type() { printf '%s\n' overlayfs; }

    run aufs_support
    [ "$status" -ne 0 ]
    [[ $output == *"Runtime module changes require an AUFS root"* ]]
}

@test "aufs-ng branch manifest replaces unavailable AUFS sysfs" {
    load_sb_functions
    BUNDLES="$TEST_ROOT/bundles"
    mkdir -p "$BUNDLES/00-core.sb" "$BUNDLES/02-apps.sb"
    AUFS_BRANCH_MANIFEST="$TEST_ROOT/aufs-branches"
    printf '%s=rw\n%s=rr+wh\n%s=rr+wh\n' \
        "$TEST_ROOT/changes" "$BUNDLES/02-apps.sb" "$BUNDLES/00-core.sb" \
        >"$AUFS_BRANCH_MANIFEST"
    root_union_type() { printf '%s\n' aufs; }
    findmnt() {
        case "$*" in
        *'-o OPTIONS'*) printf '%s\n' rw,si=ng ;;
        *) return 0 ;;
        esac
    }
    print_branch_entry() { printf '%s\n' "$1"; }

    run print_branches
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "$BUNDLES/00-core.sb" ]
    [ "${lines[1]}" = "$BUNDLES/02-apps.sb" ]
}

@test "rootless AUFS readers open the runtime lock read-only" {
    load_sb_functions
    AUFS_BRANCH_LOCK="$TEST_ROOT/aufs-branches.lock"
    : >"$AUFS_BRANCH_LOCK"
    chmod 0444 "$AUFS_BRANCH_LOCK"

    aufs_manifest_lock -s

    [ "$AUFS_MANIFEST_LOCKED" = true ]
}

@test "aufs-ng branch manifest tracks dynamic add and remove" {
    load_sb_functions
    AUFS_BRANCH_MANIFEST="$TEST_ROOT/aufs-branches"
    printf '%s\n%s\n' "$TEST_ROOT/changes=rw" "$TEST_ROOT/00-core.sb=rr+wh" \
        >"$AUFS_BRANCH_MANIFEST"
    umask 022

    aufs_manifest_add "$TEST_ROOT/05-extra.sb"
    [ "$(umask)" = 0022 ]
    [ "$(stat -c %a "$AUFS_BRANCH_MANIFEST")" = 644 ]
    [ "$(sed -n '2p' "$AUFS_BRANCH_MANIFEST")" = "$TEST_ROOT/05-extra.sb=rr+wh" ]
    aufs_manifest_remove "$TEST_ROOT/05-extra.sb"
    [ "$(umask)" = 0022 ]
    [ "$(stat -c %a "$AUFS_BRANCH_MANIFEST")" = 644 ]
    ! grep -Fq 05-extra "$AUFS_BRANCH_MANIFEST"
}

@test "aufs-ng manifest matches boot-time branch aliases" {
    load_sb_functions
    AUFS_BRANCH_MANIFEST="$TEST_ROOT/aufs-branches"
    printf '%s\n%s\n' '/memory/changes=rw' '/memory/bundles/05-extra.sb=rr+wh' \
        >"$AUFS_BRANCH_MANIFEST"

    aufs_manifest_remove '/run/initramfs/memory/bundles/05-extra.sb'

    [ "$(wc -l <"$AUFS_BRANCH_MANIFEST")" -eq 1 ]
    ! grep -Fq 05-extra "$AUFS_BRANCH_MANIFEST"
}

@test "aufs-ng branch manifest serializes concurrent additions" {
    load_sb_functions
    source_file="$TEST_ROOT/sb-functions"
    manifest="$TEST_ROOT/concurrent-aufs-branches"
    printf '%s\n%s\n' "$TEST_ROOT/changes=rw" "$TEST_ROOT/00-core.sb=rr+wh" >"$manifest"

    pids=()
    for index in $(seq 1 12); do
        MINIOS_AUFS_BRANCH_MANIFEST="$manifest" bash -c \
            '. "$1"; aufs_manifest_add "$2"' _ "$source_file" "$TEST_ROOT/$index-extra.sb" &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do
        wait "$pid"
    done

    [ "$(wc -l <"$manifest")" -eq 14 ]
    for index in $(seq 1 12); do
        grep -Fqx "$TEST_ROOT/$index-extra.sb=rr+wh" "$manifest"
    done
}

@test "failed aufs-ng inventory update rolls back activation" {
    load_sb_functions
    LIVE="$TEST_ROOT/live"
    BUNDLES="$LIVE/bundles"
    RAMSTORE="$LIVE/modules"
    AUFS_BRANCH_MANIFEST="$TEST_ROOT/missing-aufs-branches"
    module="$TEST_ROOT/05-extra.sb"
    log="$TEST_ROOT/mount.log"
    mkdir -p "$BUNDLES"
    : >"$module"
    df() { printf '%s\n' '/dev/test 1 1 1 1% /'; }
    print_branches() { return 0; }
    mount() { printf '%s\n' "$*" >>"$log"; return 0; }
    umount() { return 0; }
    aufs_sysfs_available() { return 1; }

    run activate "$module"

    [ "$status" -ne 0 ]
    [[ $output == *"Cannot update AUFS branch inventory"* ]]
    grep -Fq "remount,del:$BUNDLES/05-extra.sb" "$log"
    [ ! -d "$BUNDLES/05-extra.sb" ]
}

@test "activation accepts legacy and neutral branches and rejects a mixed chain before attachment" {
    load_sb_functions
    BUNDLES="$TEST_ROOT/bundles"
    RAMSTORE="$TEST_ROOT/modules"
    local core="$BUNDLES/00-core.sb" module="$TEST_ROOT/50-extra.sb"
    local log="$TEST_ROOT/activation.log" kind
    mkdir -p "$core/var/lib/dpkg"
    : >"$core/var/lib/dpkg/status"
    : >"$module"
    df() { printf '%s\n' '/dev/test 1 1 1 1% /'; }
    print_branches() {
        if [[ ${1:-} == roots ]]; then printf '%s\0' "$core"; fi
    }
    mount() {
        printf '%s\n' "$*" >>"$log"
        if [[ $1 == -n && $kind != none ]]; then
            mkdir -p "${!#}/var/lib/dpkg"
            if [[ $kind == legacy ]]; then
                : >"${!#}/var/lib/dpkg/status"
            else
                mkdir "${!#}/var/lib/dpkg/status.d"
            fi
        fi
    }
    umount() {
        rm -f -- "$1/var/lib/dpkg/status"
        rmdir -- "$1/var/lib/dpkg/status.d" "$1/var/lib/dpkg" "$1/var/lib" "$1/var" 2>/dev/null || true
    }
    aufs_manifest_add() { :; }

    kind=format-1
    run activate "$module"
    [ "$status" -ne 0 ]
    [[ $output == *'mixed legacy and format-1'* ]]
    ! grep -Fq 'remount,add' "$log"
    [ ! -e "$BUNDLES/50-extra.sb" ]
    [ ! -e "$AUFS_BRANCH_LOCK.pending/50-extra.sb" ]

    for kind in legacy none; do
        run activate "$module"
        [ "$status" -eq 0 ]
        grep -Fq "remount,add:1:$BUNDLES/50-extra.sb" "$log"
        umount "$BUNDLES/50-extra.sb"
        rmdir "$BUNDLES/50-extra.sb"
    done
}

@test "retrying a pending activation refreshes dpkg and caches without mounting again" {
    load_sb_functions
    local module="$TEST_ROOT/05-extra.sb"
    RAMSTORE="$TEST_ROOT/modules"
    BUNDLES="$TEST_ROOT/bundles"
    LIVE_MODULE_MODE=merged
    mkdir -p "$RAMSTORE"
    echo module >"$module"
    cp "$module" "$RAMSTORE/05-extra.sb"
    cat >"$TEST_ROOT/cache-helper" <<'SH'
#!/bin/bash
[ "$1" = "${0%/*}/bundles" ] || exit 23
[ "$MINIOS_CACHE_GROUPS" = schemas ] || exit 24
[ "$MINIOS_DRIVER_BUNDLE" = "$1/05-extra.sb" ] || exit 25
if [ ! -e "${0%/*}/cache-ready" ]; then
    echo "injected cache failure" >&2
    exit 42
fi
echo caches
SH
    printf '%s\n' '[[ $1 == "${0%/*}/bundles/05-extra.sb" ]] || exit 23' 'echo schemas' >"$TEST_ROOT/cache-selector"
    chmod +x "$TEST_ROOT/cache-helper"
    aufs_manifest_lock() { :; }
    print_branches() { printf 'branch\t%s\n' "$backing"; }
    mount() { exit 23; }
    refresh_dpkg() { [[ -e "$TEST_ROOT/space" ]] || exit 1; echo refreshed; }
    restart_xfce_panel() { echo panel; }
    for backing in "$module" "$RAMSTORE/05-extra.sb"; do
        mkdir -p "$AUFS_BRANCH_LOCK.pending"
        touch "$AUFS_BRANCH_LOCK.pending/05-extra.sb"
        rm -f "$TEST_ROOT/space" "$TEST_ROOT/cache-ready"
        run activate_and_refresh "$module"
        [ "$status" = 1 ]
        touch "$TEST_ROOT/space"
        run activate_and_refresh "$module"
        [ "$status" = 1 ]
        [[ $output == *'injected cache failure'* ]]
        [[ $output == *'Retry activation to finish.'* ]]
        [[ $output != *'MiniOS bundle activated:'* ]]
        [ -f "$AUFS_BRANCH_LOCK.pending/05-extra.sb" ]

        touch "$TEST_ROOT/cache-ready"
        run activate_and_refresh "$module"
        [ "$status" = 0 ]
        [[ $output == $'refreshed\ncaches\npanel\nMiniOS bundle activated: 05-extra.sb' ]]
        [ ! -e "$AUFS_BRANCH_LOCK.pending/05-extra.sb" ]
        run activate_and_refresh "$module"
        [ "$status" = 0 ]
        [ "$output" = refreshed ]
    done
}

@test "bundle matching follows bext instead of assuming sb" {
    load_sb_functions

    module_name_matches '00-core.mymod' mymod
    ! module_name_matches '00-core.sb' mymod
    ! grep -Fq 'case "$BAS" in *.sb)' "$SB"
}

@test "next-boot collapses source overrides and preserves boot layer order" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    mkdir -p "$data/modules/group" "$LIVE/perch/minios/modules"
    : >"$data/config.conf"
    for file in 00-core.mymod 50-dup.mymod; do : >"$data/$file"; done
    : >"$data/modules/group/20-addon.mymod"
    : >"$data/modules/50-dup.mymod"
    : >"$LIVE/perch/minios/modules/50-dup.mymod"
    : >"$LIVE/perch/minios/modules/60-extra.mymod"

    discover_data_root() { printf '%s\n' "$data"; }
    extra_data_root() { printf '%s\n' "$LIVE/perch/minios"; }
    boot_arg_value() {
        [ "$1" = bext ] && printf '%s\n' mymod
    }

    run print_next_boot json
    [ "$status" -eq 0 ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["bundle_extension"] == "mymod"; assert [m["name"] for m in d["modules"]] == ["00-core.mymod","20-addon.mymod","50-dup.mymod","60-extra.mymod"]; assert d["modules"][2]["origin"] == "persistence"' "$output"
    [ "$status" -eq 0 ]
}

@test "next-boot applies the same load and noload filters" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    mkdir -p "$data/modules"
    : >"$data/config.conf"
    for file in 00-core.sb 01-kernel.sb 05-apps.sb 06-browser.sb; do : >"$data/$file"; done

    discover_data_root() { printf '%s\n' "$data"; }
    extra_data_root() { return 1; }
    boot_arg_value() {
        case "$1" in
        load) printf '%s\n' '00-06' ;;
        noload) printf '%s\n' '05,06' ;;
        esac
    }

    run print_next_boot json
    [ "$status" -eq 0 ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert [m["name"] for m in d["modules"]] == ["00-core.sb","01-kernel.sb"]' "$output"
    [ "$status" -eq 0 ]
}

@test "next-boot discovery can use a mounted MiniOS tree without invented layouts" {
    load_sb_functions
    LIVE="$TEST_ROOT/no-native-layout"
    target="$TEST_ROOT/mounted media"
    data="$target/minios"
    mkdir -p "$data/boot"
    : >"$data/00-core.sb"
    run_data_path() { return 1; }
    findmnt() {
        printf '%s\n' "$target"
    }

    run discover_data_root
    [ "$status" -eq 0 ]
    [ "$output" = "$data" ]
}

@test "next-boot uses the shared selection and keeps the bundle content check" {
    load_sb_functions
    data="$TEST_ROOT/custom MiniOS"
    run_data_path() { printf '%s\n' "$data"; }
    bundle_extension() { printf '%s\n' sb; }
    findmnt() { printf '%s\n' "unexpected mount search" >&2; return 3; }

    mkdir -p "$data/boot"
    run discover_data_root
    [ "$status" -eq 1 ]
    [ -z "$output" ]

    : >"$data/00-core.sb"
    run discover_data_root
    [ "$status" -eq 0 ]
    [ "$output" = "$data" ]
}

@test "next-boot never searches other mounts for invalid or missing native boot authority" {
    load_sb_functions
    target="$TEST_ROOT/other medium"
    mkdir -p "$target/minios/boot"
    : >"$target/minios/00-core.sb"
    findmnt() { printf '%s\n' "$target"; }

    run_data_path() { return 2; }
    run discover_data_root
    [ "$status" -eq 2 ]
    [ -z "$output" ]

    LIVE=/run/initramfs/memory
    run_data_path() { return 1; }
    run discover_data_root
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "external module source requires a mount on a distinct block device" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    mkdir -p "$LIVE/perch/minios/modules" "$data"
    mock_next_boot_mounts

    run extra_data_root "$data"
    [ "$status" -eq 0 ]
    [ "$output" = "$LIVE/perch/minios" ]

    perch_device="$data_device"
    run extra_data_root "$data"
    [ "$status" -eq 1 ]
    [ -z "$output" ]

    perch_device=8:2
    data_source=tmpfs
    run extra_data_root "$data"
    [ "$status" -eq 1 ]
    [ -z "$output" ]

    data_source=/dev/data-alias
    perch_source=""
    run extra_data_root "$data"
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "next-boot ignores a sibling MiniOS tree on a second mount of the system device" {
    load_sb_functions
    data="$TEST_ROOT/data/custom tree/minios"
    decoy="$LIVE/perch/minios"
    mkdir -p "$data/modules" "$decoy/modules" "$decoy/modules-disabled"
    : >"$data/00-core.sb"
    : >"$data/modules/50-selected.sb"
    : >"$decoy/00-core.sb"
    : >"$decoy/modules/51-decoy.sb"
    : >"$decoy/modules-disabled/52-disabled-decoy.sb"
    discover_data_root() { printf '%s\n' "$data"; }
    storage_path_is_durable_writable() { return 0; }
    boot_arg_value() { return 1; }
    mock_next_boot_mounts
    perch_device="$data_device"

    run print_next_boot json
    [ "$status" -eq 0 ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert [(m["name"],m["source"]) for m in d["modules"]] == [("00-core.sb", sys.argv[2] + "/00-core.sb"), ("50-selected.sb", sys.argv[2] + "/modules/50-selected.sb")]; assert not d["disabled_modules"]' "$output" "$data"
    [ "$status" -eq 0 ]

    run next_boot_add_target "$data"
    [ "$status" -eq 0 ]
    [ "$output" = "$data/modules" ]
}

@test "next-boot JSON publishes no result after candidate failure" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    mkdir -p "$data/boot"
    : >"$data/00-core.sb"
    discover_data_root() { printf '%s\n' "$data"; }
    next_boot_candidates() {
        printf '%s\0%s\0' "$data/00-core.sb" base
        printf '%s\n' 'injected next-boot failure' >&2
        return 1
    }

    run print_next_boot json
    [ "$status" -ne 0 ]
    [[ $output == *"injected next-boot failure"* ]]
    [[ $output != *'"type":"result"'* ]]
}

@test "inspect protocol accepts only the legacy unsquashfs 4.3 preamble" {
    helper="$BATS_TEST_DIRNAME/../lib/minios_protocol.py"
    listing="$TEST_ROOT/legacy-listing"
    printf '%s\n' \
        'Parallel unsquashfs: Using 4 processors' \
        '2 inodes (1 blocks) to write' \
        '' \
        '__MINIOS_INSPECT__' \
        '__MINIOS_INSPECT__/etc' >"$listing"
    run python3 -I "$helper" sb-inspect json /tmp/example.sb 123 __MINIOS_INSPECT__ "$listing"
    [ "$status" -eq 0 ]
    [[ $output == *'"entries":["etc"]'* ]]

    sed -i '1s/.*/unexpected preamble/' "$listing"
    run python3 -I "$helper" sb-inspect json /tmp/example.sb 123 __MINIOS_INSPECT__ "$listing"
    [ "$status" -ne 0 ]
}

@test "inspect is rootless and returns a versioned module listing" {
    tree="$TEST_ROOT/inspect tree"
    module="$TEST_ROOT/inspect module.sb"
    mkdir -p "$tree/etc" "$tree/empty"
    printf '%s\n' value >"$tree/etc/example.conf"
    mksquashfs "$tree" "$module" -noappend >/dev/null

    run "$SB" inspect "$module" --json
    [ "$status" -eq 0 ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["operation"] == "inspect"; assert d["schema_version"] == 1; assert d["path"] == sys.argv[2]; assert d["size"] > 0; assert d["entry_count"] == len(d["entries"]); assert d["entries"] == ["empty","etc","etc/example.conf"]' "$output" "$module"
    [ "$status" -eq 0 ]
}

@test "inspect human mode lists relative module paths" {
    tree="$TEST_ROOT/human tree"
    module="$TEST_ROOT/human module.sb"
    mkdir -p "$tree/usr/bin"
    printf '%s\n' tool >"$tree/usr/bin/example"
    mksquashfs "$tree" "$module" -noappend >/dev/null

    run "$SB" inspect "$module"
    [ "$status" -eq 0 ]
    [ "$output" = $'usr\nusr/bin\nusr/bin/example' ]
}

@test "inspect publishes no JSON for an invalid module" {
    module="$TEST_ROOT/invalid module.sb"
    stdout_file="$TEST_ROOT/invalid.stdout"
    stderr_file="$TEST_ROOT/invalid.stderr"
    printf '%s\n' not-squashfs >"$module"

    set +e
    "$SB" inspect "$module" --json >"$stdout_file" 2>"$stderr_file"
    result=$?
    set -e
    [ "$result" -ne 0 ]
    [ ! -s "$stdout_file" ]
    [ -s "$stderr_file" ]
}

@test "inspect rejects a line-ambiguous unsquashfs listing" {
    tree="$TEST_ROOT/odd tree"
    module="$TEST_ROOT/odd module.sb"
    stdout_file="$TEST_ROOT/odd.stdout"
    mkdir -p "$tree"
    printf '%s\n' value >"$tree/"$'line\nbreak'
    mksquashfs "$tree" "$module" -noappend >/dev/null

    set +e
    "$SB" inspect "$module" --json >"$stdout_file" 2>/dev/null
    result=$?
    set -e
    [ "$result" -ne 0 ]
    [ ! -s "$stdout_file" ]
}

@test "next-boot reports add availability and per-module removability" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    mkdir -p "$data/modules"
    : >"$data/config.conf"
    : >"$data/00-core.sb"
    : >"$data/modules/50-user.sb"
    mkdir -p "$data/modules-disabled"
    : >"$data/modules-disabled/60-disabled.sb"

    discover_data_root() { printf '%s\n' "$data"; }
    boot_arg_value() { return 1; }
    findmnt() { return 1; }
    storage_path_is_durable_writable() { [ "$1" = "$data" ]; }

    run print_next_boot json
    [ "$status" -eq 0 ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["add_available"] is True; m={x["name"]:x for x in d["modules"]}; assert m["00-core.sb"]["removable"] is False; assert m["50-user.sb"]["removable"] is True; assert [x["name"] for x in d["disabled_modules"]] == ["60-disabled.sb"]; assert d["disabled_modules"][0]["origin"] == "disabled-modules"; assert d["disabled_modules"][0]["removable"] is True' "$output"
    [ "$status" -eq 0 ]
}

@test "next-boot add prefers a durable separate persistence store" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    mkdir -p "$data/changes"
    mock_next_boot_mounts
    storage_path_is_durable_writable() { return 0; }

    run next_boot_add_target "$data"
    [ "$status" -eq 0 ]
    [ "$output" = "$LIVE/perch/minios/modules" ]
}

@test "external system replacement is the next-boot base without a session mount" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    mkdir -p "$data" "$LIVE/perch/minios/modules"
    : >"$data/config.conf"
    : >"$data/00-core.sb"
    : >"$LIVE/perch/minios/00-core.sb"
    mock_next_boot_mounts
    discover_data_root() { printf '%s\n' "$data"; }
    run print_next_boot json
    [ "$status" -eq 0 ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); m=d["modules"]; assert len(m)==1; assert m[0]["source"]==sys.argv[2]; assert m[0]["origin"]=="base"; assert not m[0]["removable"]' "$output" "$LIVE/perch/minios/00-core.sb"
    [ "$status" -eq 0 ]
}

@test "module copy publishes atomically and never replaces an existing target" {
    load_sb_functions
    tree="$TEST_ROOT/copy tree"
    source_module="$TEST_ROOT/source.sb"
    target_dir="$TEST_ROOT/target"
    mkdir -p "$tree" "$target_dir"
    printf '%s\n' original >"$tree/file"
    mksquashfs "$tree" "$source_module" -noappend >/dev/null
    converter_engine_path() {
        printf '%s\n' "$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    }

    publish_module_copy "$source_module" "$target_dir" 50-user.sb
    cmp "$source_module" "$target_dir/50-user.sb"
    before=$(sha256sum "$target_dir/50-user.sb" | awk '{print $1}')

    run publish_module_copy "$source_module" "$target_dir" 50-user.sb
    [ "$status" -ne 0 ]
    after=$(sha256sum "$target_dir/50-user.sb" | awk '{print $1}')
    [ "$before" = "$after" ]
    [ -z "$(find "$target_dir" -maxdepth 1 -name '.minios-module-*.tmp' -print -quit)" ]
}

@test "next-boot add rejects a module excluded by boot filters" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    tree="$TEST_ROOT/filter tree"
    module="$TEST_ROOT/50-blocked.sb"
    mkdir -p "$data/boot" "$tree"
    printf '%s\n' value >"$tree/file"
    mksquashfs "$tree" "$module" -noappend >/dev/null
    discover_data_root() { printf '%s\n' "$data"; }
    boot_arg_value() { [ "$1" = noload ] && printf '%s\n' '50-blocked'; }
    next_boot_add_target() { printf '%s\n' "$data/modules"; }

    run next_boot_add json "$module"
    [ "$status" -ne 0 ]
    [[ $output == *"excluded by the current load/noload"* ]]
    [ ! -e "$data/modules/50-blocked.sb" ]
}

@test "next-boot add publishes a valid module to the selected store" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    tree="$TEST_ROOT/add tree"
    module="$TEST_ROOT/50-user.sb"
    mkdir -p "$data/boot" "$tree"
    printf '%s\n' value >"$tree/file"
    mksquashfs "$tree" "$module" -noappend >/dev/null
    discover_data_root() { printf '%s\n' "$data"; }
    boot_arg_value() { return 1; }
    next_boot_add_target() { printf '%s\n' "$data/modules"; }
    converter_engine_path() {
        printf '%s\n' "$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    }

    run next_boot_add json "$module"
    [ "$status" -eq 0 ]
    [ -f "$data/modules/50-user.sb" ]
    cmp "$module" "$data/modules/50-user.sb"
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["operation"] == "next-boot-add"; assert d["name"] == "50-user.sb"; assert d["path"].endswith("/modules/50-user.sb")' "$output"
    [ "$status" -eq 0 ]
}

@test "next-boot disable preserves a user module and enable restores it" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    local legacy="$TEST_ROOT/legacy" original_inode
    mkdir -p "$data/modules" "$legacy/var/lib/dpkg"
    : >"$data/config.conf"
    : >"$legacy/var/lib/dpkg/status"
    mksquashfs "$legacy" "$data/00-core.sb" -noappend >/dev/null
    cp "$data/00-core.sb" "$data/modules/50-user.sb"
    original_inode=$(stat -c '%d:%i' "$data/modules/50-user.sb")
    discover_data_root() { printf '%s\n' "$data"; }
    boot_arg_value() { return 1; }
    findmnt() { return 1; }
    storage_path_is_durable_writable() { [ "$1" = "$data" ]; }
    converter_engine_path() {
        printf '%s\n' "$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    }

    run next_boot_disable json 50-user.sb
    [ "$status" -eq 0 ]
    [ ! -e "$data/modules/50-user.sb" ]
    [ "$(stat -c '%d:%i' "$data/modules-disabled/50-user.sb")" = "$original_inode" ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["operation"] == "next-boot-disable"; assert d["name"] == "50-user.sb"; assert d["path"].endswith("/modules-disabled/50-user.sb")' "$output"
    [ "$status" -eq 0 ]

    run next_boot_enable json 50-user.sb
    [ "$status" -eq 0 ]
    [ "$(stat -c '%d:%i' "$data/modules/50-user.sb")" = "$original_inode" ]
    [ ! -e "$data/modules-disabled/50-user.sb" ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["operation"] == "next-boot-enable"; assert d["name"] == "50-user.sb"; assert d["path"].endswith("/modules/50-user.sb")' "$output"
    [ "$status" -eq 0 ]

    run next_boot_disable json 00-core.sb
    [ "$status" -ne 0 ]
    [[ $output == *"read-only in the next-boot composition"* ]]
    [ -f "$data/00-core.sb" ]
}

@test "next-boot disable checks the same-name fallback in the filtered resulting chain" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    local extra="$LIVE/perch/minios" legacy="$TEST_ROOT/legacy" format1="$TEST_ROOT/format1"
    local lower="$data/modules/50-user.sb" higher="$extra/modules/50-user.sb"
    mkdir -p "$data/modules" "$extra/modules" "$legacy/var/lib/dpkg" "$format1/var/lib/dpkg/status.d"
    : >"$legacy/var/lib/dpkg/status"
    mksquashfs "$legacy" "$data/00-core.sb" -noappend >/dev/null
    mksquashfs "$format1" "$lower" -noappend >/dev/null
    cp "$data/00-core.sb" "$higher"
    cp "$lower" "$data/modules/55-blocked.sb"
    mock_next_boot_mounts
    discover_data_root() { printf '%s\n' "$data"; }
    boot_arg_value() {
        case "$1" in
        load) printf '%s\n' '00-core,50-user,55-blocked' ;;
        noload) printf '%s\n' '55-blocked' ;;
        esac
    }
    storage_path_is_durable_writable() { [[ $1 == "$data" || $1 == "$LIVE/perch" ]]; }

    run next_boot_disable json 50-user.sb
    [ "$status" -ne 0 ]
    [[ $output == *'mixed legacy and format-1'* ]]
    cmp "$higher" "$data/00-core.sb"
    cmp "$lower" "$data/modules/55-blocked.sb"
    [ ! -e "$extra/modules-disabled" ]

    # The current selection is now mixed; removing the higher-priority
    # candidate repairs it, and the filtered module still has no effect.
    cp "$lower" "$higher"
    cp "$data/00-core.sb" "$lower"
    run next_boot_disable json 50-user.sb
    [ "$status" -eq 0 ]
    [ ! -e "$higher" ]
    cmp "$extra/modules-disabled/50-user.sb" "$data/modules/55-blocked.sb"
    run print_next_boot json
    [ "$status" -eq 0 ]
    run python3 -c 'import json,sys; assert [m["source"] for m in json.loads(sys.argv[1])["modules"]] == sys.argv[2:]' \
        "$output" "$data/00-core.sb" "$lower"
    [ "$status" -eq 0 ]
}

@test "next-boot add and enable reject an incompatible module on a legacy base" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    legacy="$TEST_ROOT/legacy"
    format1="$TEST_ROOT/format1"
    mkdir -p "$data/modules" "$data/modules-disabled" \
        "$legacy/var/lib/dpkg" "$format1/var/lib/dpkg/status.d"
    : >"$legacy/var/lib/dpkg/status"
    mksquashfs "$legacy" "$data/00-core.sb" -noappend >/dev/null
    mksquashfs "$legacy" "$TEST_ROOT/30-legacy.sb" -noappend >/dev/null
    mksquashfs "$format1" "$TEST_ROOT/50-incompatible.sb" -noappend >/dev/null
    cp "$TEST_ROOT/50-incompatible.sb" "$data/modules-disabled/"
    discover_data_root() { printf '%s\n' "$data"; }
    boot_arg_value() { return 1; }
    findmnt() { return 1; }
    storage_path_is_durable_writable() { [ "$1" = "$data" ]; }

    run next_boot_add json "$TEST_ROOT/30-legacy.sb"
    [ "$status" -eq 0 ]
    cmp "$TEST_ROOT/30-legacy.sb" "$data/modules/30-legacy.sb"

    run next_boot_add json "$TEST_ROOT/50-incompatible.sb"
    [ "$status" -ne 0 ]
    [[ $output == *'mixed legacy and format-1'* ]]
    [ ! -e "$data/modules/50-incompatible.sb" ]

    run next_boot_enable json 50-incompatible.sb
    [ "$status" -ne 0 ]
    [[ $output == *'mixed legacy and format-1'* ]]
    [ ! -e "$data/modules/50-incompatible.sb" ]
    cmp "$TEST_ROOT/50-incompatible.sb" "$data/modules-disabled/50-incompatible.sb"
}

@test "next-boot add and enable validate format-1 records before publication" {
    load_sb_functions
    local state_tool=${MINIOS_DPKG_STATE_TEST_TOOL:-$(command -v minios-dpkg-state)}
    data="$TEST_ROOT/data/minios"
    local tree="$TEST_ROOT/modern-tree" db="$TEST_ROOT/modern-tree/var/lib/dpkg"
    mkdir -p "$data/modules" "$data/modules-disabled" "$db" "$TEST_ROOT/neutral-tree" \
        "$TEST_ROOT/symlink-tree/var/lib"
    printf 'Package: example\nStatus: install ok installed\nArchitecture: amd64\nVersion: 1\n\n' \
        >"$TEST_ROOT/status"
    "$state_tool" split /dev/null "$TEST_ROOT/status" "$db/status.d"
    mksquashfs "$tree" "$data/00-core.sb" -noappend >/dev/null
    cp "$data/00-core.sb" "$TEST_ROOT/30-valid.sb"
    local record
    record=$(find "$db/status.d/records" -type f -print -quit)
    printf 'malformed record\n' >"$record"
    mksquashfs "$tree" "$TEST_ROOT/40-invalid.sb" -noappend >/dev/null
    ln -s /db "$TEST_ROOT/symlink-tree/var/lib/dpkg"
    mksquashfs "$TEST_ROOT/symlink-tree" "$TEST_ROOT/50-unsafe.sb" -noappend >/dev/null
    mksquashfs "$TEST_ROOT/neutral-tree" "$TEST_ROOT/60-neutral.sb" -noappend >/dev/null
    cp "$TEST_ROOT/40-invalid.sb" "$data/modules-disabled/"
    discover_data_root() { printf '%s\n' "$data"; }
    boot_arg_value() { return 1; }
    findmnt() { return 1; }
    storage_path_is_durable_writable() { [ "$1" = "$data" ]; }

    run next_boot_add json "$TEST_ROOT/40-invalid.sb"
    [ "$status" -ne 0 ]
    [[ $output == *'invalid format-1 module package state'* ]]
    [ ! -e "$data/modules/40-invalid.sb" ]
    [ -z "$(find "$data/modules" -name '.minios-module-*.tmp' -print -quit)" ]

    run next_boot_enable json 40-invalid.sb
    [ "$status" -ne 0 ]
    [[ $output == *'invalid format-1 module package state'* ]]
    [ ! -e "$data/modules/40-invalid.sb" ]
    cmp "$TEST_ROOT/40-invalid.sb" "$data/modules-disabled/40-invalid.sb"

    run next_boot_add json "$TEST_ROOT/50-unsafe.sb"
    [ "$status" -ne 0 ]
    [[ $output == *'invalid module dpkg path'* ]]
    [ ! -e "$data/modules/50-unsafe.sb" ]

    run next_boot_add json "$TEST_ROOT/60-neutral.sb"
    [ "$status" -eq 0 ]
    run next_boot_add json "$TEST_ROOT/30-valid.sb"
    [ "$status" -eq 0 ]
    run next_boot_disable json 30-valid.sb
    [ "$status" -eq 0 ]
    chmod 0600 "$data/modules-disabled/30-valid.sb"
    local original_inode
    original_inode=$(stat -c '%d:%i' "$data/modules-disabled/30-valid.sb")
    run next_boot_enable json 30-valid.sb
    [ "$status" -eq 0 ]
    [ ! -e "$data/modules-disabled/30-valid.sb" ]
    [ "$(stat -c '%a' "$data/modules/30-valid.sb")" = 600 ]
    [ "$(stat -c '%d:%i' "$data/modules/30-valid.sb")" = "$original_inode" ]
    cmp "$TEST_ROOT/30-valid.sb" "$data/modules/30-valid.sb"
}

@test "next-boot enable refuses a disabled module replaced during validation" {
    load_sb_functions
    local tree="$TEST_ROOT/tree" source="$TEST_ROOT/disabled/50-user.sb"
    local target="$TEST_ROOT/active/50-user.sb" verifier="$TEST_ROOT/bin/unsquashfs"
    mkdir -p "$tree" "${source%/*}" "${target%/*}" "${verifier%/*}"
    mksquashfs "$tree" "$source" -noappend >/dev/null
    {
        printf '#!/bin/bash\nsource=%q\n' "$source"
        cat <<'SH'
set -e
[[ $4 == /proc/self/fd/* && $4 -ef $source ]]
mv -- "$source" "$source.old"
printf 'replacement\n' >"$source"
exec /usr/bin/unsquashfs "$@"
SH
    } >"$verifier"
    chmod 0755 "$verifier"

    run run_convert_engine restore-module "$source" "$target" "$verifier" none
    [ "$status" -ne 0 ]
    [[ $output == *'disabled module changed during validation'* ]]
    [ ! -e "$target" ]
    [ -f "$source.old" ]
    [ "$(cat "$source")" = replacement ]
}

@test "next-boot enable has one name if killed immediately after publication" {
    local engine="$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    local tree="$TEST_ROOT/tree" source="$TEST_ROOT/disabled/50-user.sb"
    local target="$TEST_ROOT/active/50-user.sb" script="$TEST_ROOT/restore.py" original_inode
    mkdir -p "$tree" "${source%/*}" "${target%/*}"
    mksquashfs "$tree" "$source" -noappend >/dev/null
    original_inode=$(stat -c '%d:%i' "$source")
    cat >"$script" <<'PY'
import importlib.util
import os
import signal
import sys

engine, source, target, mode = sys.argv[1:]
spec = importlib.util.spec_from_file_location("engine", engine)
engine = importlib.util.module_from_spec(spec)
spec.loader.exec_module(engine)
rename = engine._RENAMEAT2

def exercise_rename(*args):
    if mode == "occupied":
        with open(target, "xb") as file:
            file.write(b"existing\n")
    result = rename(*args)
    if result == 0 and mode == "interrupt":
        os.kill(os.getpid(), signal.SIGKILL)
    return result

engine._RENAMEAT2 = None if mode == "unsupported" else exercise_rename
sys.exit(engine.main([sys.argv[0], "restore-module", source, target, "/usr/bin/unsquashfs", "none"]))
PY

    run python3 -BI "$script" "$engine" "$source" "$target" unsupported
    [ "$status" -ne 0 ]
    [[ $output == *'atomic no-replace rename is unsupported'* ]]
    [ ! -e "$target" ]
    [ "$(stat -c '%d:%i' "$source")" = "$original_inode" ]

    run python3 -BI "$script" "$engine" "$source" "$target" occupied
    [ "$status" -eq 4 ]
    [ "$(cat "$target")" = existing ]
    [ "$(stat -c '%d:%i' "$source")" = "$original_inode" ]
    rm -- "$target"

    run python3 -BI "$script" "$engine" "$source" "$target" interrupt
    [ "$status" -eq 137 ]
    [ ! -e "$source" ]
    [ "$(stat -c '%d:%i' "$target")" = "$original_inode" ]
}

@test "next-boot delete removes only a writable disabled user module" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    mkdir -p "$data/modules-disabled" "$data/modules"
    : >"$data/config.conf"
    : >"$data/modules-disabled/50-user.sb"
    : >"$data/modules/60-active.sb"
    discover_data_root() { printf '%s\n' "$data"; }
    boot_arg_value() { return 1; }
    findmnt() { return 1; }
    storage_path_is_durable_writable() { [ "$1" = "$data" ]; }
    converter_engine_path() {
        printf '%s\n' "$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    }

    run next_boot_delete json 50-user.sb
    [ "$status" -eq 0 ]
    [ ! -e "$data/modules-disabled/50-user.sb" ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["operation"] == "next-boot-delete"; assert d["name"] == "50-user.sb"; assert d["path"].endswith("/modules-disabled/50-user.sb")' "$output"
    [ "$status" -eq 0 ]

    run next_boot_delete json 60-active.sb
    [ "$status" -ne 0 ]
    [[ $output == *"not disabled for the next boot"* ]]
    [ -f "$data/modules/60-active.sb" ]
}

@test "next-boot delete rejects traversal and a read-only disabled store" {
    load_sb_functions
    data="$TEST_ROOT/data/minios"
    mkdir -p "$data/modules-disabled"
    : >"$data/config.conf"
    : >"$data/modules-disabled/50-user.sb"
    discover_data_root() { printf '%s\n' "$data"; }
    boot_arg_value() { return 1; }
    findmnt() { return 1; }
    storage_path_is_durable_writable() { return 1; }

    run next_boot_delete json ../50-user.sb
    [ "$status" -ne 0 ]
    [[ $output == *"Invalid module name"* ]]

    run next_boot_delete json 50-user.sb
    [ "$status" -ne 0 ]
    [[ $output == *"disabled module store is read-only"* ]]
    [ -f "$data/modules-disabled/50-user.sb" ]
}

@test "module copy validates the staged bytes before publication" {
    load_sb_functions
    source_file="$TEST_ROOT/not-squashfs.sb"
    target_dir="$TEST_ROOT/invalid-target"
    mkdir -p "$target_dir"
    printf '%s\n' invalid >"$source_file"
    converter_engine_path() {
        printf '%s\n' "$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    }

    run publish_module_copy "$source_file" "$target_dir" 50-invalid.sb
    [ "$status" -ne 0 ]
    [ ! -e "$target_dir/50-invalid.sb" ]
    [ -z "$(find "$target_dir" -maxdepth 1 -name '.minios-module-*.tmp' -print -quit)" ]
}

@test "module copy publishes the same inode passed to the SquashFS verifier" {
    load_sb_functions
    local tree="$TEST_ROOT/tree" source="$TEST_ROOT/input.sb" target="$TEST_ROOT/target"
    local verifier="$TEST_ROOT/bin/unsquashfs" seen="$TEST_ROOT/validated-inode"
    mkdir -p "$tree" "$target" "$TEST_ROOT/bin"
    mksquashfs "$tree" "$source" -noappend >/dev/null
    {
        printf '#!/bin/bash\nseen=%q\n' "$seen"
        cat <<'SH'
set -e
[[ $4 == /proc/self/fd/* ]]
stat -Lc '%d:%i' "$4" >"$seen"
exec /usr/bin/unsquashfs "$@"
SH
    } >"$verifier"
    chmod 0755 "$verifier"
    PATH="$TEST_ROOT/bin:$PATH" publish_module_copy "$source" "$target" 50-valid.sb
    [ "$(stat -Lc '%d:%i' "$target/50-valid.sb")" = "$(cat "$seen")" ]
}

@test "privileged module path helpers refuse symlinked directory components" {
    load_sb_functions
    root="$TEST_ROOT/root"
    outside="$TEST_ROOT/outside"
    mkdir -p "$root" "$outside/remove"
    ln -s "$outside" "$root/minios"
    printf '%s\n' keep >"$outside/remove/50-user.sb"
    ln -s "$outside/remove" "$root/remove"
    converter_engine_path() {
        printf '%s\n' "$BATS_TEST_DIRNAME/../lib/minios_convert_engine.py"
    }

    run ensure_relative_directory "$root" minios/modules
    [ "$status" -ne 0 ]
    [ ! -e "$outside/modules" ]

    run secure_remove_module "$root/remove/50-user.sb"
    [ "$status" -ne 0 ]
    [ -f "$outside/remove/50-user.sb" ]
}

@test "sb contains no inline Python source" {
    ! grep -Eq -- '-I[[:space:]]+-c|^[[:space:]]*import[[:space:]]+(json|os|sys|pwd|decimal)' "$SB"
}

@test "protocol helper emits a stable phase record" {
    run python3 -I "$BATS_TEST_DIRNAME/../lib/minios_protocol.py" phase prepare
    [ "$status" -eq 0 ]
    [ "$output" = '{"event":"phase","phase":"prepare"}' ]
}

@test "runtime panel restart uses the same stop and restore flow as deactivation" {
    load_sb_functions
    log="$TEST_ROOT/restart-panel.log"

    capture_xfce_panel_context() {
        printf '%s\n' capture >>"$log"
        XFCE_PANEL_RESTART=true
    }
    stop_xfce_panel() { printf '%s\n' stop >>"$log"; }
    restore_xfce_panel() {
        printf '%s\n' restore >>"$log"
        XFCE_PANEL_RESTART=false
    }

    # Keep the panel's EXIT trap from replacing Bats' test completion trap.
    run restart_xfce_panel

    [ "$status" -eq 0 ]
    [ "$(cat "$log")" = $'capture\nstop\nrestore' ]
}

@test "deactivate validates the active module before touching the desktop panel" {
    load_sb_functions
    BUNDLES="$TEST_ROOT/bundles"
    mkdir -p "$BUNDLES"
    log="$TEST_ROOT/panel.log"

    aufs_manifest_lock() { return 0; }
    print_branches() { return 0; }
    capture_xfce_panel_context() { printf '%s\n' capture >>"$log"; }
    stop_xfce_panel() { printf '%s\n' stop >>"$log"; }

    run deactivate missing.sb

    [ "$status" -ne 0 ]
    [[ $output == *"Can't find active MiniOS bundle missing.sb"* ]]
    [ ! -e "$log" ]
}

@test "detach guard blocks the visible provider of a loaded driver but permits a shadowed copy" {
    load_sb_functions
    local bundle="$TEST_ROOT/lower" upper="$TEST_ROOT/upper" rel="/usr/lib/modules/fixture/driver.ko.zst"
    uname() { echo fixture; }
    modinfo() { echo test-driver; }
    print_branches() { printf '%s\n' "$upper" "$bundle"; }
    mkdir -p "$bundle${rel%/*}" "$TEST_ROOT/union${rel%/*}" "$upper${rel%/*}" "$TEST_ROOT/union/sys/module/test_driver"
    touch "$bundle$rel" "$TEST_ROOT/union$rel"
    run check_bundle_drivers "$bundle" "$TEST_ROOT/union"
    [ "$status" -ne 0 ]
    [[ $output == *'Driver test-driver is loaded'*'next-boot disable'* ]]
    touch "$upper$rel"
    run check_bundle_drivers "$bundle" "$TEST_ROOT/union"
    [ "$status" -eq 0 ]
    rm "$upper$rel"
    rmdir "$TEST_ROOT/union/sys/module/test_driver"
    run check_bundle_drivers "$bundle" "$TEST_ROOT/union"
    [ "$status" -eq 0 ]
}

@test "deactivate keeps the panel stopped until post-removal refresh completes" {
    load_sb_functions
    BUNDLES="$TEST_ROOT/bundles"
    RAMSTORE="$TEST_ROOT/ramstore"
    AUFS_BRANCH_MANIFEST="$TEST_ROOT/no-manifest"
    mkdir -p "$BUNDLES/core.sb/var/lib/dpkg" "$RAMSTORE"
    : >"$BUNDLES/core.sb/var/lib/dpkg/status"
    log="$TEST_ROOT/deactivate.log"
    rmdir_calls=0
    LIVE_MODULE_MODE=merged
    printf '%s\n' '[[ -d $1 ]] || exit 23' 'echo icons' >"$TEST_ROOT/cache-selector"

    aufs_manifest_lock() { return 0; }
    print_branches() { printf '%s\0' "$BUNDLES/test.sb" "$BUNDLES/core.sb"; }
    aufs_manifest_remove() { printf '%s\n' manifest-remove >>"$log"; return 0; }
    capture_xfce_panel_context() { printf '%s\n' capture >>"$log"; XFCE_PANEL_RESTART=true; }
    stop_xfce_panel() { printf '%s\n' stop >>"$log"; }
    restore_xfce_panel() { printf '%s\n' restore >>"$log"; XFCE_PANEL_RESTART=false; }
    rmdir() {
        ((rmdir_calls+=1))
        (( rmdir_calls <= 2 )) && return 1
        command rmdir "$1"
    }
    mount() { printf '%s\n' mount-del >>"$log"; return 0; }
    findmnt() { printf '%s\n' /dev/loop9; }
    backing_file_for_loop() { printf '%s\n' "$TEST_ROOT/source.sb"; }
    umount() { printf '%s\n' umount >>"$log"; return 0; }
    losetup() { return 0; }
    fix_system() {
        [ "$PACKAGE_FORMAT" = legacy ] && [ "$XFCE_PANEL_RESTART" = true ] || return 23
        [[ $1 == icons && ! -d $BUNDLES/test.sb ]] || return 23
        printf '%s\n' fix-system >>"$log"
        return "$cache_status"
    }

    for cache_status in 1 0; do
        mkdir "$BUNDLES/test.sb"
        : >"$log"
        run deactivate test.sb
        [ "$status" = "$cache_status" ]
        [ ! -d "$BUNDLES/test.sb" ]
        [ "$(cat "$log")" = $'capture\nstop\nmanifest-remove\nmount-del\numount\nfix-system\nrestore' ]
        if [ "$cache_status" = 0 ]; then
            [[ $output == *'MiniOS bundle deactivated: test.sb'* ]]
        else
            [[ $output == *'test.sb was detached, but runtime cache refresh failed.'* ]]
            [[ $output != *'MiniOS bundle deactivated:'* ]]
        fi
    done
}

@test "restored Xfce panel does not inherit the AUFS or dpkg locks" {
    load_sb_functions
    result="$TEST_ROOT/panel-fds"
    fake_setpriv="$TEST_ROOT/setpriv"
    fake_panel="$TEST_ROOT/xfce4-panel"
    cat >"$fake_setpriv" <<'SH'
#!/bin/bash
while [[ $1 == --* ]]; do shift; done
exec "$@"
SH
    cat >"$fake_panel" <<SH
#!/bin/bash
if [[ -e /proc/\$\$/fd/9 || -e /proc/\$\$/fd/64 || -e /proc/\$\$/fd/65 ]]; then
    printf '%s\n' open
else
    printf '%s\n' closed
fi >"$result"
printf '%s\n' "\$*" >>"$result"
SH
    chmod +x "$fake_setpriv" "$fake_panel"

    XFCE_PANEL_RESTART=true
    XFCE_PANEL_UID=$(id -u)
    XFCE_PANEL_GID=$(id -g)
    XFCE_PANEL_EXE="$fake_panel"
    XFCE_PANEL_SETPRIV="$fake_setpriv"
    XFCE_PANEL_ENV_BIN=$(command -v env)
    XFCE_PANEL_ENV=("HOME=$TEST_ROOT")
    XFCE_PANEL_ARGS=(--display :42 --sm-client-id test-client)
    exec 9>"$TEST_ROOT/lock"
    exec 64>"$TEST_ROOT/frontend-lock" 65>"$TEST_ROOT/db-lock"
    MINIOS_DPKG_FRONTEND_FD=64 MINIOS_DPKG_DB_FD=65

    restore_xfce_panel
    for _ in $(seq 1 50); do [ -s "$result" ] && break; sleep 0.02; done

    [ "$(sed -n '1p' "$result")" = closed ]
    [ "$(sed -n '2p' "$result")" = '--display :42 --sm-client-id test-client' ]
    exec 9>&- 64>&- 65>&-
}

@test "deactivate restores the Xfce panel when AUFS rejects branch removal" {
    load_sb_functions
    BUNDLES="$TEST_ROOT/bundles"
    AUFS_BRANCH_MANIFEST="$TEST_ROOT/no-manifest"
    mkdir -p "$BUNDLES/test.sb"
    log="$TEST_ROOT/deactivate-failure.log"

    aufs_manifest_lock() { return 0; }
    print_branches() { printf '%s\0' "$BUNDLES/test.sb"; }
    aufs_manifest_remove() { printf '%s\n' manifest-remove >>"$log"; return 0; }
    capture_xfce_panel_context() { printf '%s\n' capture >>"$log"; XFCE_PANEL_RESTART=true; }
    stop_xfce_panel() { printf '%s\n' stop >>"$log"; }
    restore_xfce_panel() { printf '%s\n' restore >>"$log"; XFCE_PANEL_RESTART=false; }
    rmdir() { return 1; }
    mount() { printf '%s\n' mount-rejected >>"$log"; return 1; }

    run deactivate test.sb

    [ "$status" -ne 0 ]
    [[ $output == *"still in use"* ]]
    [ "$(cat "$log")" = $'capture\nstop\nmanifest-remove\nmount-rejected\nrestore' ]
}
