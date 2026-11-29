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
    sed '/^if \[\[ $# -eq 0 \]\]; then$/,$d' "$SB" >"$source_file"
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
        case "$*" in
        "-rn --nofsroot --mountpoint $LIVE/perch -o SOURCE")
            [ -n "$perch_source" ] && printf '%s\n' "$perch_source" ;;
        "-rn --nofsroot --target $data -o SOURCE")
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
    run grep -Fq 'if [ "${LIVE_MODULE_MODE:-}" = "merged" ]; then' "$SB"
    [ "$status" -eq 0 ]
    run grep -Fq 'if [ "${MODULE_MODE:-}" = "merged" ]; then' "$SB"
    [ "$status" -ne 0 ]
}

@test "package rejects only incompatible installed live-config versions" {
    control="$BATS_TEST_DIRNAME/../debian/control"
    run grep -Fx 'Breaks: minios-live-config (<< 12.0.0)' "$control"
    [ "$status" -eq 0 ]
    run grep -E '^(Depends|Recommends):.*minios-live-config' "$control"
    [ "$status" -ne 0 ]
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

@test "retrying an active module republishes dpkg status without mounting again" {
    load_sb_functions
    local module="$TEST_ROOT/05-extra.sb"
    RAMSTORE="$TEST_ROOT/modules"
    mkdir -p "$RAMSTORE"
    echo module >"$module"
    cp "$module" "$RAMSTORE/05-extra.sb"
    aufs_manifest_lock() { :; }
    print_branches() { printf 'branch\t%s\n' "$backing"; }
    mount() { exit 23; }
    refresh_dpkg() { [[ -e "$TEST_ROOT/space" ]] || exit 1; echo refreshed; }
    fix_system() { refresh_dpkg; echo caches; }
    restart_xfce_panel() { echo panel; }
    for backing in "$module" "$RAMSTORE/05-extra.sb"; do
        mkdir -p "$AUFS_BRANCH_LOCK.pending"
        touch "$AUFS_BRANCH_LOCK.pending/05-extra.sb"
        rm -f "$TEST_ROOT/space"
        run activate_and_refresh "$module"
        [ "$status" = 1 ]
        touch "$TEST_ROOT/space"
        run activate_and_refresh "$module"
        [ "$status" = 0 ]
        [[ $output == $'refreshed\ncaches\npanel\nMiniOS bundle activated: 05-extra.sb' ]]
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
    mkdir -p "$data/modules"
    : >"$data/config.conf"
    : >"$data/00-core.sb"
    : >"$data/modules/50-user.sb"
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
    [ -f "$data/modules-disabled/50-user.sb" ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["operation"] == "next-boot-disable"; assert d["name"] == "50-user.sb"; assert d["path"].endswith("/modules-disabled/50-user.sb")' "$output"
    [ "$status" -eq 0 ]

    run next_boot_enable json 50-user.sb
    [ "$status" -eq 0 ]
    [ -f "$data/modules/50-user.sb" ]
    [ ! -e "$data/modules-disabled/50-user.sb" ]
    run python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["operation"] == "next-boot-enable"; assert d["name"] == "50-user.sb"; assert d["path"].endswith("/modules/50-user.sb")' "$output"
    [ "$status" -eq 0 ]

    run next_boot_disable json 00-core.sb
    [ "$status" -ne 0 ]
    [[ $output == *"read-only in the next-boot composition"* ]]
    [ -f "$data/00-core.sb" ]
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

    restart_xfce_panel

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

@test "deactivate keeps the panel stopped until post-removal refresh completes" {
    load_sb_functions
    BUNDLES="$TEST_ROOT/bundles"
    RAMSTORE="$TEST_ROOT/ramstore"
    AUFS_BRANCH_MANIFEST="$TEST_ROOT/no-manifest"
    mkdir -p "$BUNDLES/test.sb" "$RAMSTORE"
    log="$TEST_ROOT/deactivate.log"
    rmdir_calls=0

    aufs_manifest_lock() { return 0; }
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

    deactivate test.sb

    [ "$XFCE_PANEL_RESTART" = true ]
    [ "$(cat "$log")" = $'capture\nstop\nmanifest-remove\nmount-del\numount' ]
    printf '%s\n' fix-system >>"$log"
    restore_xfce_panel
    trap - EXIT
    [ "$(cat "$log")" = $'capture\nstop\nmanifest-remove\nmount-del\numount\nfix-system\nrestore' ]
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
