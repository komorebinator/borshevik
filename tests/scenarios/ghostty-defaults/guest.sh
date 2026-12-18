#!/usr/bin/env bash
# The ghostty-defaults scenario's checks, run inside the test VM as root after tester's login
# and the image checks. See @GhosttyApp#defaults-sync#vm-scenario in spec/. prepare.sh removed
# tester's Ghostty config before the login.
set -u

user=tester
failed=0
ok()   { echo "ok ghostty-defaults-$1"; }
fail() { echo "FAIL ghostty-defaults-$1: $2"; failed=1; }

uid="$(id -u "$user" 2>/dev/null)" || { echo "FAIL ghostty-defaults-setup: no user $user"; exit 1; }
home="$(getent passwd "$user" | cut -d: -f6)"
as_user() {
    runuser -u "$user" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" XDG_CURRENT_DESKTOP=GNOME "$@"
}
defaults=/usr/share/borshevik/ghostty/defaults.ghostty
config="$home/.config/ghostty/config.ghostty"
unit=borshevik-ghostty-defaults.service

# 1. the service ran at this login and succeeded
result="$(as_user systemctl --user show "$unit" -p Result --value)"
exited="$(as_user systemctl --user show "$unit" -p ExecMainExitTimestampMonotonic --value)"
target="$(as_user systemctl --user show gnome-session@gnome.target -p ActiveEnterTimestampMonotonic --value)"
if [[ "$result" == success && "${exited:-0}" -gt 0 && "${target:-0}" -gt 0 && "$exited" -ge "$target" ]]; then
    ok service
else
    fail service "Result=$result exited at $exited, gnome-session@gnome.target active at $target"
fi

# 2. tester's config is the block alone: its begin line, comments, the defaults, its end line
if [[ -f "$config" ]]; then
    n="$(wc -l <"$defaults")"
    total="$(wc -l <"$config")"
    if head -1 "$config" | grep -qE '^# >>> Borshevik defaults [0-9a-f]{16} >>>$' &&
        [[ "$(tail -1 "$config")" == "# <<< Borshevik defaults <<<" ]] &&
        diff -q <(sed -n "$((total - n)),$((total - 1))p" "$config") "$defaults" >/dev/null &&
        ! sed -n "2,$((total - n - 1))p" "$config" | grep -qvE '^#'; then
        ok "config ($(grep -vE '^#' "$config" | tr '\n' ' '))"
    else
        fail config "not the block alone: $(head -c 600 "$config")"
    fi
    owner="$(stat -c %U "$config")"
    [[ "$owner" == "$user" ]] && ok owner || fail owner "$config belongs to $owner"
else
    fail config "no $config; the service logged: $(journalctl -b _SYSTEMD_USER_UNIT="$unit" _UID="$uid" -o cat 2>/dev/null | tail -3 | tr '\n' ' ')"
fi

# 3. Ghostty, as tester, takes the theme from it and finds the theme's file
shown="$(as_user ghostty +show-config 2>&1)"
if grep -qxF 'theme = Borshevik Dark' <<<"$shown" && grep -qxF 'background = #15151f' <<<"$shown"; then
    ok theme
else
    fail theme "ghostty +show-config: $(grep -E '^(theme|background) |rror' <<<"$shown" | head -4 | tr '\n' ' ')"
fi

# 4. Ghostty is the terminal GNOME and Terminal=true launchers open, and Ptyxis is gone
id="$(as_user xdg-terminal-exec --print-id 2>&1)"
[[ "$id" == com.mitchellh.ghostty.desktop ]] && ok default-terminal || fail default-terminal "xdg-terminal-exec picks: $id"
! rpm -q ptyxis >/dev/null 2>&1 && ok no-ptyxis || fail no-ptyxis "$(rpm -q ptyxis)"

if [[ "$failed" -eq 0 ]]; then
    echo "all checks pass"
fi
exit "$failed"
