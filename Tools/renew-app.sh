#!/bin/bash
# Keeps the app on the iPhone alive with a free Apple account, whose signature ends after 7 days.
# A LaunchAgent checks every hour. With less than 4 days left, it signs again and updates the app over Wi-Fi.
#
#   Tools/renew-app.sh install <team id> <device id>   copy the committed source, and start the hourly check
#   Tools/renew-app.sh now                             renew now
#   Tools/renew-app.sh status                          show the end date and the last lines of the log
#   Tools/renew-app.sh remove                          stop the check and delete its files
#
# It uses only the certificate, the device and the app id that exist already. The ids stay on this Mac.
set -euo pipefail

app_id=io.github.mhm1g11.fujieditor
label=$app_id.renew
home="$HOME/Library/Application Support/FujiEditorRenew"
agent="$HOME/Library/LaunchAgents/$label.plist"
log="$home/renew.log"
app="$home/build/Build/Products/Release-iphoneos/FujiEditor.app"
profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
day=86400

say() { echo "$(date '+%Y-%m-%d %H:%M') $*" >> "$log"; }

# One message a day is enough.
tell() {
    say "$1"
    local today; today=$(date +%F)
    [ "$(cat "$home/told" 2>/dev/null)" = "$today" ] && return 0
    echo "$today" > "$home/told"
    osascript -e "display notification \"$1\" with title \"Fuji Editor\"" || true
}

field() { security cms -D -i "$1" 2>/dev/null | plutil -extract "$2" raw -o - - 2>/dev/null; }

# End of a profile in seconds since 1970, or 0.
ends() {
    local date; date=$(field "$1" ExpirationDate) || { echo 0; return; }
    date -juf '%Y-%m-%dT%H:%M:%SZ' "$date" +%s 2>/dev/null || echo 0
}

build() {
    # Without this check, Xcode could make a new certificate.
    security find-identity -v -p codesigning | grep -q 'Apple Development' || { say "no signing certificate"; return 1; }
    # Xcode uses an old profile until it ends. So move the profiles of this app away, and only those.
    local aside="$home/profiles" file
    mkdir -p "$aside"
    for file in "$profiles"/*.mobileprovision; do
        [ -e "$file" ] || continue
        case "$(field "$file" 'Entitlements.application-identifier')" in *."$app_id") mv "$file" "$aside/" ;; esac
    done
    if xcodebuild -project "$home/source/FujiEditor.xcodeproj" -scheme FujiEditor -configuration Release \
        -destination 'generic/platform=iOS' -derivedDataPath "$home/build" -allowProvisioningUpdates \
        CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$team" build > "$home/build.log" 2>&1 \
        && [ "$(ends "$app/embedded.mobileprovision")" -gt $(($(date +%s) + 5 * day)) ]; then
        rm -rf "$aside"
    else
        for file in "$aside"/*.mobileprovision; do [ -e "$file" ] && mv -n "$file" "$profiles/"; done
        say "signing failed, see build.log"
        return 1
    fi
}

renew() {
    local force=${1:-} now installed left
    . "$home/config"
    shlock -f "$home/lock" -p $$ || exit 0
    trap 'rm -f "$home/lock"' EXIT
    now=$(date +%s)
    installed=$(cat "$home/installed-until" 2>/dev/null || echo 0)
    left=$((installed - now))
    [ -z "$force" ] && [ "$left" -gt $((4 * day)) ] && return 0

    if ! xcrun devicectl device info details --device "$device" --timeout 30 > /dev/null 2>&1; then
        if [ "$left" -lt $((2 * day)) ]; then
            tell "The app on your iPhone ends soon. Unlock the iPhone near this Mac, on the same Wi-Fi."
        else
            say "iPhone not in reach"
        fi
        return 0
    fi
    # A signed app that did not reach the iPhone last time is still good.
    if [ -n "$force" ] || [ "$(ends "$app/embedded.mobileprovision")" -lt $((installed + day)) ]; then
        build || { tell "The app could not be signed again. Open Xcode, Settings, Accounts, and sign in."; return 1; }
    fi
    if xcrun devicectl device install app --device "$device" "$app" > "$home/install.log" 2>&1; then
        ends "$app/embedded.mobileprovision" > "$home/installed-until"
        rm -f "$home/told"
        say "renewed until $(date -r "$(cat "$home/installed-until")" '+%Y-%m-%d %H:%M')"
    elif [ "$left" -lt $((2 * day)) ]; then
        tell "The app on your iPhone could not be renewed. Unlock the iPhone near this Mac."
    else
        say "install failed, see install.log"
    fi
}

case "${1:-}" in
install)
    [ $# = 3 ] || { echo "Give the team id and the device id."; exit 1; }
    repo=$(cd "$(dirname "$0")/.." && pwd)
    mkdir -p "$home" "$(dirname "$agent")"
    chmod 700 "$home"
    printf 'team=%q\ndevice=%q\n' "$2" "$3" > "$home/config"
    # Only committed files, so no photos. Outside iCloud, which a background job may not read.
    rm -rf "$home/source"
    mkdir "$home/source"
    git -C "$repo" archive HEAD | tar -x -C "$home/source"
    (cd "$home/source" && xcodegen --quiet)
    cp "$0" "$home/renew-app.sh"
    cat > "$agent" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>$home/renew-app.sh</string><string>check</string></array>
<key>StartInterval</key><integer>3600</integer>
<key>RunAtLoad</key><true/>
<key>ProcessType</key><string>Background</string>
</dict></plist>
PLIST
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$agent"
    echo "The check runs every hour. Remove it with: Tools/renew-app.sh remove"
    ;;
check) renew ;;
now) renew force; tail -n 1 "$log" ;;
status)
    until=$(cat "$home/installed-until" 2>/dev/null || echo 0)
    [ "$until" -gt 0 ] && echo "The app runs until $(date -r "$until" '+%Y-%m-%d %H:%M')."
    tail -n 10 "$log"
    ;;
remove)
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    rm -rf "$agent" "$home"
    echo "Removed. The app on the iPhone runs until its signature ends."
    ;;
*) sed -n '2,10p' "$0" ;;
esac
