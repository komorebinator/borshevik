#!/usr/bin/env bash
# Checks run inside the test VM, as root, after tester's login. See @BorshevikWorkflow#image-checks
# in spec/. Reads the running system and this boot's journal; changes nothing.
set -u

expected="${1:?usage: image-checks.sh <expected image digest>}"
user=tester
failed=0
ok()   { echo "ok $1"; }
fail() { echo "FAIL $1: $2"; failed=1; }

uid="$(id -u "$user" 2>/dev/null)" || { echo "FAIL setup: no user $user"; exit 1; }
as_user() {
    runuser -u "$user" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$@"
}

# 1. the image under test is what booted, and it came in signed
image="$(rpm-ostree status --json | python3 -c '
import json, sys
b = [d for d in json.load(sys.stdin)["deployments"] if d.get("booted")][0]
print(b.get("container-image-reference-digest", ""), b.get("container-image-reference", ""))')"
digest="${image%% *}"; ref="${image#* }"
if [[ "$digest" == "$expected" && "$ref" == ostree-image-signed:* ]]; then
    ok image
else
    fail image "booted $digest from $ref, expected $expected, signed"
fi

# 2. no failed system units
units="$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')"
[[ -z "$units" ]] && ok system-units || fail system-units "$units"

# 3. nothing crashed this boot
dumps="$(coredumpctl -F COREDUMP_EXE --since "$(uptime -s)" --no-pager 2>/dev/null | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
[[ -z "$dumps" ]] && ok coredumps || fail coredumps "$dumps"

# 4. tester got in on the first try
sessions="$(journalctl -b -o cat _COMM=systemd-logind | grep -c "New session .* of user '$user' with class 'user'")"
aborts="$(journalctl -b -o cat | grep -c 'A graphical session is already running')"
if [[ "$sessions" -eq 1 && "$aborts" -eq 0 ]]; then
    ok login
else
    fail login "$sessions graphical sessions for $user, $aborts 'already running' aborts"
fi

# 5. GNOME Shell runs for tester
pgrep -u "$user" -x gnome-shell >/dev/null && ok shell || fail shell "no gnome-shell process for $user"

# 6. no failed units in tester's user manager
units="$(as_user systemctl --user --failed --no-legend --plain 2>&1 | awk '{print $1}' | tr '\n' ' ')"
[[ -z "$units" ]] && ok user-units || fail user-units "$units"

# 7. every extension the image ships is running, but those it ships switched off, which load
# without an error and stay off for tester, a new account
off_by_default=/usr/share/borshevik/extensions-off-by-default
bad=""
for dir in /usr/share/gnome-shell/extensions/*/; do
    uuid="$(basename "$dir")"
    state="$(as_user gnome-extensions info "$uuid" 2>/dev/null | sed -n 's/^ *State: //p')"
    if grep -qxF "$uuid" "$off_by_default" 2>/dev/null; then
        [[ "$state" == INACTIVE || "$state" == INITIALIZED ]] || bad+="$uuid=${state:-unknown} (off by default) "
    else
        [[ "$state" == ACTIVE ]] || bad+="$uuid=${state:-unknown} "
    fi
done
[[ -f "$off_by_default" ]] || bad+="no $off_by_default "
n_off="$(grep -c . "$off_by_default" 2>/dev/null)"
[[ -z "$bad" ]] && ok "extensions (${n_off:-0} off by default)" || fail extensions "$bad"

# 8. no extension reported an error
errors="$(journalctl -b -o cat _UID="$uid" _COMM=gnome-shell 2>/dev/null |
    grep -E 'Extension [^ ]+: .*[Ee]rror|Extension point conflict|JS ERROR' |
    cut -c1-160 | sort -u | head -5 | tr '\n' ';')"
[[ -z "$errors" ]] && ok extension-errors || fail extension-errors "$errors"

# 9. the extension service ran, successfully, only once GNOME Shell was up
unit=borshevik-enable-new-extensions.service
result="$(as_user systemctl --user show "$unit" -p Result --value)"
started="$(as_user systemctl --user show "$unit" -p ExecMainStartTimestampMonotonic --value)"
target="$(as_user systemctl --user show gnome-session@gnome.target -p ActiveEnterTimestampMonotonic --value)"
if [[ "$result" == success && "${started:-0}" -gt 0 && "${target:-0}" -gt 0 && "$started" -ge "$target" ]]; then
    ok enable-new-extensions
else
    fail enable-new-extensions "result=$result started=$started gnome-session@gnome.target active at $target"
fi

# 10. every Borshevik package the base build recorded is what is installed, files as packaged
# but for their times: ostree sets every file's mtime to the epoch, so rpm -V flags them all
fixes=/usr/share/borshevik/borshevik-packages
if [[ ! -f "$fixes" ]]; then
    fail borshevik-packages "no $fixes"
else
    bad=""
    while read -r nevra _; do
        [[ -n "$nevra" ]] || continue
        rpm -q "$nevra" >/dev/null 2>&1 || { bad+="$nevra not installed; "; continue; }
        out="$(rpm -V --nomtime "$nevra" 2>&1)" || bad+="$nevra: $(tr '\n' ' ' <<<"$out"); "
    done <"$fixes"
    n="$(grep -c . "$fixes")"
    [[ -z "$bad" ]] && ok "borshevik-packages ($n packages)" || fail borshevik-packages "$bad"
fi

# 11. Hiddify's binaries find every library they need from any working directory, as the app
# runs HiddifyCli through pkexec from its data folder to connect in VPN mode
bad=""
for bin in /usr/libexec/hiddify/hiddify /usr/libexec/hiddify/HiddifyCli; do
    out="$(cd / && /lib64/ld-linux-x86-64.so.2 --list "$bin" 2>&1)" || { bad+="$bin: $(head -1 <<<"$out"); "; continue; }
    missing="$(grep 'not found' <<<"$out" | awk '{print $1}' | tr '\n' ' ')"
    [[ -z "$missing" ]] || bad+="$bin lacks $missing; "
done
[[ -z "$bad" ]] && ok hiddify-libraries || fail hiddify-libraries "$bad"

# 12. a new account gets Borshevik's wallpaper, not the release's, and Settings lists it: read as
# an account with no settings of its own sees them, from a home of nobody's, with no session bus
# at all: dconf reads its databases directly, only writes need dconf-service
want="'file:///usr/share/backgrounds/borshevik/borshevik-smoke.png'"
fresh="$(mktemp -d)"
bad=""
for key in "org.gnome.desktop.background picture-uri" "org.gnome.desktop.background picture-uri-dark" \
    "org.gnome.desktop.screensaver picture-uri"; do
    # shellcheck disable=SC2086 # schema and key, split on purpose
    got="$(env -i PATH="$PATH" HOME="$fresh" GIO_USE_VFS=local gsettings get $key 2>/dev/null)"
    [[ "$got" == "$want" ]] || bad+="$key is ${got:-unreadable}; "
done
rm -rf "$fresh"
[[ -f /usr/share/backgrounds/borshevik/borshevik-smoke.png ]] || bad+="no borshevik-smoke.png; "
grep -q borshevik-smoke.png /usr/share/gnome-background-properties/borshevik.xml 2>/dev/null ||
    bad+="Settings' list (gnome-background-properties/borshevik.xml) lacks it; "
[[ -z "$bad" ]] && ok wallpaper || fail wallpaper "$bad"

# 13. the files the Image Manager tells an update's pull requests and extensions from are
# there and complete: without them its sections are only quietly missing
bad=""
prs=/usr/share/borshevik/pull-requests.json
exts=/usr/share/borshevik/extensions.json
if ! jq -e '(.repository | type == "string" and length > 0) and
        (.pull_requests | type == "array" and length > 0) and
        all(.pull_requests[]; (.number | type == "number") and (.title | type == "string"))' \
        "$prs" >/dev/null 2>&1; then
    bad+="$prs missing, unreadable or incomplete; "
fi
if ! jq -e 'type == "array" and all(.[]; (.repo | type == "string") and (.ref | type == "string" and length > 0))' \
        "$exts" >/dev/null 2>&1; then
    bad+="$exts missing, unreadable or an entry lacks its repo or ref; "
else
    for dir in /usr/share/gnome-shell/extensions/*/; do
        uuid="$(basename "$dir")"
        rpm -qf "$dir" >/dev/null 2>&1 && continue
        jq -e --arg u "$uuid" 'any(.[].extensions[]; .uuid == $u)' "$exts" >/dev/null ||
            bad+="$exts does not name $uuid; "
    done
fi
[[ -z "$bad" ]] && ok image-changes || fail image-changes "$bad"

if [[ "$failed" -eq 0 ]]; then
    echo "all checks pass"
fi
exit "$failed"
