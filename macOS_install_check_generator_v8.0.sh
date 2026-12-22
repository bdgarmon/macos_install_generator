#!/bin/bash
# macOS Install Check Generator v8.0
# Run on a macOS reference build. Generates four scripts for UEM:
# install_check, preinstall, postinstall and uninstall.
#
# Install check contract: exit 0 = install; any other exit = item is treated
# as installed. Lines tagged REVIEW need a person to look at the device.

export LC_ALL=C
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
read_plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null; }
valid_version() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)*$ ]]; }
team_id() {
    /usr/bin/codesign -dv "$1" 2>&1 |
        /usr/bin/awk -F= '/^TeamIdentifier=/ && $2 != "not set" {print $2; exit}'
}

usage() {
    cat <<'USAGE'
Usage: macOS_install_check_generator_v8.0.sh [options]
With no --app or --package-only, it prompts as v7.1 did.

  --app PATH          Installed application (suite anchor), under /Applications
  --suite-app PATH    Another required suite application (repeatable)
  --output-dir DIR    Folder for the generated check
  --package FILE      Deployment package; its SHA-256 is recorded in the check
  --require-build     Also require CFBundleVersion when the versions are equal
  --quit-running      Let preinstall/uninstall quit a running app (default: stop)
  --force             Replace existing output files
  --ui                Preinstall asks the user to close the app (3 deferrals,
                      5 minute countdown); postinstall says when it is done
  --suite             With a Microsoft app: anchor Word, require Excel,
                      PowerPoint and Outlook

Also removed by uninstall, app mode only (each repeatable):
  --remove-path PATH      File or folder outside the app
  --launchd-label LABEL   Unload it and delete its LaunchDaemon/LaunchAgent plist
  --stop-process NAME     Helper process to stop, by exact name
  --forget-receipt ID     Additional installer receipt

Package-only / add-on mode (no .app in /Applications):
  --package-only      --name NAME --receipt ID --version X.Y
                      [--anchor-path PATH] [--process NAME] [--identifier ID]
  -h, --help          Show this help
USAGE
}

# Emit explicitly double-quoted shell literals, including unusual file names.
shell_quote() {
    local s="$1"
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//\$/\\\$}
    s=${s//\`/\\\`}
    printf '"%s"' "$s"
}

emit_array() {
    local name="$1" item
    shift
    printf '%s=(\n' "$name"
    for item in "$@"; do printf '    %s\n' "$(shell_quote "$item")"; done
    printf ')\n'
}

choose_app() {
    /usr/bin/osascript - "$1" <<'APPLESCRIPT'
on run argv
    try
        return POSIX path of (choose file with prompt (item 1 of argv) default location POSIX file "/Applications" of type {"com.apple.application-bundle"})
    on error number -128
        return ""
    end try
end run
APPLESCRIPT
}

# Read and validate one reference application. Sets R_ID, R_KEY, R_VERSION,
# R_EXECUTABLE and R_TEAM.
inspect_app() {
    local app="$1" plist="$1/Contents/Info.plist"
    # A path outside /Applications (for example in a home folder) would not
    # exist on other devices.
    [[ "$app" == /Applications/* && "$app" != *"/../"* ]] || die "Application must be under /Applications: $app"
    [[ -f "$plist" ]] || die "Not a valid .app bundle: $app"
    R_ID=$(read_plist CFBundleIdentifier "$plist")
    [[ -n "$R_ID" ]] || die "Unable to detect bundle identifier: $app"
    R_KEY="CFBundleShortVersionString"
    R_VERSION=$(read_plist "$R_KEY" "$plist")
    if [[ -z "$R_VERSION" ]]; then
        R_KEY="CFBundleVersion"
        R_VERSION=$(read_plist "$R_KEY" "$plist")
    fi
    valid_version "$R_VERSION" || die "Unsupported or missing version '$R_VERSION' in $app. Expected dot-separated numbers."
    R_EXECUTABLE=$(read_plist CFBundleExecutable "$plist")
    [[ -n "$R_EXECUTABLE" && "$R_EXECUTABLE" != */* && -x "$app/Contents/MacOS/$R_EXECUTABLE" ]] ||
        die "Main executable missing or not executable: $app"
    R_TEAM=$(team_id "$app")
}

# Inspect the installed application's main executable, not the installer.
# Avoid invoking the lipo developer-tools shim on a Mac without tools.
detect_architectures() {
    local binary="$1" raw="" token="" result=""
    [[ -f "$binary" ]] || { printf 'unknown'; return; }
    if /usr/bin/xcode-select -p >/dev/null 2>&1; then
        raw=$(/usr/bin/lipo -archs "$binary" 2>/dev/null) || raw=""
    fi
    if [[ -z "$raw" ]]; then
        raw=$(/usr/bin/file -b "$binary" 2>/dev/null) || raw=""
        [[ "$raw" == *Mach-O* ]] || { printf 'unknown'; return; }
        raw=$(printf '%s\n' "$raw" | /usr/bin/awk '{
            gsub(/[^A-Za-z0-9_]/, " ");
            for (i=1; i<=NF; i++)
                if ($i ~ /^(arm64|arm64e|x86_64|x86_64h|i386)$/) print $i
        }')
    fi
    for token in $raw; do
        case "$token" in
            arm64|arm64e|x86_64|x86_64h|i386)
                case " $result " in *" $token "*) ;; *) result="${result:+$result }$token";; esac ;;
            *) printf 'unknown'; return ;;
        esac
    done
    printf '%s' "${result:-unknown}"
}

# Header and helpers shared by preinstall, postinstall and uninstall.
emit_common() {
    printf '#!/bin/bash\n# Generated by macOS Install Check Generator v8.0 (%s)\n' "$1"
    printf '# Generated (UTC): %s\n' "$(/bin/date -u '+%m-%d-%Y %H:%M')"
    printf '# Package SHA-256: %s\n\n' "$PACKAGE_SHA"
    printf 'script_name=%s\n' "$(shell_quote "$1")"
    printf 'target_build=%s\n' "$(shell_quote "$BUILD")"
    printf 'receipt_id=%s\n' "$(shell_quote "$PKG_ID")"
    printf 'supported_architectures=%s\n' "$(shell_quote "$APP_ARCH")"
    printf 'quit_running=%s\n' "$QUIT_RUNNING"
    printf 'ui_prompts=%s\n' "$UI"
    printf 'app_name=%s\n' "$(shell_quote "$APP_NAME")"
    printf 'state_dir=%s\n' "$(shell_quote "/Library/Application Support/InstallCheckGenerator/$NORMALIZED_NAME")"
    emit_array apps "$APP_PATH" "${SUITE_PATHS[@]}"
    emit_array ids "$BUNDLE_ID" "${SUITE_IDS[@]}"
    emit_array keys "$VERSION_KEY" "${SUITE_KEYS[@]}"
    emit_array versions "$VERSION" "${SUITE_VERSIONS[@]}"
    emit_array executables "$EXECUTABLE" "${SUITE_EXECUTABLES[@]}"
    emit_array teams "$TEAM" "${SUITE_TEAMS[@]}"
    emit_helpers
}

emit_helpers() {
    cat <<'COMMON'

export LC_ALL=C
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

log() { printf '%s [%s] %s: %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S %z')" "$script_name" "${ids[0]}" "$*"; }
fail() { log "FAILED: $*"; exit 1; }
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$2/Contents/Info.plist" 2>/dev/null; }
team_of() { /usr/bin/codesign -dv "$1" 2>&1 | /usr/bin/awk -F= '/^TeamIdentifier=/ {print $2; exit}'; }

# Return 0 equal, 1 installed is lower, 3 installed is higher, 2 invalid.
compare_versions() {
    local installed="$1" target="$2" i a b
    local -a left right
    [[ "$installed" =~ ^[0-9]+(\.[0-9]+)*$ && "$target" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 2
    IFS=. read -r -a left <<< "$installed"
    IFS=. read -r -a right <<< "$target"
    for ((i=0; i<${#left[@]} || i<${#right[@]}; i++)); do
        a="${left[i]:-0}"
        b="${right[i]:-0}"
        while [[ ${#a} -gt 1 && "$a" == 0* ]]; do a="${a#0}"; done
        while [[ ${#b} -gt 1 && "$b" == 0* ]]; do b="${b#0}"; done
        if [[ ${#a} -gt ${#b} ]]; then return 3; fi
        if [[ ${#a} -lt ${#b} ]]; then return 1; fi
        if [[ "$a" > "$b" ]]; then return 3; fi
        if [[ "$a" < "$b" ]]; then return 1; fi
    done
    return 0
}

# Process IDs for a bundle path, or for an exact process name.
running_pids() {
    local list
    list=$(/bin/ps -axww -o pid=,comm=) || return 1
    printf '%s\n' "$list" | TARGET="$1" /usr/bin/awk '{
        pid=$1; sub(/^ *[0-9]+ +/, "")
        if (index(ENVIRON["TARGET"], "/") == 1) {
            if (index($0, ENVIRON["TARGET"] "/Contents/") == 1) print pid
        } else {
            sub(/.*\//, "")
            if ($0 == ENVIRON["TARGET"]) print pid
        }
    }'
}

# Fail while the app is in use, unless quitting it was chosen at generation.
require_stopped() {
    local app="$1" pids i
    pids=$(running_pids "$app") || fail "cannot list processes; nothing was changed"
    [[ -n "$pids" ]] || return 0
    [[ "$quit_running" == 1 ]] || fail "application is running: $app. Nothing was changed; retry after it is closed."
    log "Quitting: $app"
    /bin/kill -TERM $pids 2>/dev/null
    for ((i=0; i<30; i++)); do
        pids=$(running_pids "$app") || fail "cannot list processes"
        [[ -n "$pids" ]] || return 0
        /bin/sleep 1
    done
    fail "application did not quit: $app"
}

# ---- user interaction (preinstall and postinstall) ----
console_user() { /usr/bin/stat -f %Su /dev/console 2>/dev/null; }
as_user() {
    local user
    user=$(console_user)
    /bin/launchctl asuser "$(/usr/bin/id -u "$user")" /usr/bin/sudo -u "$user" "$@"
}
has_user() { case "$(console_user)" in ""|root|loginwindow|_mbsetupuser) return 1 ;; esac; }

# dialog MESSAGE SECONDS BUTTON... ; prints the button, or Timeout.
# Text is passed as arguments, never built into the AppleScript source.
dialog() {
    as_user /usr/bin/osascript - "$app_name Update" "$@" <<'AS'
on run argv
    set theButtons to items 4 thru -1 of argv
    set r to display dialog (item 2 of argv) with title (item 1 of argv) buttons theButtons default button (item -1 of argv) giving up after ((item 3 of argv) as integer)
    if gave up of r then return "Timeout"
    return button returned of r
end run
AS
}

kill_pids() {
    local signal="$1" target="$2" pids
    pids=$(running_pids "$target") || fail "cannot list processes"
    [[ -z "$pids" ]] || /bin/kill "-$signal" $pids 2>/dev/null
}

# Ask the user to close the app. Exit 1 on deferral so the install is aborted
# and retried later.
ui_close() {
    local target="$1" pids used=0 left choice i
    pids=$(running_pids "$target") || fail "cannot list processes; nothing was changed"
    # Nothing to close, so a later update starts with all its deferrals again.
    [[ -n "$pids" ]] || { /bin/rm -f "$state_dir/deferrals"; return 0; }
    /bin/mkdir -p "$state_dir" || fail "cannot create $state_dir"
    /usr/bin/touch "$state_dir/reopen"
    if has_user; then
        used=$(/bin/cat "$state_dir/deferrals" 2>/dev/null)
        [[ "$used" =~ ^[0-9]$ ]] || used=0
        left=$((3 - used))
        if [[ $left -gt 0 ]]; then
            choice=$(dialog "$app_name must close to complete the update. Remaining deferrals: $left" 600 "Defer" "Close Now") ||
                fail "could not show the dialog; nothing was changed"
            if [[ "$choice" != "Close Now" ]]; then
                echo $((used + 1)) > "$state_dir/deferrals"
                /bin/rm -f "$state_dir/reopen"
                fail "deferred by user ($choice); will retry"
            fi
        fi
        log "Asking the application to close"
        kill_pids TERM "$target"
        for ((i=0; i<10; i++)); do
            [[ -n "$(running_pids "$target")" ]] || break
            /bin/sleep 1
        done
        if [[ -n "$(running_pids "$target")" ]]; then
            dialog "$app_name will close automatically in 5 minutes. Save your work now." 300 "Close Now" >/dev/null ||
                /bin/sleep 300
        fi
    else
        fail "application is running and nobody is at the console; will retry"
    fi
    kill_pids TERM "$target"
    /bin/sleep 3
    kill_pids KILL "$target"
    /bin/sleep 1
    pids=$(running_pids "$target") || fail "cannot list processes"
    [[ -z "$pids" ]] || fail "application did not close: $target"
    /bin/rm -f "$state_dir/deferrals"
}

notify_done() {
    [[ "$ui_prompts" == 1 && -f "$state_dir/reopen" ]] || return 0
    has_user && dialog "$app_name has finished installing. You may reopen it." 60 "OK" >/dev/null
    /bin/rm -f "$state_dir/reopen"
}
COMMON
}

emit_preinstall() {
    emit_common preinstall
    cat <<'PRE'

device_arch=$(/usr/bin/uname -m 2>/dev/null)
[[ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null)" == 1 ]] && device_arch="arm64"
if [[ "$device_arch" == x86_64 && "$supported_architectures" =~ ^(arm64|arm64e)(\ (arm64|arm64e))*$ ]]; then
    fail "Apple silicon-only application on an Intel Mac"
fi

# Refuse a downgrade before quitting anything.
for ((i=0; i<${#apps[@]}; i++)); do
    [[ -d "${apps[i]}" && "$(read_key CFBundleIdentifier "${apps[i]}")" == "${ids[i]}" ]] || continue
    version=$(read_key "${keys[i]}" "${apps[i]}")
    compare_versions "$version" "${versions[i]}"
    case $? in
        3) fail "installed version $version is newer than ${versions[i]}: ${apps[i]}" ;;
        2) log "REVIEW: cannot compare version '${version:-NOT DETECTED}': ${apps[i]}" ;;
    esac
done
for app in "${apps[@]}"; do
    [[ -d "$app" ]] || continue
    if [[ "$ui_prompts" == 1 ]]; then ui_close "$app"; else require_stopped "$app"; fi
done
log "OK: ready to install"
exit 0
PRE
}

emit_postinstall() {
    emit_common postinstall
    cat <<'POST'

for ((i=0; i<${#apps[@]}; i++)); do
    app="${apps[i]}"
    [[ -d "$app" ]] || fail "application missing: $app"
    [[ "$(read_key CFBundleIdentifier "$app")" == "${ids[i]}" ]] || fail "wrong bundle identifier: $app"
    version=$(read_key "${keys[i]}" "$app")
    compare_versions "$version" "${versions[i]}"
    case $? in
        1) fail "version $version is below ${versions[i]}: $app" ;;
        2) fail "unreadable version '${version:-NOT DETECTED}': $app" ;;
    esac
    [[ -x "$app/Contents/MacOS/${executables[i]}" ]] || fail "main executable missing: $app"
    if [[ -n "${teams[i]}" ]]; then
        /usr/bin/codesign --verify --deep --strict "$app" || fail "code signature verification failed: $app"
        [[ "$(team_of "$app")" == "${teams[i]}" ]] || fail "signer Team ID differs: $app"
    fi
done
if [[ -n "$target_build" ]]; then
    build=$(read_key CFBundleVersion "${apps[0]}")
    compare_versions "$build" "$target_build"
    case $? in 1|2) fail "build '${build:-NOT DETECTED}' does not meet $target_build" ;; esac
fi
log "OK: installation verified"
notify_done
exit 0
POST
}

# Files the receipt lists outside the app bundles. Reported, never removed.
list_leftovers() {
    local location file path app inside count=0
    [[ -n "$PKG_ID" ]] || { echo "# No installer receipt was detected."; return; }
    location=$(/usr/sbin/pkgutil --pkg-info "$PKG_ID" 2>/dev/null | /usr/bin/awk -F': ' '/^location:/ {print $2; exit}')
    location="${location#/}"
    location="${location%/}"
    while IFS= read -r file; do
        path="/${location:+$location/}$file"
        inside=0
        for app in "$APP_PATH" "${SUITE_PATHS[@]}"; do [[ "$path" == "$app"/* ]] && inside=1; done
        [[ "$inside" == 0 ]] || continue
        count=$((count+1))
        [[ $count -gt 40 ]] || printf '#   %s\n' "$path"
    done < <(/usr/sbin/pkgutil --only-files --files "$PKG_ID" 2>/dev/null)
    printf '# Total outside the app bundles: %s (first 40 shown). Other receipts were not examined.\n' "$count"
}

emit_uninstall() {
    emit_common uninstall
    printf '\n# NOT REMOVED. Review these files from receipt %s:\n' "${PKG_ID:-none}"
    list_leftovers
    echo
    emit_array extra_paths "${EXTRA_PATHS[@]}"
    emit_array extra_labels "${EXTRA_LABELS[@]}"
    emit_array extra_processes "${EXTRA_PROCESSES[@]}"
    emit_array extra_receipts "${EXTRA_RECEIPTS[@]}"
    declare -f safe_anchor
    cat <<'UNINSTALL'

# Removes the application bundles, the listed components and receipts. User data is
# kept. Preview with: sudo DRY_RUN=1 bash <this script>
dry_run="${DRY_RUN:-0}"

# Check every target before removing any of them.
for ((i=0; i<${#apps[@]}; i++)); do
    app="${apps[i]}"
    [[ "$app" == /Applications/*.app && "$app" != *"/../"* ]] || fail "unexpected path: $app"
    [[ -e "$app" || -L "$app" ]] || continue
    [[ -d "$app" && ! -L "$app" ]] || fail "not a real application folder: $app"
    [[ "$(read_key CFBundleIdentifier "$app")" == "${ids[i]}" ]] || fail "wrong bundle identifier, not removing: $app"
    [[ -z "${teams[i]}" || "$(team_of "$app")" == "${teams[i]}" ]] || fail "signer Team ID differs, not removing: $app"
done
for path in "${extra_paths[@]}"; do
    safe_anchor "$path" || fail "unsafe path: $path"
    [[ ! -L "$path" ]] || fail "path is a link, not removing: $path"
done

if [[ "$dry_run" != 0 ]]; then
    for app in "${apps[@]}"; do
        [[ -d "$app" ]] || continue
        log "DRY RUN: would remove $app"
        [[ -z "$(running_pids "$app")" ]] || log "DRY RUN: it is currently running"
    done
    [[ -z "$receipt_id" ]] || log "DRY RUN: would forget receipt $receipt_id"
    for label in "${extra_labels[@]}"; do log "DRY RUN: would unload and delete launchd job $label"; done
    for name in "${extra_processes[@]}"; do log "DRY RUN: would stop process $name"; done
    for path in "${extra_paths[@]}"; do [[ ! -e "$path" ]] || log "DRY RUN: would remove $path"; done
    for receipt in "${extra_receipts[@]}"; do log "DRY RUN: would forget receipt $receipt"; done
    exit 0
fi

for app in "${apps[@]}"; do
    [[ -d "$app" ]] && require_stopped "$app"
done
# Unload jobs first so launchd does not restart what is stopped next.
for label in "${extra_labels[@]}"; do
    if [[ -f "/Library/LaunchDaemons/$label.plist" ]]; then
        /bin/launchctl bootout "system/$label" 2>/dev/null
        /bin/rm -f -- "/Library/LaunchDaemons/$label.plist" || fail "could not remove daemon $label"
    fi
    if [[ -f "/Library/LaunchAgents/$label.plist" ]]; then
        has_user && /bin/launchctl bootout "gui/$(/usr/bin/id -u "$(console_user)")/$label" 2>/dev/null
        /bin/rm -f -- "/Library/LaunchAgents/$label.plist" || fail "could not remove agent $label"
    fi
done
for name in "${extra_processes[@]}"; do
    kill_pids TERM "$name"
    /bin/sleep 2
    kill_pids KILL "$name"
done
for app in "${apps[@]}"; do
    [[ -d "$app" ]] || continue
    log "Removing: $app"
    /bin/rm -rf -- "$app"
    [[ ! -e "$app" ]] || fail "could not remove: $app"
done
for path in "${extra_paths[@]}"; do
    [[ -e "$path" ]] || continue
    log "Removing: $path"
    /bin/rm -rf -- "$path"
    [[ ! -e "$path" ]] || fail "could not remove: $path"
done
for receipt in "${extra_receipts[@]}"; do
    /usr/sbin/pkgutil --pkg-info "$receipt" >/dev/null 2>&1 || continue
    /usr/sbin/pkgutil --forget "$receipt" || fail "could not forget receipt $receipt"
done
if [[ -n "$receipt_id" ]] && /usr/sbin/pkgutil --pkg-info "$receipt_id" >/dev/null 2>&1; then
    /usr/sbin/pkgutil --forget "$receipt_id" || fail "could not forget receipt $receipt_id"
fi
log "OK: uninstalled"
exit 0
UNINSTALL
}


# ---- package-only / add-on mode ----
emit_pkg_vars() {
    printf '#!/bin/bash\n# Generated by macOS Install Check Generator v8.0 (%s, package-only)\n' "$1"
    printf '# Generated (UTC): %s\n' "$(/bin/date -u '+%m-%d-%Y %H:%M')"
    printf '# Package SHA-256: %s\n\n' "$PACKAGE_SHA"
    printf 'script_name=%s\n' "$(shell_quote "$1")"
    printf 'target_version=%s\n' "$(shell_quote "$VERSION")"
    printf 'receipt_id=%s\n' "$(shell_quote "$PKG_ID")"
    printf 'anchor_path=%s\n' "$(shell_quote "$ANCHOR_PATH")"
    printf 'process_name=%s\n' "$(shell_quote "$PROCESS_NAME")"
    printf 'quit_running=%s\n' "$QUIT_RUNNING"
    printf 'ui_prompts=%s\n' "$UI"
    printf 'app_name=%s\n' "$(shell_quote "$APP_NAME")"
    printf 'state_dir=%s\n' "$(shell_quote "/Library/Application Support/InstallCheckGenerator/$NORMALIZED_NAME")"
    emit_array ids "$BUNDLE_ID"
    emit_helpers
    cat <<'PKGCOMMON'
receipt_version() { /usr/sbin/pkgutil --pkg-info "$receipt_id" 2>/dev/null | /usr/bin/awk '/^version:/ {print $2; exit}'; }
PKGCOMMON
}

emit_pkg_install_check() {
    emit_pkg_vars install_check
    cat <<'CHECK'

install() { log "Decision: INSTALL ($*)"; exit 0; }
skip() { log "Decision: SKIP ($*)"; exit 1; }
installed=$(receipt_version)
[[ -n "$installed" ]] || install "receipt or receipt version missing: $receipt_id"
log "Installed receipt version: $installed; target: $target_version"
compare_versions "$installed" "$target_version"
case $? in
    1) install "receipt version below target" ;;
    3) [[ -z "$anchor_path" || -e "$anchor_path" ]] ||
           log "REVIEW: anchor path missing, but installed version is newer. Not reinstalling."
       skip "newer version installed" ;;
    2) log "REVIEW: cannot compare receipt version '$installed'; not overwriting it."
       skip "unrecognized version format" ;;
esac
[[ -z "$anchor_path" || -e "$anchor_path" ]] || install "anchor path missing: $anchor_path"
skip "version meets target"
CHECK
}

emit_pkg_preinstall() {
    emit_pkg_vars preinstall
    cat <<'PRE'

compare_versions "$(receipt_version)" "$target_version"
[[ $? != 3 ]] || fail "installed version is newer than $target_version"
if [[ -n "$process_name" ]]; then
    if [[ "$ui_prompts" == 1 ]]; then ui_close "$process_name"; else require_stopped "$process_name"; fi
fi
log "OK: ready to install"
exit 0
PRE
}

emit_pkg_postinstall() {
    emit_pkg_vars postinstall
    cat <<'POST'

installed=$(receipt_version)
[[ -n "$installed" ]] || fail "receipt missing: $receipt_id"
compare_versions "$installed" "$target_version"
case $? in 1|2) fail "receipt version $installed does not meet $target_version" ;; esac
[[ -z "$anchor_path" || -e "$anchor_path" ]] || fail "anchor path missing: $anchor_path"
log "OK: installation verified"
notify_done
exit 0
POST
}

# Paths that uninstall may delete: inside an application or vendor folder,
# never a top-level or system folder.
safe_anchor() {
    [[ "$1" != *"/../"* && "$1" != */.. && "$1" != */ && "$1" != *//* && "$1" != */./* && "$1" != */. ]] || return 1
    case "$1" in
        /Library/Apple/*|/Library/Keychains/*|/Library/Preferences/*|/Library/Security/*) return 1 ;;
        /Applications/?*|/Library/?*/?*|/usr/local/?*/?*) return 0 ;;
    esac
    return 1
}

emit_pkg_uninstall() {
    emit_pkg_vars uninstall
    printf '\n# NOT REMOVED (other than the anchor path). Review files from receipt %s:\n' "$PKG_ID"
    list_leftovers
    cat <<'UNINSTALL'

dry_run="${DRY_RUN:-0}"
if [[ "$dry_run" != 0 ]]; then
    [[ -z "$anchor_path" || ! -e "$anchor_path" ]] || log "DRY RUN: would remove $anchor_path"
    log "DRY RUN: would forget receipt $receipt_id"
    exit 0
fi
[[ -z "$process_name" ]] || require_stopped "$process_name"
if [[ -n "$anchor_path" && -e "$anchor_path" ]]; then
    [[ ! -L "$anchor_path" ]] || fail "anchor path is a link, not removing: $anchor_path"
    log "Removing: $anchor_path"
    /bin/rm -rf -- "$anchor_path"
    [[ ! -e "$anchor_path" ]] || fail "could not remove: $anchor_path"
fi
if /usr/sbin/pkgutil --pkg-info "$receipt_id" >/dev/null 2>&1; then
    /usr/sbin/pkgutil --forget "$receipt_id" || fail "could not forget receipt $receipt_id"
fi
log "OK: uninstalled"
exit 0
UNINSTALL
}

run_package_mode() {
    [[ -n "$APP_NAME" ]] || die "Display name is required."
    [[ "$PKG_ID" =~ ^[A-Za-z0-9._-]+$ ]] || die "A receipt ID is required (letters, digits, dot, dash, underscore)."
    valid_version "$VERSION" || die "Target version must be dot-separated numbers."
    [[ -z "$ANCHOR_PATH" ]] || safe_anchor "$ANCHOR_PATH" ||
        die "Anchor path must be inside /Applications, /Library/<folder>/ or /usr/local/<folder>/: $ANCHOR_PATH"
    [[ -n "$BUNDLE_ID" ]] || BUNDLE_ID="$PKG_ID"
    [[ -n "$PROCESS_NAME" ]] || UI=0
    APP_PATH="" SUITE_PATHS=()
    hash_package
    printf '\nDisplay name : %s\nReceipt ID   : %s\nVersion      : %s\nAnchor path  : %s\nProcess      : %s\n' \
        "$APP_NAME" "$PKG_ID" "$VERSION" "${ANCHOR_PATH:-NONE}" "${PROCESS_NAME:-NONE}"
    prepare_output
    emit_pkg_install_check > "$TEMP_FILE" || die "Unable to write install check script."
    /bin/bash -n "$TEMP_FILE" || die "Generated script failed syntax validation."
    OUTPUT=$(/bin/bash "$TEMP_FILE" 2>&1)
    [[ $? == 1 && "$OUTPUT" == *"Decision: SKIP"* ]] ||
        die "Self-test failed: this Mac should SKIP. Check the receipt ID, version and anchor path. $OUTPUT"
    TEST_FILE=$(/usr/bin/mktemp "${SAVE_PATH%/}/.install_check.XXXXXX") || die "Unable to create test file."
    /usr/bin/sed 's|^receipt_id=.*|receipt_id="com.example.self-test.missing"|' "$TEMP_FILE" > "$TEST_FILE"
    OUTPUT=$(/bin/bash "$TEST_FILE" 2>&1)
    [[ $? == 0 && "$OUTPUT" == *"Decision: INSTALL"* ]] || die "Self-test failed: a missing receipt should INSTALL. $OUTPUT"
    save_all emit_pkg_
}

hash_package() {
    PACKAGE_SHA="not supplied"
    [[ -n "$PACKAGE" ]] || return 0
    [[ -f "$PACKAGE" ]] || die "Package not found: $PACKAGE"
    PACKAGE_SHA=$(/usr/bin/shasum -a 256 "$PACKAGE" | /usr/bin/awk '{print $1}')
    [[ -n "$PACKAGE_SHA" ]] || die "Unable to hash package."
}

prepare_output() {
NORMALIZED_NAME=$(printf '%s' "$BUNDLE_ID" | /usr/bin/tr '. -' '___' | /usr/bin/tr -cd 'A-Za-z0-9_')
[[ -n "$NORMALIZED_NAME" ]] || die "Unable to normalize filename."
if [[ -z "$SAVE_PATH" ]]; then
    SAVE_PATH=$(/usr/bin/osascript -e 'POSIX path of (choose folder with prompt "Select location to save install check script")') || die "Save cancelled or picker failed."
fi
[[ -d "$SAVE_PATH" ]] || die "No valid save folder."
[[ -w "$SAVE_PATH" && -x "$SAVE_PATH" ]] ||
    die "Folder is not writable by $(/usr/bin/id -un): $SAVE_PATH. Choose another folder or fix its permissions."
BASE_PATH="${SAVE_PATH%/}/${NORMALIZED_NAME}"
FULL_PATH="${BASE_PATH}_install_check.sh"
for kind in install_check preinstall postinstall uninstall; do
    target="${BASE_PATH}_${kind}.sh"
    [[ ! -d "$target" ]] || die "Output path is a folder: $target"
    if [[ "$FORCE" != 1 && ( -e "$target" || -L "$target" ) ]]; then
        die "File already exists (use --force to replace it): $target"
    fi
done

TEMP_FILE=$(/usr/bin/mktemp "${SAVE_PATH%/}/.install_check.XXXXXX") || die "Unable to create output file."
TEST_FILE="" WORK_DIR=""
trap '/bin/rm -f -- "$TEMP_FILE" "$TEST_FILE"; [[ -z "$WORK_DIR" ]] || /bin/rm -rf -- "$WORK_DIR"' EXIT
trap 'exit 1' HUP INT TERM
}

save_all() {
local prefix="$1" kind
# Build the other three before saving anything. The uninstall script is only
# syntax-checked: it is never run by the generator.
WORK_DIR=$(/usr/bin/mktemp -d "${SAVE_PATH%/}/.install_scripts.XXXXXX") || die "Unable to create work folder."
for kind in preinstall postinstall uninstall; do
    "$prefix$kind" > "$WORK_DIR/$kind" || die "Unable to write $kind script."
    /bin/bash -n "$WORK_DIR/$kind" || die "Generated $kind script failed syntax validation."
done
OUTPUT=$(/bin/bash "$WORK_DIR/postinstall" 2>&1) ||
    die "Self-test failed: postinstall should pass on the reference Mac. $OUTPUT"

/bin/chmod 755 "$TEMP_FILE" "$WORK_DIR"/* || die "Unable to set permissions."
/bin/mv -f -- "$TEMP_FILE" "$FULL_PATH" || die "Unable to save install check script."
for kind in preinstall postinstall uninstall; do
    /bin/mv -f -- "$WORK_DIR/$kind" "${BASE_PATH}_${kind}.sh" || die "Unable to save $kind script."
done
printf '\nSelf-test passed. Saved:\n'
for kind in install_check preinstall postinstall uninstall; do printf '  %s_%s.sh\n' "$BASE_PATH" "$kind"; done

printf '\nBefore rollout:\n'
printf '%s\n' "- Confirm the package does not relocate bundles (BundleIsRelocatable=false) and" \
    "  does not overwrite newer versions (BundleIsVersionChecked=true)." \
    "- Preview the uninstall script with DRY_RUN=1 and review its NOT REMOVED list." \
    "- Pilot first, and watch for REVIEW lines and repeat installs."
if [[ "$APP_ARCH" =~ ^(arm64|arm64e)(\ (arm64|arm64e))*$ ]]; then
    echo "- Apple silicon only: exclude Intel Macs in the assignment, or they will read as installed."
fi
}

valid_id() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ && "$1" != com.apple.* ]]; }
EXTRA_PATHS=() EXTRA_LABELS=() EXTRA_PROCESSES=() EXTRA_RECEIPTS=()
QUIT_RUNNING=0 UI=0 SUITE=0 PACKAGE_ONLY=0 APP_NAME="" PKG_ID="" VERSION="" ANCHOR_PATH="" PROCESS_NAME="" BUNDLE_ID=""
APP_PATH="" SAVE_PATH="" PACKAGE="" REQUIRE_BUILD=0 FORCE=0
SUITE_APPS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --app) [[ -n "$2" ]] || die "--app needs a path."; APP_PATH="${2%/}"; shift 2 ;;
        --suite-app) [[ -n "$2" ]] || die "--suite-app needs a path."; SUITE_APPS+=("${2%/}"); shift 2 ;;
        --output-dir) [[ -n "$2" ]] || die "--output-dir needs a folder."; SAVE_PATH="$2"; shift 2 ;;
        --package) [[ -n "$2" ]] || die "--package needs a file."; PACKAGE="$2"; shift 2 ;;
        --require-build) REQUIRE_BUILD=1; shift ;;
        --quit-running) QUIT_RUNNING=1; shift ;;
        --remove-path) safe_anchor "$2" || die "Unsafe or missing --remove-path: $2"; EXTRA_PATHS+=("$2"); shift 2 ;;
        --launchd-label) valid_id "$2" || die "Invalid --launchd-label: $2"; EXTRA_LABELS+=("$2"); shift 2 ;;
        --stop-process) [[ -n "$2" && "$2" != */* ]] || die "--stop-process needs a process name."; EXTRA_PROCESSES+=("$2"); shift 2 ;;
        --forget-receipt) valid_id "$2" || die "Invalid --forget-receipt: $2"; EXTRA_RECEIPTS+=("$2"); shift 2 ;;
        --ui) UI=1; shift ;;
        --suite) SUITE=1; shift ;;
        --package-only) PACKAGE_ONLY=1; shift ;;
        --name) APP_NAME="$2"; shift 2 || die "--name needs a value." ;;
        --receipt) PKG_ID="$2"; shift 2 || die "--receipt needs a value." ;;
        --version) VERSION="$2"; shift 2 || die "--version needs a value." ;;
        --anchor-path) ANCHOR_PATH="$2"; shift 2 || die "--anchor-path needs a value." ;;
        --process) PROCESS_NAME="$2"; shift 2 || die "--process needs a value." ;;
        --identifier) BUNDLE_ID="$2"; shift 2 || die "--identifier needs a value." ;;
        --force) FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "Unknown option: $1" ;;
    esac
done

printf '\nmacOS Install Check Generator v8.0\n\n'
printf '%s\n' "Use a clean macOS reference build with the application installed from the" \
    "exact package you intend to deploy."

if [[ -z "$APP_PATH" && "$PACKAGE_ONLY" != 1 ]]; then
    read -r -p "Continue? (Y/N): " CONFIRM
    [[ "$CONFIRM" == [Yy] ]] || exit 1
    printf '\nSelect installer type:\n1) Standard .app in /Applications\n2) Package-only / add-on component\n'
    read -r -p "Enter choice (1 or 2): " CHOICE
    case "$CHOICE" in
        1) read -r -p "Is this a multi-application suite? Enable Suite Mode? (Y/N): " CHOICE
           APP_PATH=$(choose_app "Select the installed application (or suite anchor)") || die "Application picker failed."
           APP_PATH="${APP_PATH%/}"
           [[ -n "$APP_PATH" ]] || die "No application selected."
           if [[ "$CHOICE" == [Yy] ]]; then
               if [[ "$(read_plist CFBundleIdentifier "$APP_PATH/Contents/Info.plist")" == com.microsoft.* ]]; then
                   SUITE=1
               else
                   while true; do
                       SELECTED=$(choose_app "Select another required suite app (Cancel when finished)") || die "Suite application picker failed."
                       [[ -n "$SELECTED" ]] || break
                       SUITE_APPS+=("${SELECTED%/}")
                   done
               fi
           fi
           read -r -p "Generate PreInstall/PostInstall user interaction scripts? (Y/N): " CHOICE
           [[ "$CHOICE" != [Yy] ]] || UI=1 ;;
        2) PACKAGE_ONLY=1
           read -r -p "Display name for this component: " APP_NAME
           read -r -p "Package receipt ID (example: com.vendor.product.pkg): " PKG_ID
           read -r -p "Target version (example: 3.5.2): " VERSION
           read -r -p "Optional anchor path to verify after install (blank if none): " ANCHOR_PATH
           read -r -p "Optional process name to manage during install (blank if none): " PROCESS_NAME
           read -r -p "Optional bundle/logical identifier (blank = receipt ID): " BUNDLE_ID
           if [[ -n "$PROCESS_NAME" ]]; then
               read -r -p "Generate PreInstall/PostInstall user interaction scripts? (Y/N): " CHOICE
               [[ "$CHOICE" != [Yy] ]] || UI=1
           fi ;;
        *) die "Invalid selection." ;;
    esac
fi

if [[ "$PACKAGE_ONLY" == 1 ]]; then
    run_package_mode
    exit 0
fi

if [[ "$SUITE" == 1 && "$(read_plist CFBundleIdentifier "$APP_PATH/Contents/Info.plist")" == com.microsoft.* ]]; then
    echo "Microsoft Office suite: using Microsoft Word as the anchor."
    APP_PATH="/Applications/Microsoft Word.app"
    SUITE_APPS=("/Applications/Microsoft Excel.app" "/Applications/Microsoft PowerPoint.app" "/Applications/Microsoft Outlook.app")
fi

inspect_app "$APP_PATH"
APP_NAME="${APP_PATH##*/}"; APP_NAME="${APP_NAME%.app}"
BUNDLE_ID="$R_ID" VERSION_KEY="$R_KEY" VERSION="$R_VERSION" EXECUTABLE="$R_EXECUTABLE" TEAM="$R_TEAM"
APP_ARCH=$(detect_architectures "$APP_PATH/Contents/MacOS/$EXECUTABLE")

BUILD=""
if [[ "$REQUIRE_BUILD" == 1 ]]; then
    BUILD=$(read_plist CFBundleVersion "$APP_PATH/Contents/Info.plist")
    valid_version "$BUILD" || die "--require-build needs a numeric CFBundleVersion; found '$BUILD'."
fi

SUITE_PATHS=() SUITE_IDS=() SUITE_KEYS=() SUITE_VERSIONS=() SUITE_EXECUTABLES=() SUITE_TEAMS=()
for app in "${SUITE_APPS[@]}"; do
    [[ "$app" != "$APP_PATH" ]] || continue
    inspect_app "$app"
    SUITE_PATHS+=("$app")
    SUITE_IDS+=("$R_ID")
    SUITE_KEYS+=("$R_KEY")
    SUITE_VERSIONS+=("$R_VERSION")
    SUITE_EXECUTABLES+=("$R_EXECUTABLE")
    SUITE_TEAMS+=("$R_TEAM")
done

PKG_ID=$(/usr/sbin/pkgutil --file-info "$APP_PATH" 2>/dev/null | /usr/bin/awk '/^pkgid:/ {print $2; exit}')
if [[ -z "$PKG_ID" ]]; then
    PKG_ID=$(/usr/sbin/pkgutil --file-info "$APP_PATH/Contents/Info.plist" 2>/dev/null | /usr/bin/awk '/^pkgid:/ {print $2; exit}')
fi
# Some installs report no owner for the app. Many packages use the bundle ID as
# the receipt ID, so try that before giving up.
if [[ -z "$PKG_ID" ]] && /usr/sbin/pkgutil --pkg-info "$BUNDLE_ID" >/dev/null 2>&1; then
    PKG_ID="$BUNDLE_ID"
fi
printf 'Receipt      : %s\n' "${PKG_ID:-none detected}"

hash_package

printf '\nBundle ID    : %s\nVersion      : %s (%s)\nTeam ID      : %s\nArchitecture : %s\nSuite apps   : %s\n' \
    "$BUNDLE_ID" "$VERSION" "$VERSION_KEY" "${TEAM:-none (signer will not be checked)}" "$APP_ARCH" "${#SUITE_PATHS[@]}"

prepare_output

{
    printf '#!/bin/bash\n# Generated by macOS Install Check Generator v8.0\n'
    printf '# Generated (UTC): %s\n' "$(/bin/date -u '+%m-%d-%Y %H:%M')"
    printf '# Package SHA-256: %s\n' "$PACKAGE_SHA"
    printf '# Reference architectures: %s\n\n' "$APP_ARCH"
    printf 'target_version=%s\n' "$(shell_quote "$VERSION")"
    printf 'version_key=%s\n' "$(shell_quote "$VERSION_KEY")"
    printf 'target_build=%s\n' "$(shell_quote "$BUILD")"
    printf 'anchor_app=%s\n' "$(shell_quote "$APP_PATH")"
    printf 'anchor_id=%s\n' "$(shell_quote "$BUNDLE_ID")"
    printf 'anchor_executable=%s\n' "$(shell_quote "$EXECUTABLE")"
    printf 'anchor_team=%s\n' "$(shell_quote "$TEAM")"
    printf 'receipt_id=%s\n' "$(shell_quote "$PKG_ID")"
    printf 'supported_architectures=%s\n' "$(shell_quote "$APP_ARCH")"
    emit_array suite_apps "${SUITE_PATHS[@]}"
    emit_array suite_ids "${SUITE_IDS[@]}"
    emit_array suite_keys "${SUITE_KEYS[@]}"
    emit_array suite_versions "${SUITE_VERSIONS[@]}"
    emit_array suite_executables "${SUITE_EXECUTABLES[@]}"
    emit_array suite_teams "${SUITE_TEAMS[@]}"
    cat <<'RUNTIME'

export LC_ALL=C
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

log() {
    printf '%s [InstallCheck] %s: %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S %z')" "$anchor_id" "$*"
}
install() { log "Decision: INSTALL ($*)"; exit 0; }
skip() { log "Decision: SKIP ($*)"; exit 1; }
read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$2/Contents/Info.plist" 2>/dev/null; }

# Return 0 equal, 1 installed is lower, 3 installed is higher, 2 invalid.
# Digit strings are compared one segment at a time, without integer conversion.
compare_versions() {
    local installed="$1" target="$2" i a b
    local -a left right
    [[ "$installed" =~ ^[0-9]+(\.[0-9]+)*$ && "$target" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 2
    IFS=. read -r -a left <<< "$installed"
    IFS=. read -r -a right <<< "$target"
    for ((i=0; i<${#left[@]} || i<${#right[@]}; i++)); do
        a="${left[i]:-0}"
        b="${right[i]:-0}"
        while [[ ${#a} -gt 1 && "$a" == 0* ]]; do a="${a#0}"; done
        while [[ ${#b} -gt 1 && "$b" == 0* ]]; do b="${b#0}"; done
        if [[ ${#a} -gt ${#b} ]]; then return 3; fi
        if [[ ${#a} -lt ${#b} ]]; then return 1; fi
        if [[ "$a" > "$b" ]]; then return 3; fi
        if [[ "$a" < "$b" ]]; then return 1; fi
    done
    return 0
}

# As above, but for a value such as "2.0 (45)" or "2.0-beta" only a clearly
# lower numeric prefix counts as lower. Anything else returns 2, because
# reinstalling might downgrade the app or repeat on every check.
classify() {
    local prefix
    compare_versions "$1" "$2"
    case $? in
        0) return 0 ;;
        1) return 1 ;;
        3) return 3 ;;
    esac
    [[ "$1" =~ ^[0-9]+(\.[0-9]+)* ]] || return 2
    prefix="${BASH_REMATCH[0]}"
    compare_versions "$prefix" "$2"
    [[ $? == 1 ]] && return 1
    return 2
}

problem=""   # Something a reinstall of this package should repair.
newer=""     # Something newer than this package, which it must not overwrite.

# Check one bundle's executable and signer. The signer is read, not
# cryptographically verified.
check_bundle() {
    local app="$1" executable="$2" team="$3" actual
    if [[ ! -x "$app/Contents/MacOS/$executable" ]]; then
        problem="main executable missing: $app"
    elif [[ -n "$team" ]]; then
        actual=$(/usr/bin/codesign -dv "$app" 2>&1 | /usr/bin/awk -F= '/^TeamIdentifier=/ {print $2; exit}')
        [[ "$actual" == "$team" ]] || problem="signer Team ID differs: $app"
    fi
}

# The hardware check stays accurate when the script runs under Rosetta.
device_arch=$(/usr/bin/uname -m 2>/dev/null)
[[ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null)" == 1 ]] && device_arch="arm64"
log "Device architecture: $device_arch; reference architectures: $supported_architectures"
if [[ "$device_arch" == x86_64 && "$supported_architectures" =~ ^(arm64|arm64e)(\ (arm64|arm64e))*$ ]]; then
    log "REVIEW: NOT_APPLICABLE. Exclude Intel Macs from this assignment; UEM will treat this exit as installed."
    skip "Apple silicon-only application on an Intel Mac"
fi

log "Anchor: $anchor_app; target version: $target_version ($version_key)"
[[ -d "$anchor_app" ]] || install "anchor app missing"
actual_id=$(read_key CFBundleIdentifier "$anchor_app")
[[ "$actual_id" == "$anchor_id" ]] || install "anchor bundle identity missing or incorrect: ${actual_id:-NOT DETECTED}"

anchor_version=$(read_key "$version_key" "$anchor_app")
log "Installed anchor version: ${anchor_version:-NOT DETECTED}"
[[ -n "$anchor_version" ]] || install "version unreadable"

# Receipt cross-check is advisory only.
if [[ -n "$receipt_id" ]]; then
    receipt_version=$(/usr/sbin/pkgutil --pkg-info "$receipt_id" 2>/dev/null | /usr/bin/awk '/^version:/ {print $2; exit}')
    if [[ "$receipt_version" != "$anchor_version" ]]; then
        log "NOTICE: Receipt $receipt_id version ${receipt_version:-unavailable}; using bundle version."
    fi
fi

classify "$anchor_version" "$target_version"
case $? in
    1) install "anchor version below target" ;;
    3) newer="anchor version $anchor_version" ;;
    2) log "REVIEW: cannot compare version '$anchor_version'; not overwriting it."
       skip "unrecognized version format" ;;
    0) if [[ -n "$target_build" ]]; then
           build=$(read_key CFBundleVersion "$anchor_app")
           classify "$build" "$target_build"
           case $? in
               1) install "build $build below target $target_build" ;;
               3) newer="anchor build $build" ;;
               2) log "REVIEW: cannot compare build '${build:-NOT DETECTED}'." ;;
           esac
       fi ;;
esac
check_bundle "$anchor_app" "$anchor_executable" "$anchor_team"

for ((i=0; i<${#suite_apps[@]}; i++)); do
    app="${suite_apps[i]}"
    if [[ ! -d "$app" || "$(read_key CFBundleIdentifier "$app")" != "${suite_ids[i]}" ]]; then
        problem="suite component missing or wrong identity: $app"
        continue
    fi
    version=$(read_key "${suite_keys[i]}" "$app")
    classify "$version" "${suite_versions[i]}"
    case $? in
        1) problem="suite component below ${suite_versions[i]}: $app" ;;
        3) newer="suite component $app version $version" ;;
        2) log "REVIEW: cannot compare version '${version:-NOT DETECTED}' of $app." ;;
    esac
    check_bundle "$app" "${suite_executables[i]}" "${suite_teams[i]}"
done

if [[ -n "$problem" ]]; then
    [[ -n "$newer" ]] || install "$problem"
    log "REVIEW: $problem. Not reinstalling because $newer is newer than this package."
    skip "repair would risk a downgrade"
fi
skip "version meets target; required components present"
RUNTIME
} > "$TEMP_FILE" || die "Unable to write install check script."

# A check that crashes reads as "installed", so prove both outcomes first.
/bin/bash -n "$TEMP_FILE" || die "Generated script failed syntax validation."
OUTPUT=$(/bin/bash "$TEMP_FILE" 2>&1)
STATUS=$?
[[ "$STATUS" == 1 && "$OUTPUT" == *"Decision: SKIP"* ]] ||
    die "Self-test failed: reference Mac should SKIP (exit $STATUS). $OUTPUT"
TEST_FILE=$(/usr/bin/mktemp "${SAVE_PATH%/}/.install_check.XXXXXX") || die "Unable to create test file."
/usr/bin/sed 's|^anchor_app=.*|anchor_app="/nonexistent/self-test.app"|' "$TEMP_FILE" > "$TEST_FILE" ||
    die "Unable to write test file."
OUTPUT=$(/bin/bash "$TEST_FILE" 2>&1)
STATUS=$?
[[ "$STATUS" == 0 && "$OUTPUT" == *"Decision: INSTALL"* ]] ||
    die "Self-test failed: a missing app should INSTALL (exit $STATUS). $OUTPUT"

save_all emit_
