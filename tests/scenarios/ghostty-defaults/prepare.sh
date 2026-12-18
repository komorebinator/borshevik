#!/usr/bin/env bash
# Before tester's login: makes tester an account with no Ghostty config, under either name,
# so borshevik-ghostty-defaults has to write one at the login. See
# @GhosttyApp#defaults-sync#vm-scenario in spec/.
set -euo pipefail

home="$(getent passwd tester | cut -d: -f6)"
for name in config.ghostty config; do
    rm -f "$home/.config/ghostty/$name"
    echo "removed $home/.config/ghostty/$name"
done
