setup() {
    ROOT=$(CDPATH= cd -- "$BATS_TEST_DIRNAME/.." && pwd)
    WORK=$(mktemp -d)
    BACKEND_CASE="$BATS_TEST_DIRNAME/squashfs_backend_case.py"
    SHUTDOWN="$ROOT/bin/minios-squashfs-shutdown-save"
}

teardown() {
    rm -rf "$WORK"
}

@test "common backend atomically publishes a running SquashFS session" {
    run python3 "$BACKEND_CASE" save
    [ "$status" -eq 0 ]
}

@test "SquashFS reset compatibility is published only for the boot that reset the RAM upper" {
    run python3 "$BACKEND_CASE" reset-metadata
    [ "$status" -eq 0 ]
}

@test "SquashFS saver stages in RAM but publishes only in the session directory" {
    run python3 "$BACKEND_CASE" ram-workspace
    [ "$status" -eq 0 ]
}

@test "SquashFS saver accepts LiveKit and Dracut tmpfs but rejects disk submounts" {
    run python3 "$BACKEND_CASE" ram-mount-covering
    [ "$status" -eq 0 ]
}

@test "SquashFS saver falls back to disk only for a private RAM space check" {
    run python3 "$BACKEND_CASE" ram-space-fallback
    [ "$status" -eq 0 ]
}

@test "SquashFS saver never retries after RAM output was created" {
    run python3 "$BACKEND_CASE" ram-no-retry-after-output
    [ "$status" -eq 0 ]
}

@test "common backend finalizes shutdown metadata with the same save" {
    run python3 "$BACKEND_CASE" finalize
    [ "$status" -eq 0 ]
}

@test "common backend rejects manual shutdown policy before capture" {
    run python3 "$BACKEND_CASE" manual-shutdown
    [ "$status" -eq 0 ]
}

@test "common backend rejects capture identity mismatch without rotation" {
    run python3 "$BACKEND_CASE" identity
    [ "$status" -eq 0 ]
}

@test "common backend aborts if the current generation changes during capture" {
    run python3 "$BACKEND_CASE" generation
    [ "$status" -eq 0 ]
}

@test "common backend aborts if the active store changes during capture" {
    run python3 "$BACKEND_CASE" store-changed
    [ "$status" -eq 0 ]
}

@test "published session data is never rolled back after metadata failure" {
    run python3 "$BACKEND_CASE" metadata
    [ "$status" -eq 0 ]
}

@test "SquashFS runtime authority rejects storage ownership fields" {
    run python3 "$BACKEND_CASE" runtime-state-dynblk-field
    [ "$status" -eq 0 ]
}

@test "SquashFS resolves nested live and RAM trees but selects only the active store identity" {
    run python3 "$BACKEND_CASE" selected-store
    [ "$status" -eq 0 ]
}

@test "SquashFS detects the store filesystem through escaped mount paths" {
    run python3 "$BACKEND_CASE" store-mount-escaping
    [ "$status" -eq 0 ]
}

@test "live capture validates source authority without replacing mounted module bytes" {
    run python3 "$BACKEND_CASE" mounted-attestation
    [ "$status" -eq 0 ]
}

shutdown_environment() {
    local policy=${1:-shutdown}
    BOOT_STATE="$WORK/boot-state"
    SESSIONS="$WORK/changes"
    MARKER="$WORK/shutdown-save-complete"
    CONSOLE="$WORK/console"
    SAVE_COMMAND="$WORK/minios-squashfs-save"
    CALLED="$WORK/called"
    mkdir -p "$SESSIONS" "$WORK/bin"
    cat >"$WORK/bin/sync" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod 755 "$WORK/bin/sync"
    TEST_PATH="$WORK/bin:$PATH"
    printf '%s\n' "boot_id=$(cat /proc/sys/kernel/random/boot_id)" \
        'boot_level=ok' 'mode=squashfs' 'session=1' 'writable=1' \
        "sessions_device=$(stat -c %d "$SESSIONS")" \
        "sessions_inode=$(stat -c %i "$SESSIONS")" >"$BOOT_STATE"
    chmod 600 "$BOOT_STATE"
    printf '%s\n' 'default=1' 'running=1' 'session_mode[1]=squashfs' \
        "session_policy[1]=$policy" >"$SESSIONS/session.conf"
    cat >"$SAVE_COMMAND" <<EOF
#!/bin/sh
echo "\$*" >"$CALLED"
echo '{"phase":"inventory","type":"phase"}'
echo '{"phase":"compress","type":"phase"}'
echo '{"phase":"verify","type":"phase"}'
echo '{"message":"saved","success":true}'
EOF
    chmod 755 "$SAVE_COMMAND"
}

@test "shutdown helper saves through Tools and publishes the initramfs marker" {
    shutdown_environment shutdown
    run env \
        PATH="$TEST_PATH" \
        MINIOS_SHUTDOWN_BOOT_STATE="$BOOT_STATE" \
        MINIOS_SHUTDOWN_SESSIONS_DIR="$SESSIONS" \
        MINIOS_SHUTDOWN_MARKER="$MARKER" \
        MINIOS_SHUTDOWN_SAVE_COMMAND="$SAVE_COMMAND" \
        MINIOS_SHUTDOWN_CONSOLE="$CONSOLE" \
        "$SHUTDOWN"
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLED")" = "1 --shutdown-finalize --json --progress" ]
    [ "$(cat "$MARKER")" = "session=1" ]
    grep -Fq 'Scanning session changes' "$CONSOLE"
    grep -Fq 'Compressing session' "$CONSOLE"
    grep -Fq 'Verifying session' "$CONSOLE"
    grep -Fq '[\033[0;32mOK' "$CONSOLE" || grep -Fq 'saved.' "$CONSOLE"
}

@test "shutdown rejects a different session store with matching policy" {
    shutdown_environment shutdown
    wrong_store="$WORK/decoy changes"
    mkdir -p "$wrong_store"
    cp "$SESSIONS/session.conf" "$wrong_store/session.conf"
    run env PATH="$TEST_PATH" MINIOS_SHUTDOWN_BOOT_STATE="$BOOT_STATE" \
        MINIOS_SHUTDOWN_SESSIONS_DIR="$wrong_store" \
        MINIOS_SHUTDOWN_MARKER="$MARKER" MINIOS_SHUTDOWN_SAVE_COMMAND="$SAVE_COMMAND" \
        MINIOS_SHUTDOWN_CONSOLE="$CONSOLE" "$SHUTDOWN"
    [ "$status" -ne 0 ]
    [ ! -e "$CALLED" ]
    [ ! -e "$MARKER" ]
    grep -Fq 'Selected persistence storage changed or is unavailable' "$CONSOLE"
}

@test "shutdown helper surfaces backend failure details" {
    shutdown_environment shutdown
    cat >"$SAVE_COMMAND" <<EOF
#!/bin/sh
echo '{"phase":"inventory","type":"phase"}'
echo '{"message":"directory identity changed during inventory","success":false}'
exit 1
EOF
    chmod 755 "$SAVE_COMMAND"
    run env PATH="$TEST_PATH" MINIOS_SHUTDOWN_BOOT_STATE="$BOOT_STATE" \
        MINIOS_SHUTDOWN_SESSIONS_DIR="$SESSIONS" \
        MINIOS_SHUTDOWN_MARKER="$MARKER" \
        MINIOS_SHUTDOWN_SAVE_COMMAND="$SAVE_COMMAND" \
        MINIOS_SHUTDOWN_CONSOLE="$CONSOLE" "$SHUTDOWN"
    [ "$status" -ne 0 ]
    grep -Fq 'directory identity changed during inventory' "$CONSOLE"
    [ ! -e "$MARKER" ]
}

@test "manual SquashFS policy skips shutdown save" {
    shutdown_environment manual
    run env PATH="$TEST_PATH" MINIOS_SHUTDOWN_BOOT_STATE="$BOOT_STATE" \
        MINIOS_SHUTDOWN_SESSIONS_DIR="$SESSIONS" \
        MINIOS_SHUTDOWN_MARKER="$MARKER" \
        MINIOS_SHUTDOWN_SAVE_COMMAND="$SAVE_COMMAND" \
        MINIOS_SHUTDOWN_CONSOLE="$CONSOLE" "$SHUTDOWN"
    [ "$status" -eq 0 ]
    [ ! -e "$CALLED" ]
    [ ! -e "$MARKER" ]
}

@test "RAM-staged SquashFS skips shutdown saving when the coordinator is unavailable" {
    shutdown_environment shutdown
    printf 'mode=trim\nsession=1\n' >"$WORK/ram-origin"
    run env PATH="$TEST_PATH" MINIOS_SHUTDOWN_BOOT_STATE="$BOOT_STATE" \
        MINIOS_SHUTDOWN_SESSIONS_DIR="$SESSIONS" \
        MINIOS_SHUTDOWN_MARKER="$MARKER" \
        MINIOS_SHUTDOWN_SAVE_COMMAND="$SAVE_COMMAND" \
        MINIOS_SHUTDOWN_SESSION_COMMAND="$WORK/missing-coordinator" \
        MINIOS_SHUTDOWN_CONSOLE="$CONSOLE" "$SHUTDOWN"
    [ "$status" -eq 0 ]
    [ ! -e "$CALLED" ]
    [ ! -e "$MARKER" ]
}

@test "RAM SquashFS shutdown saves through the origin-store coordinator" {
    shutdown_environment shutdown
    printf 'mode=trim\nsession=1\n' >"$WORK/ram-origin"
    run env PATH="$TEST_PATH" MINIOS_SHUTDOWN_BOOT_STATE="$BOOT_STATE" \
        MINIOS_SHUTDOWN_SESSIONS_DIR="$SESSIONS" MINIOS_SHUTDOWN_MARKER="$MARKER" \
        MINIOS_SHUTDOWN_SESSION_COMMAND="$SAVE_COMMAND" \
        MINIOS_SHUTDOWN_CONSOLE="$CONSOLE" "$SHUTDOWN"
    [ "$status" -eq 0 ]
    [ "$(cat "$CALLED")" = 'save 1 --shutdown-finalize --json --progress' ]
    [ -f "$MARKER" ]
}

@test "an unavailable RAM origin is never reported as a successful shutdown save" {
    shutdown_environment shutdown
    printf 'mode=trim\nsession=1\n' >"$WORK/ram-origin"
    printf '%s\n' '#!/bin/sh' "echo '{\"success\":true,\"message\":\"not saved\",\"capture\":{\"skipped\":true}}'" >"$SAVE_COMMAND"
    run env PATH="$TEST_PATH" MINIOS_SHUTDOWN_BOOT_STATE="$BOOT_STATE" \
        MINIOS_SHUTDOWN_SESSIONS_DIR="$SESSIONS" MINIOS_SHUTDOWN_MARKER="$MARKER" \
        MINIOS_SHUTDOWN_SESSION_COMMAND="$SAVE_COMMAND" \
        MINIOS_SHUTDOWN_CONSOLE="$CONSOLE" "$SHUTDOWN"
    [ "$status" -eq 0 ]
    [ ! -e "$MARKER" ]
    grep -Fq 'not saved' "$CONSOLE"
}

@test "Tools provides the core shutdown helper without package-owned systemd lifecycle" {
    [ -x "$SHUTDOWN" ]
    [ ! -e "$ROOT/share/systemd/minios-squashfs-shutdown-save.service" ]
    ! grep -Fq 'dh_installsystemd' "$ROOT/debian/rules"
}
