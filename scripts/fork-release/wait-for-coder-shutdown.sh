# Sourced by the privileged installer after verifying the installed applications.
# APP and LEGACY identify the two Coder Desktop installation paths.

coder_client_executable() {
    local pid executable
    pid="$1"
    executable=$(/bin/ps -p "$pid" -o comm= 2>/dev/null) || return 1
    if [[ "$executable" == "$APP/Contents/MacOS/Coder Desktop" ||
          "$executable" == "$LEGACY/Contents/MacOS/Coder Desktop" ]]; then
        printf '%s\n' "$executable"
        return 0
    fi
    return 1
}

coder_client_pids() {
    local pid
    while read -r pid; do
        [[ -n "$pid" ]] || continue
        if coder_client_executable "$pid" >/dev/null; then
            printf '%s\n' "$pid"
        fi
    done < <(/usr/bin/pgrep -f '/Contents/MacOS/Coder Desktop( |$)' || true)
    return 0
}

coder_client_running() {
    [[ -n "$(coder_client_pids)" ]]
}

request_coder_client_quit() {
    local pid="$1" executable uid bundle bundle_id script
    executable=$(coder_client_executable "$pid") || return 0
    uid=$(/bin/ps -p "$pid" -o uid= 2>/dev/null | /usr/bin/tr -d '[:space:]') || return 0
    [[ "$uid" =~ ^[0-9]+$ ]] || return 1
    bundle="${executable%/Contents/MacOS/Coder Desktop}"
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist") || return 1
    [[ "$bundle_id" == dev.ricalexm.coderdesktop || "$bundle_id" == com.coder.Coder-Desktop ]] || return 1
    script=$(/bin/cat "$(dirname "${BASH_SOURCE[0]}")/quit-coder-client.js") || return 1

    # Enter the exact running process's login bootstrap, including a background
    # Jump Desktop session, and drop installer privileges before requesting Quit.
    if /bin/launchctl bsexec "$pid" /usr/bin/sudo -n -H -u "#$uid" \
        /usr/bin/osascript -l JavaScript -e "$script" "$pid" "$executable" "$bundle_id"; then
        return 0
    fi
    # Some launchd versions reject bsexec from an installer. Retry using the
    # user's bootstrap, still addressing only the verified process identifier.
    coder_client_executable "$pid" >/dev/null || return 0
    /bin/launchctl asuser "$uid" /usr/bin/sudo -n -H -u "#$uid" \
        /usr/bin/osascript -l JavaScript -e "$script" "$pid" "$executable" "$bundle_id"
}

request_coder_clients_quit() {
    local pid
    while read -r pid; do
        [[ -n "$pid" ]] || continue
        if ! request_coder_client_quit "$pid"; then
            echo "Could not request a normal quit for Coder Desktop process $pid; waiting for it to exit." >&2
        fi
    done <<< "$(coder_client_pids)"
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
    # Sparkle quits the initiating app. Other login sessions can still have
    # Coder Desktop running, so request a normal quit for each verified process.
    request_coder_clients_quit
    # Allow the app's asynchronous VPN and file-sync termination handler time
    # to complete before modifying the bundle.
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
