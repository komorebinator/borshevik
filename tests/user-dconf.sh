#!/usr/bin/env bash
# In the test machine, as root: sets GNOME settings of <user>, who is not logged
# in, without any D-Bus. What <user>'s own dconf database holds and the keys
# given (dconf keyfile text) are compiled into ~/.config/dconf/user, the keys
# given winning. tests/test-image-in-vm.sh puts it at
# /var/tmp/borshevik-user-dconf.sh. See
# @BorshevikWorkflow#components#test-image-in-vm#decisions#settings-without-bus
# in spec/.
#
#   borshevik-user-dconf.sh <user> <keyfile text>
set -euo pipefail

user="$1"
keys="$2"
home="$(getent passwd "$user" | cut -d: -f6)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chmod 0755 "$work"
mkdir "$work/keyfiles"

# the user's own values only: a profile naming the user database alone, since a
# plain dump would copy the system's defaults into it as well
printf 'user-db:user\n' >"$work/profile"
runuser -u "$user" -- env -i PATH="$PATH" HOME="$home" DCONF_PROFILE="$work/profile" \
    dconf dump / >"$work/keyfiles/0-held"
# compiled in name order, a later file's key replacing an earlier one's
printf '%s\n' "$keys" >"$work/keyfiles/1-given"
dconf compile "$work/user" "$work/keyfiles"

runuser -u "$user" -- mkdir -p "$home/.config/dconf"
install -o "$user" -g "$(id -gn "$user")" -m 0644 "$work/user" "$home/.config/dconf/user"
