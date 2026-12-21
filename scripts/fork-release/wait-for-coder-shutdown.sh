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

# Let launchd start the quit request with the GUI session's own credentials.
# PackageKit does not reliably permit sudo to switch credentials inside this
# session. Only a temporary, root-owned job with fixed arguments is loaded.
request_quit_in_gui_session() (
    local uid="$1" pid="$2" executable="$3" bundle_id="$4" script="$5"
    local directory plist label service loaded=false argument attempt
    directory=$(/usr/bin/mktemp -d /private/tmp/coder-installer-quit.XXXXXXXX) || return 1
    plist="$directory/quit.plist"
    label="dev.ricalexm.coderdesktop.${directory##*/}"
    service="gui/$uid/$label"
    trap 'if [[ "$loaded" == true ]]; then /bin/launchctl bootout "$service" >/dev/null 2>&1 || true; fi; /bin/rm -f "$plist"; /bin/rmdir "$directory"' EXIT
    /bin/chmod 755 "$directory" || return 1
    /usr/bin/plutil -create xml1 "$plist" || return 1
    /usr/bin/plutil -insert Label -string "$label" "$plist" || return 1
    /usr/bin/plutil -insert ProgramArguments -array "$plist" || return 1
    for argument in /usr/bin/osascript -l JavaScript -e "$script" "$pid" "$executable" "$bundle_id"; do
        /usr/bin/plutil -insert ProgramArguments -string "$argument" -append "$plist" || return 1
    done
    /usr/bin/plutil -insert RunAtLoad -bool true "$plist" || return 1
    /bin/chmod 644 "$plist" || return 1
    /bin/launchctl bootstrap "gui/$uid" "$plist" || return 1
    loaded=true
    for attempt in {1..30}; do
        if ! coder_client_executable "$pid" >/dev/null; then return 0; fi
        sleep 1
    done
    return 1
)

request_coder_client_quit() {
    local pid="$1" executable uid bundle bundle_id script
    executable=$(coder_client_executable "$pid") || return 0
    uid=$(/bin/ps -p "$pid" -o uid= 2>/dev/null | /usr/bin/tr -d '[:space:]') || return 0
    [[ "$uid" =~ ^[0-9]+$ && "$uid" != 0 ]] || return 1
    bundle="${executable%/Contents/MacOS/Coder Desktop}"
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist") || return 1
    [[ "$bundle_id" == dev.ricalexm.coderdesktop || "$bundle_id" == com.coder.Coder-Desktop ]] || return 1
    script=$(/bin/cat "$(dirname "${BASH_SOURCE[0]}")/quit-coder-client.js") || return 1

    if request_quit_in_gui_session "$uid" "$pid" "$executable" "$bundle_id" "$script"; then
        return 0
    fi
    # Fall back to the exact process's login bootstrap. The installer is
    # already privileged, and no credential switching through sudo is needed.
    coder_client_executable "$pid" >/dev/null || return 0
    if /bin/launchctl bsexec "$pid" /usr/bin/osascript -l JavaScript -e "$script" "$pid" "$executable" "$bundle_id"; then
        return 0
    fi
    coder_client_executable "$pid" >/dev/null || return 0
    /bin/launchctl asuser "$uid" /usr/bin/osascript -l JavaScript -e "$script" "$pid" "$executable" "$bundle_id"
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
