# Sourced by the privileged installer after verifying the installed applications.
# APP and LEGACY identify the two Coder Desktop installation paths.

coder_client_running() {
    local pid executable
    while read -r pid; do
        [[ -n "$pid" ]] || continue
        executable=$(/bin/ps -p "$pid" -o comm= 2>/dev/null) || continue
        if [[ "$executable" == "$APP/Contents/MacOS/Coder Desktop" ||
              "$executable" == "$LEGACY/Contents/MacOS/Coder Desktop" ]]; then
            return 0
        fi
    done < <(/usr/bin/pgrep -f '/Contents/MacOS/Coder Desktop( |$)' || true)
    return 1
}

coder_daemon_is_owned() {
    local pid="$1" executable command
    executable=$(/bin/ps -p "$pid" -o comm= 2>/dev/null) || return 1
    command=$(/bin/ps -p "$pid" -o command= 2>/dev/null) || return 1
    case "$executable" in
        "$APP/Contents/Resources/mutagen-darwin-arm64"|"$APP/Contents/Resources/mutagen-darwin-amd64"|\
        "$LEGACY/Contents/Resources/mutagen-darwin-arm64"|"$LEGACY/Contents/Resources/mutagen-darwin-amd64")
            [[ "$command" == "$executable daemon run" ]]
            ;;
        *) return 1 ;;
    esac
}

coder_daemon_pids() {
    local pid
    while read -r pid; do
        [[ -n "$pid" ]] || continue
        if coder_daemon_is_owned "$pid"; then
            printf '%s\n' "$pid"
        fi
    done < <(/usr/bin/pgrep -f 'mutagen-darwin-(amd64|arm64) daemon run$' || true)
    return 0
}

signal_coder_daemon() {
    /bin/kill -TERM "$1" 2>/dev/null || true
}

wait_for_coder_shutdown() {
    local attempt pid pids
    # Sparkle requests the app to quit; allow its asynchronous VPN and file
    # sync termination handler time to complete before modifying the bundle.
    for attempt in {1..30}; do
        if ! coder_client_running; then break; fi
        sleep 1
    done
    if coder_client_running; then
        echo "Coder Desktop is still running. Quit it before installing." >&2
        return 1
    fi

    for attempt in {1..5}; do
        if coder_client_running; then
            echo "Coder Desktop restarted during the update." >&2
            return 1
        fi
        [[ -n "$(coder_daemon_pids)" ]] || return 0
        sleep 1
    done

    # Mutagen's daemon run command handles SIGTERM by shutting down its
    # managers and releasing the daemon lock. Never force-kill a process.
    pids=$(coder_daemon_pids)
    while read -r pid; do
        [[ -n "$pid" ]] || continue
        if coder_client_running; then
            echo "Coder Desktop restarted during the update." >&2
            return 1
        fi
        if coder_daemon_is_owned "$pid"; then
            signal_coder_daemon "$pid"
        fi
    done <<< "$pids"

    for attempt in {1..30}; do
        if ! coder_client_running && [[ -z "$(coder_daemon_pids)" ]]; then return 0; fi
        sleep 1
    done
    echo "Coder Desktop file synchronization did not stop. Try the update again." >&2
    return 1
}
