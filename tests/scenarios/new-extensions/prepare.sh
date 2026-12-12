#!/usr/bin/env bash
# Before tester's login: makes every extension the image ships new to tester, so
# borshevik-enable-new-extensions has to enable all of them at once in the
# running shell, and switches tester's extensions off as GNOME does after a
# failed shell, so it has to turn them back on too. See
# @Services#extension-autoenable#vm-scenario in spec/.
set -euo pipefail

home="$(getent passwd tester | cut -d: -f6)"
# written into tester's own dconf database, since tester is not logged in yet and
# the image has no private bus to run gsettings on; the user-db then overrides
# the image's default list
bash /var/tmp/borshevik-user-dconf.sh tester "[org/gnome/shell]
enabled-extensions=@as []
disabled-extensions=@as []
disable-user-extensions=true"
# reading needs no bus: dconf reads its databases directly
for key in enabled-extensions disabled-extensions disable-user-extensions; do
    echo "$key: $(runuser -u tester -- env -i PATH="$PATH" HOME="$home" gsettings get org.gnome.shell "$key")"
done
