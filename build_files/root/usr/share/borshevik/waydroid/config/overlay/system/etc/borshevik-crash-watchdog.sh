#!/system/bin/sh
# Written by borshevik-waydroid: zygote stopped or restarting means Android is
# coming back half-restarted; ask Waydroid to restart the whole container instead.
# An orderly shutdown or reboot stops zygote too, and is Android's to finish.
[ -n "$(getprop sys.powerctl)" ] && exit 0
record=/data/borshevik/crash-restarts
now=$(date +%s)
recent=
count=0
last=0
if [ -f "$record" ]; then
    while read -r t; do
        case "$t" in ''|*[!0-9]*) continue ;; esac
        [ $((now - t)) -lt 600 ] || continue
        recent="$recent$t
"
        count=$((count + 1))
        last=$t
    done < "$record"
fi
# One crash passes through stopping and restarting both: answer it once.
[ $((now - last)) -lt 60 ] && exit 0
if [ "$count" -ge 3 ]; then
    log -p w -t borshevik "zygote went down outside a shutdown; not restarting the container: three restarts in ten minutes"
    exit 0
fi
mkdir -p "${record%/*}"
chmod 0755 "${record%/*}"
printf '%s%s\n' "$recent" "$now" > "$record"
chmod 0644 "$record"
log -p w -t borshevik "zygote went down outside a shutdown; asking Waydroid to restart the container"
# The reboot transaction: the host runs lxc-stop and lxc-start, this script with it.
service call waydroidhardware 4 > /dev/null
