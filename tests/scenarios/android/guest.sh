#!/usr/bin/env bash
# The android scenario, run inside the test VM as root after tester's login.
# See @WaydroidApp#vm-scenario in spec/. Unlike image-checks it changes the
# system: it cuts an install short, installs Android, removes it and installs
# it again, downloading a few GB on the way. Logs of the long steps go to
# /var/tmp/scenario-android/, which test-image-in-vm copies into the run
# directory.
set -u

user=tester
failed=0
ok()   { echo "ok android-$1"; }
fail() { echo "FAIL android-$1: $2"; failed=1; }

CONTROL=/usr/libexec/borshevik/borshevik-waydroid
ACCOUNTS=/usr/libexec/borshevik/borshevik-waydroid-accounts
MODULES=/usr/libexec/borshevik/borshevik-modules
STAMP=/var/lib/borshevik/waydroid-installed
ENTRY=/usr/local/share/applications/borshevik-android.desktop
APPS_ENTRY=/usr/local/share/applications/borshevik-android-apps.desktop
SETTINGS_ENTRY=/usr/local/share/applications/borshevik-android-settings.desktop
APK_ENTRY=/usr/local/share/applications/borshevik-apk-install.desktop
MIMEAPPS=/usr/local/share/applications/mimeapps.list
APK_MIME=application/vnd.android.package-archive
# A system-wide default of someone else's in the same mimeapps.list, which
# install and remove must leave as they found it.
FOREIGN_DEFAULT=text/x-borshevik-test=org.gnome.TextEditor.desktop
TIMER=borshevik-waydroid-update.timer
SERVICE=borshevik-waydroid-update.service
CONTAINER=waydroid-container.service
CONFIG=/usr/share/borshevik/waydroid/config/config.json
# launch: the wrapper `waydroid` on PATH is, the unit it applies the
# configuration through, and where control records the configuration applied
LAUNCH=/usr/libexec/borshevik/borshevik-waydroid-launch
CONFIGURE=borshevik-waydroid-configure.service
CONFIG_DIGEST=/var/lib/borshevik/waydroid-config
CHANNEL=file:///var/lib/borshevik/waydroid-ota
# control#busy: the scope systemd keeps while an operation runs
OPERATION_UNIT=borshevik-waydroid-operation.scope
logs=/var/tmp/scenario-android
mkdir -p "$logs"

uid="$(id -u "$user" 2>/dev/null)" || { echo "FAIL android-setup: no user $user"; exit 1; }
home="$(getent passwd "$user" | cut -d: -f6)"
as_user() {
    runuser -u "$user" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
        WAYLAND_DISPLAY=wayland-0 XDG_SESSION_TYPE=wayland "$@"
}

# runs a long command, keeping its output in a log; prints the tail on failure
logged() { # name, command...
    local name="$1"; shift
    "$@" >"$logs/$name.log" 2>&1
    local rc=$?
    echo "$rc" >"$logs/$name.rc"
    return "$rc"
}
tail_of() { tail -n 8 "$logs/$1.log" | tr '\n' ' ' | cut -c1-600; }

# Whether control#busy's scope is loaded, or running, asked without loading it
# (`systemctl show` of a name loads a stub unit for it).
operation_loaded() { systemctl list-units --all --plain --no-legend "$OPERATION_UNIT" 2>/dev/null | grep -q .; }
operation_active() { systemctl list-units --state=active --plain --no-legend "$OPERATION_UNIT" 2>/dev/null | grep -q .; }
# Waits for the scope to be unloaded: systemd collects it once its last process
# has exited.
operation_gone() { # seconds
    for _ in $(seq $(($1 * 10))); do
        operation_loaded || return 0
        sleep 0.1
    done
    return 1
}

session_running() { as_user waydroid status 2>/dev/null | grep -Eq '^Session:[[:space:]]*RUNNING'; }

wait_session() { # seconds
    for _ in $(seq $(($1 / 3))); do
        session_running && return 0
        sleep 3
    done
    return 1
}

# runs a JS snippet under gjs in tester's session, with a main loop so the
# modules' asynchronous Gio calls complete; prints the snippet's JSON result
gjs_as_user() { # name, module-body (must define: async function main())
    local file="$logs/$1.mjs"
    cat >"$file" <<EOF
import GLib from 'gi://GLib';
$2
const loop = new GLib.MainLoop(null, false);
let out = null;
main().then((r) => { out = r; })
    .catch((e) => { out = { error: String(e), stack: String(e?.stack ?? '') }; })
    .finally(() => loop.quit());
loop.run();
print(JSON.stringify(out));
EOF
    chmod 0644 "$file"
    as_user timeout 1800 gjs -m "$file" 2>"$logs/$1.err"
}

# The result is the last line of the snippet's output that is a JSON object:
# processes the modules start, such as `waydroid session start`, write to the
# same output (`[gbinder] Service manager /dev/binder has appeared`).
json() { # output, python expression over d
    python3 -c '
import json, sys
line = [l for l in sys.argv[1].splitlines() if l.startswith("{")][-1]
d = json.loads(line)
print(eval(sys.argv[2]))' "$1" "$2" 2>/dev/null
}

expected_bridge() {
    case "$(sed -n 's/^vendor_id[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo | head -n1)" in
        GenuineIntel) echo libhoudini.so ;;
        *)            echo libndk_translation.so ;;
    esac
}

# This machine's virtio GPU has no 3D, and Android's hardware rendering, which
# Waydroid picks for it, crashes SurfaceFlinger in a loop. Borshevik leaves the
# choice to Waydroid (control#rendering), so the scenario switches Android to
# software rendering itself, right after each install and before Android first
# starts: Waydroid's two properties into waydroid.cfg, applied by configure,
# which regenerates Android's properties and keeps them, writing only config's
# own. Checks first that install wrote no rendering of its own.
software_rendering_for_this_machine() { # suffix
    local s="$1" egl
    egl="$(sed -n 's/^ro\.hardware\.egl[[:space:]]*=[[:space:]]*//p' /var/lib/waydroid/waydroid.cfg | tail -n1)"
    [[ -z "$egl" ]] && ok "rendering-left-to-waydroid$s" \
        || fail "rendering-left-to-waydroid$s" "install wrote ro.hardware.egl=$egl into waydroid.cfg"
    python3 -c '
import configparser
path = "/var/lib/waydroid/waydroid.cfg"
cfg = configparser.ConfigParser()
cfg.optionxform = str
cfg.read(path)
if not cfg.has_section("properties"):
    cfg.add_section("properties")
cfg["properties"]["ro.hardware.gralloc"] = "default"
cfg["properties"]["ro.hardware.egl"] = "swiftshader"
with open(path, "w") as f:
    cfg.write(f)'
    if logged "software-rendering$s" "$CONTROL" configure; then
        ok "software-rendering$s"
    else
        fail "software-rendering$s" "configure failed: $(tail_of "software-rendering$s")"
    fi
}

# Android's user services in tester's user manager, beside the path unit that starts
# them, which is on in every GNOME session: prints what differs from `on` (running)
# or `off` (stopped), nothing when none does. A start the path unit set off is given
# a few seconds.
SESSION_PATH=borshevik-android.path
SESSION_UNITS=(borshevik-android-theme.service borshevik-android-keyboard.service borshevik-android-memory.service)
session_sync_state() { # on | off
    local unit problems="" state
    state="$(as_user systemctl --user is-enabled "$SESSION_PATH" 2>&1)"
    [[ "$state" == enabled ]] || problems+="$SESSION_PATH is $state; "
    as_user systemctl --user is-active -q "$SESSION_PATH" || problems+="$SESSION_PATH not active; "
    if [[ "$1" == on ]]; then
        for _ in $(seq 10); do
            as_user systemctl --user is-active -q "${SESSION_UNITS[@]}" && break
            sleep 1
        done
    fi
    for unit in "${SESSION_UNITS[@]}"; do
        if [[ "$1" == on ]]; then
            as_user systemctl --user is-active -q "$unit" \
                || problems+="$unit not running: $(as_user journalctl --user -u "$unit" -o cat -n 2 --no-pager | tr '\n' ' '); "
        else
            as_user systemctl --user is-active -q "$unit" && problems+="$unit running; "
        fi
    done
    echo -n "$problems"
}

# what an install must leave behind; used after both installs
check_installed() { # suffix
    local s="$1" version bridge
    version="$(cat "$STAMP" 2>/dev/null)"
    [[ "$version" =~ ^(11|13)$ ]] && ok "stamp$s" || fail "stamp$s" "stamp holds '${version}'"

    [[ "$(systemctl is-enabled "$CONTAINER" 2>&1)" == enabled && "$(systemctl is-active "$CONTAINER")" == active ]] \
        && ok "container$s" || fail "container$s" "$CONTAINER is $(systemctl is-enabled "$CONTAINER" 2>&1)/$(systemctl is-active "$CONTAINER")"

    [[ "$(systemctl is-enabled "$TIMER" 2>&1)" == enabled ]] && systemctl is-active -q "$TIMER" \
        && ok "timer$s" || fail "timer$s" "$TIMER is $(systemctl is-enabled "$TIMER" 2>&1) and $(systemctl is-active "$TIMER" 2>&1)"

    if firewall-cmd --permanent --zone=trusted --list-interfaces 2>/dev/null | grep -qw waydroid0; then
        ok "firewall$s"
    else
        fail "firewall$s" "waydroid0 is not in the permanent trusted zone"
    fi

    [[ -f "$ENTRY" && -f "$APPS_ENTRY" && -f "$SETTINGS_ENTRY" ]] && ok "entry$s" || fail "entry$s" "no $ENTRY, $APPS_ENTRY or $SETTINGS_ENTRY"

    # an icon named by its path is in the image: a missing one leaves the entry blank in the grid
    local entry icon missing=""
    for entry in "$ENTRY" "$APPS_ENTRY" "$SETTINGS_ENTRY"; do
        icon="$(sed -n 's/^Icon=//p' "$entry" 2>/dev/null | head -n 1)"
        [[ "$icon" == /* && ! -s "$icon" ]] && missing+="$icon, named by $entry; "
    done
    [[ -z "$missing" ]] && ok "entry-icons$s" || fail "entry-icons$s" "$missing"

    # APKs open in the installer while Android is installed
    local apk_default
    apk_default="$(as_user xdg-mime query default "$APK_MIME" 2>&1)"
    if [[ -f "$APK_ENTRY" && -f "$MIMEAPPS" && "$apk_default" == borshevik-apk-install.desktop ]] \
        && grep -qxF "$FOREIGN_DEFAULT" "$MIMEAPPS"; then
        ok "apk-entry$s"
    else
        fail "apk-entry$s" "entry $([[ -f "$APK_ENTRY" ]] && echo present || echo missing), mimeapps.list $([[ -f "$MIMEAPPS" ]] && echo present || echo missing), APKs open with '$apk_default', the other default $(grep -qxF "$FOREIGN_DEFAULT" "$MIMEAPPS" 2>/dev/null && echo kept || echo lost)"
    fi

    # market:// links open in Android's Play Store while Android is installed
    local market_default
    market_default="$(as_user xdg-mime query default x-scheme-handler/market 2>/dev/null)"
    [[ "$market_default" == borshevik-android-market.desktop ]] && ok "market-entry$s" \
        || fail "market-entry$s" "market:// links open with '$market_default'"

    bridge="$(cat /var/lib/waydroid/waydroid.cfg /var/lib/waydroid/waydroid_base.prop 2>/dev/null |
        sed -n 's/^ro\.dalvik\.vm\.native\.bridge[[:space:]]*=[[:space:]]*//p' | tail -n1)"
    [[ "$bridge" == "$(expected_bridge)" ]] && ok "translation$s" \
        || fail "translation$s" "native bridge is '$bridge', expected $(expected_bridge) for this CPU"

    if find /var/lib/waydroid/overlay -iname '*GmsCore*' -o -iname '*Phonesky*' 2>/dev/null | grep -q .; then
        fail "no-microg$s" "microG is in /var/lib/waydroid/overlay"
    else
        ok "no-microg$s"
    fi

    # waydroid.cfg follows Borshevik's channel and records the approved pair
    local problems
    problems="$(python3 - "$CONFIG" "$CHANNEL" <<'EOF'
import configparser, json, sys
images = json.load(open(sys.argv[1]))["images"]
channel = sys.argv[2]
cfg = configparser.ConfigParser()
cfg.read("/var/lib/waydroid/waydroid.cfg")
w = cfg["waydroid"]
want = {
    "system_ota": f"{channel}/system/lineage/waydroid_x86_64/{images['system']['romtype']}.json",
    "vendor_ota": f"{channel}/vendor/waydroid_x86_64/{images['vendor']['romtype']}.json",
    "system_datetime": str(images["system"]["datetime"]),
    "vendor_datetime": str(images["vendor"]["datetime"]),
}
print("; ".join(f"{k} is {w.get(k)!r}, not {v!r}" for k, v in want.items() if w.get(k) != v))
EOF
)"
    [[ -z "$problems" ]] && ok "approved-images$s" || fail "approved-images$s" "$problems"

    # config.json's properties in waydroid.cfg, from which Waydroid builds
    # Android's when a session starts
    problems=""
    while IFS='=' read -r key value; do
        grep -Eqx "${key//./\\.}[[:space:]]*=[[:space:]]*${value}" /var/lib/waydroid/waydroid.cfg \
            || problems+="${key}=${value} not in waydroid.cfg; "
    done < <(config_properties)
    [[ -z "$problems" ]] && ok "properties$s" || fail "properties$s" "$problems"

    [[ -f /var/lib/waydroid/overlay/system/etc/init/borshevik.rc && -f /var/lib/waydroid/overlay/system/etc/borshevik-defaults.sh ]] \
        && ok "first-boot$s" || fail "first-boot$s" "borshevik.rc or borshevik-defaults.sh missing from the overlay"
    [[ -f /var/lib/waydroid/overlay/system/etc/init/borshevik-google.rc && -f /var/lib/waydroid/overlay/system/etc/borshevik-google.sh ]] \
        && ok "google-watch$s" || fail "google-watch$s" "borshevik-google.rc or borshevik-google.sh missing from the overlay"
    [[ -f /var/lib/waydroid/overlay/system/etc/init/borshevik-crash-watchdog.rc && -f /var/lib/waydroid/overlay/system/etc/borshevik-crash-watchdog.sh ]] \
        && ok "crash-watchdog$s" || fail "crash-watchdog$s" "borshevik-crash-watchdog.rc or borshevik-crash-watchdog.sh missing from the overlay"
    [[ -f /var/lib/waydroid/overlay/system/etc/init/borshevik-orphan-reaper.rc && -f /var/lib/waydroid/overlay/system/etc/borshevik-orphan-reaper.sh ]] \
        && ok "orphan-reaper$s" || fail "orphan-reaper$s" "borshevik-orphan-reaper.rc or borshevik-orphan-reaper.sh missing from the overlay"

    # config.json's lxc lines in the container's LXC configuration, which
    # Waydroid wrote afresh during install
    problems=""
    while IFS=$'\t' read -r key value; do
        grep -Fqx "$key = $value" /var/lib/waydroid/lxc/waydroid/config \
            || problems+="'$key = $value' not in the LXC config ($(grep -E "^[[:space:]]*${key//./\\.}[[:space:]]*=" /var/lib/waydroid/lxc/waydroid/config | head -1)); "
    done < <(python3 -c 'import json, sys
for k, v in json.load(open(sys.argv[1])).get("lxc", {}).items(): print(f"{k}\t{v}")' /usr/share/borshevik/waydroid/config/config.json)
    [[ -z "$problems" ]] && ok "lxc-config$s" || fail "lxc-config$s" "$problems"

    # Fedora's kernel builds hid-playstation, so the DualSense's layout is
    # copied without the kernel config check Android cannot pass
    local kl=/var/lib/waydroid/overlay/system/usr/keylayout/Vendor_054c_Product_0ce6.kl
    if ! grep -qE '^CONFIG_HID_PLAYSTATION=(y|m)$' "/usr/lib/modules/$(uname -r)/config"; then
        fail "keylayouts$s" "this kernel does not build hid-playstation"
    elif [[ ! -f "$kl" ]]; then
        fail "keylayouts$s" "$kl missing"
    elif grep -q '^requires_kernel_config' "$kl" || ! grep -q '^key 0x130' "$kl"; then
        fail "keylayouts$s" "$kl is not the DualSense layout without its check"
    else
        ok "keylayouts$s"
    fi

    # every root config.json distrusts is in the approved image, so each has a
    # whiteout (a 0:0 character device) in the overlay
    local cas=/var/lib/waydroid/overlay/system/etc/security/cacerts whiteouts expected
    whiteouts="$(find "$cas" -maxdepth 1 -type c 2>/dev/null | while read -r f; do
        [[ "$(stat -c '%t:%T' "$f")" == 0:0 ]] && echo x; done | wc -l)"
    expected="$(python3 -c 'import json, sys; print(len(json.load(open(sys.argv[1])).get("distrusted_certificates", [])))' "$CONFIG")"
    [[ "$whiteouts" == "$expected" ]] && ok "distrusted-cas$s" \
        || fail "distrusted-cas$s" "$whiteouts whiteouts in $cas, config.json distrusts $expected"

    operation_gone 10 && ok "not-busy$s" \
        || fail "not-busy$s" "$OPERATION_UNIT still loaded: $(systemctl list-units --all --plain --no-legend "$OPERATION_UNIT"; systemd-cgls --no-pager -u "$OPERATION_UNIT" 2>&1 | head -10)"

    local status
    status="$(as_user "$CONTROL" config-status 2>&1)"
    [[ "$status" == current ]] && ok "config-current$s" || fail "config-current$s" "config-status answers '$status'"
    # the same answer in every locale: the digest is written in the system's and
    # compared in the asking user's, and collations order some names differently
    local loc answers=""
    for loc in C en_US.UTF-8; do answers+="$loc: $(LC_ALL=$loc as_user "$CONTROL" config-status 2>&1); "; done
    [[ "$answers" == "C: current; en_US.UTF-8: current; " ]] && ok "config-current-any-locale$s" \
        || fail "config-current-any-locale$s" "$answers"
    [[ "$(readlink /usr/local/bin/waydroid)" == "$LAUNCH" ]] && ok "launch-link$s" \
        || fail "launch-link$s" "/usr/local/bin/waydroid is '$(readlink /usr/local/bin/waydroid)', not a link to $LAUNCH"
    # tester's session began before Android was installed: the path unit started
    # the services there as the stamp appeared
    local problems
    problems="$(session_sync_state on)"
    [[ -z "$problems" ]] && ok "session-sync$s" || fail "session-sync$s" "$problems"
    # and at a login with Android installed, as after an update: the path unit and
    # the services stopped, then GNOME's session target started again, as a login
    # starts it, which starts what it wants that is not running
    as_user systemctl --user stop "$SESSION_PATH" borshevik-android.target
    local running
    running="$(as_user systemctl --user is-active "${SESSION_UNITS[@]}" | grep -cx active)"
    problems=""
    [[ "$running" -eq 0 ]] || problems="$running of the services still running after the stop; "
    as_user systemctl --user start gnome-session@gnome.target
    problems+="$(session_sync_state on)"
    [[ -z "$problems" ]] && ok "session-sync-at-login$s" || fail "session-sync-at-login$s" "$problems"
}

# What remove's system part takes away, and a failed install too: prints what
# is still there, nothing when all of it is gone.
system_part_gone() {
    local problems="" market_default
    [[ -e "$STAMP" ]] && problems+="stamp left; "
    [[ -e "$CONFIG_DIGEST" ]] && problems+="$CONFIG_DIGEST left; "
    problems+="$(session_sync_state off)"
    [[ -e /var/lib/waydroid ]] && problems+="/var/lib/waydroid left; "
    [[ -e /var/lib/borshevik/waydroid-ota ]] && problems+="/var/lib/borshevik/waydroid-ota left; "
    [[ -e "$ENTRY" || -e "$APPS_ENTRY" || -e "$SETTINGS_ENTRY" ]] && problems+="an Android entry left; "
    [[ -e "$APK_ENTRY" ]] && problems+="the APK entry left; "
    grep -qF "${APK_MIME}=" "$MIMEAPPS" 2>/dev/null && problems+="the APK association left in mimeapps.list; "
    grep -qxF "$FOREIGN_DEFAULT" "$MIMEAPPS" 2>/dev/null || problems+="the other default in mimeapps.list lost; "
    [[ "$(as_user xdg-mime query default "$APK_MIME" 2>&1)" == borshevik-apk-install.desktop ]] && problems+="APKs still open in the installer; "
    [[ -e /usr/local/share/applications/borshevik-android-market.desktop ]] && problems+="the market:// entry left; "
    market_default="$(as_user xdg-mime query default x-scheme-handler/market 2>/dev/null)"
    [[ -n "$market_default" ]] && problems+="market:// links still open with '$market_default'; "
    grep -qF "x-scheme-handler/market=" "$MIMEAPPS" 2>/dev/null && problems+="the market:// association left in mimeapps.list; "
    [[ "$(systemctl is-enabled "$TIMER" 2>&1)" == disabled ]] || problems+="$TIMER still $(systemctl is-enabled "$TIMER" 2>&1); "
    systemctl is-active -q "$TIMER" && problems+="$TIMER still active; "
    [[ "$(systemctl is-enabled "$CONTAINER" 2>&1)" == disabled ]] || problems+="$CONTAINER still $(systemctl is-enabled "$CONTAINER" 2>&1); "
    systemctl is-active -q "$CONTAINER" && problems+="$CONTAINER still active; "
    firewall-cmd --permanent --zone=trusted --list-interfaces 2>/dev/null | grep -qw waydroid0 && problems+="waydroid0 still trusted; "
    printf '%s' "$problems"
}

# Runs control in a process group of its own and, once <ready> holds, sends
# SIGTERM to the whole group, as a logout or a shutdown does, then waits until
# every process in it has ended. Sets cut_rc to control's exit status and
# cut_in_time to 1 when control was still running at the signal. <ready> may
# use $pgid, the group's id.
cut_short() { # log name, ready (a command), control's arguments...
    local name="$1" ready="$2" pid pgid
    shift 2
    cut_rc="" cut_in_time=""
    setsid "$CONTROL" "$@" >"$logs/$name.log" 2>&1 < /dev/null &
    pid=$!
    pgid="$pid"
    for _ in $(seq 2400); do
        kill -0 "$pid" 2>/dev/null || break
        if eval "$ready"; then
            kill -0 "$pid" 2>/dev/null && cut_in_time=1
            kill -TERM -- "-$pid" 2>/dev/null
            break
        fi
        sleep 0.05
    done
    wait "$pid"
    cut_rc=$?
    for _ in $(seq 120); do
        pgrep -g "$pid" >/dev/null || break
        sleep 0.5
    done
    echo "$cut_rc" >"$logs/$name.rc"
}

config_properties() {
    python3 -c 'import json, sys; [print(f"{k}={v}") for k, v in json.load(open(sys.argv[1]))["properties"].items()]' "$CONFIG"
}

# --- 1. a machine without Android -------------------------------------------
problems=""
[[ -e "$STAMP" ]] && problems+="stamp exists; "
[[ "$(systemctl is-enabled "$TIMER" 2>&1)" == disabled ]] || problems+="$TIMER is $(systemctl is-enabled "$TIMER" 2>&1); "
systemctl is-active -q "$TIMER" && problems+="$TIMER is active; "
[[ "$(systemctl is-enabled "$CONTAINER" 2>&1)" == disabled ]] || problems+="$CONTAINER is $(systemctl is-enabled "$CONTAINER" 2>&1); "
systemctl is-active -q "$CONTAINER" && problems+="$CONTAINER is active; "
problems+="$(session_sync_state off)"
[[ -e "$ENTRY" || -e "$APPS_ENTRY" || -e "$SETTINGS_ENTRY" ]] && problems+="an Android entry exists; "
[[ -e "$APK_ENTRY" || -e "$MIMEAPPS" ]] && problems+="the APK entry or its mimeapps.list exists; "
grep -qx 'NoDisplay=true' /usr/share/applications/Waydroid.desktop || problems+="the package's Waydroid entry is not hidden; "
grep -q '^MimeType=' /usr/share/applications/waydroid.app.install.desktop && problems+="the package's APK installer still takes APKs; "
[[ "$(as_user xdg-mime query default "$APK_MIME" 2>&1)" == borshevik-apk-install.desktop ]] && problems+="APKs open in the installer without Android; "
market_default="$(as_user xdg-mime query default x-scheme-handler/market 2>/dev/null)"
[[ -n "$market_default" ]] && problems+="market:// links open with '$market_default' without Android; "
[[ -z "$problems" ]] && ok clean || fail clean "$problems"
mkdir -p "$(dirname "$MIMEAPPS")"
printf '[Default Applications]\n%s\n' "$FOREIGN_DEFAULT" > "$MIMEAPPS"

if out="$(/usr/lib/borshevik/waydroid_script/venv/bin/python3 -c 'import tqdm, requests, InquirerPy' 2>&1)"; then
    ok waydroid-script
else
    fail waydroid-script "$out"
fi

rendering="$(as_user "$CONTROL" rendering 2>&1)"
[[ "$rendering" == hardware || "$rendering" == software ]] && ok "rendering ($rendering, as $user)" \
    || fail rendering "answered '$rendering'"

status="$(as_user "$CONTROL" config-status 2>&1)"
[[ "$status" == not-installed ]] && ok config-not-installed || fail config-not-installed "config-status answers '$status'"

# the launch wrapper is `waydroid` on PATH from the first boot, and without
# Android only hands commands over
problems=""
[[ "$(readlink /usr/local/bin/waydroid)" == "$LAUNCH" ]] || problems+="/usr/local/bin/waydroid is '$(readlink /usr/local/bin/waydroid)'; "
[[ "$(as_user bash -c 'command -v waydroid')" == /usr/local/bin/waydroid ]] || problems+="$user finds '$(as_user bash -c 'command -v waydroid')' on PATH; "
through="$(as_user waydroid status 2>&1; echo "exit $?")"
direct="$(as_user /usr/bin/waydroid status 2>&1; echo "exit $?")"
[[ "$through" == "$direct" ]] || problems+="waydroid status through the wrapper gave '$through', directly '$direct'; "
[[ -z "$problems" ]] && ok launch-without-android || fail launch-without-android "$problems"

# --- 2. the dispatcher refuses what is not in its table ---------------------
out="$("$MODULES" prepare bogus 2>&1)"; rc=$?
if [[ "$rc" -eq 2 && "$out" != *"::module"* && ! -e "$STAMP" ]]; then
    ok modules-refuse
else
    fail modules-refuse "exit $rc: $out"
fi

# --- 3. an install cut short -------------------------------------------------
# A logout or shutdown while waydroid init is downloading Android: the install
# undoes what it had done, ends with the signal's status rather than a success,
# and its scope (control#busy) goes with it, so the install that follows runs.
cut_short install-cut '{ pgrep -g "$pgid" -f "bin/waydroid init" >/dev/null && sleep 5; }' install
problems="$(system_part_gone)"
[[ -n "$cut_in_time" ]] || problems+="install ended on its own before it could be cut short; "
[[ "$cut_rc" -eq 143 ]] || problems+="exit $cut_rc, not 143 (SIGTERM): $(tail_of install-cut); "
operation_gone 60 || problems+="$OPERATION_UNIT still loaded after the install ended; "
[[ -z "$problems" ]] && ok install-cut-short || fail install-cut-short "$problems"

# --- 4. install as the App Manager does --------------------------------------
# through pkexec, which tells the install who asked
logged prepare env PKEXEC_UID="$uid" "$MODULES" prepare android; rc=$?
if [[ "$rc" -eq 0 ]] && grep -qx '::module android' "$logs/prepare.log" \
    && grep -qx '::result android ok' "$logs/prepare.log"; then
    ok modules-prepare
else
    fail modules-prepare "exit $rc: $(tail_of prepare)"
fi

software_rendering_for_this_machine ""

# --- 5. what the install left -------------------------------------------------
check_installed ""

# --- 6. the Image Manager's waydroid.js --------------------------------------
res="$(gjs_as_user image-manager "
import * as w from 'file:///usr/share/borshevik-image-manager/waydroid.js';
async function main() {
    const s = w.isInstalled();
    const image = w.readImage();
    const update = await w.checkForUpdate(image);
    const hardware = await w.hasHardwareRendering();
    const signedIn = await w.signedInLocally();
    return { s, image, update, hardware, signedIn };
}")"
# Android has not started yet: no sign-in flag, so signedInLocally says false;
# and the tool control's google reads with says "nothing yet" the way it is meant to.
"$ACCOUNTS" android-id /nonexistent >/dev/null 2>&1; rc=$?
[[ "$rc" -eq 3 ]] && ok accounts-no-id || fail accounts-no-id "android-id on no database exited $rc, not 3"
as_user "$ACCOUNTS" google-account /nonexistent >/dev/null 2>&1; rc=$?
[[ "$rc" -eq 2 ]] && ok accounts-unreadable || fail accounts-unreadable "google-account on no database exited $rc, not 2"
if [[ "$(json "$res" "d.get('s', {}).get('installed') is True and d['s']['version'] == open('$STAMP').read().strip() and (d['image'] or {}).get('systemTime', 0) > 0 and (d['image'] or {}).get('vendorTime', 0) > 0 and d['update'].get('available') is False and isinstance(d['hardware'], bool) and d.get('signedIn', 'missing') is False")" == True ]]; then
    ok image-manager-js
else
    fail image-manager-js "${res:-no output} $(head -c 300 "$logs/image-manager.err")"
fi

# --- 7. the APK installer's install.js, as tester ------------------------------
# An APK of its own rather than one from a list: F-Droid's client, pinned. F-Droid
# moves old builds to its archive after a while; then pin the current one (its
# suggestedVersionCode, from https://f-droid.org/api/v1/packages/org.fdroid.fdroid).
apk="$logs/fdroid.apk"
if curl -sfL -o "$apk" https://f-droid.org/repo/org.fdroid.fdroid_1023052.apk \
    && [[ "$(sha256sum "$apk" | cut -d' ' -f1)" == 985f5181d48bb6bafd54083a048b391271e0ab28385881cc41294fb01a222762 ]]; then
    chmod 0644 "$apk"
    echo "not an APK" > "$logs/not-an.apk"; chmod 0644 "$logs/not-an.apk"
    res="$(gjs_as_user apk-installer "
import * as a from 'file:///usr/share/borshevik/waydroid/apk-installer/install.js';
async function main() {
    const apk = await a.readApk('$apk');
    let refused = false;
    try { await a.readApk('$logs/not-an.apk'); } catch { refused = true; }
    const stages = [];
    const r = await a.installApk('$apk', apk.package, (s) => stages.push(s));
    const present = (await a.installedPackages()).has(apk.package);
    return { apk, refused, stages, r, present };
}")"
    if [[ "$(json "$res" "d['apk']['package'] == 'org.fdroid.fdroid' and d['refused'] and d['present'] and d['r']['updated'] is False")" == True ]]; then
        ok "apk-installer ($(json "$res" "' → '.join(d['stages'])"))"
    else
        fail apk-installer "${res:-no output} $(head -c 300 "$logs/apk-installer.err")"
    fi
    as_user waydroid session stop >/dev/null 2>&1
    for _ in $(seq 20); do session_running || break; sleep 3; done
else
    fail apk-installer "could not download the pinned F-Droid APK, or its checksum differs"
fi

# While a session runs: the GAPPS image's Google packages, and the ID to
# register the device with, once Android has had time to check in with Google.
booted() { # seconds
    for _ in $(seq $(($1 / 3))); do
        [[ "$(as_user timeout 10 waydroid prop get sys.boot_completed 2>/dev/null)" == 1 ]] && return 0
        sleep 3
    done
    return 1
}

# Waydroid's hwcomposer sometimes aborts at start (waydroid/waydroid#2085) and
# can come back without registering, leaving Android waiting for good: one
# session restart, said in the report; a second failure is a FAIL.
android_session_checks() {
    local packages missing="" id rc
    if booted 180; then
        ok android-boot
    else
        as_user waydroid session stop >/dev/null 2>&1
        sleep 5
        as_user setsid waydroid session start >"$logs/session-retry.log" 2>&1 < /dev/null &
        if wait_session 180 && booted 180; then
            ok "android-boot (after a session restart: hwcomposer race, waydroid/waydroid#2085)"
        else
            fail android-boot "Android did not finish booting, a session restart included"
        fi
    fi
    local problems="" key value got
    while IFS='=' read -r key value; do
        got="$(as_user timeout 10 waydroid prop get "$key" 2>/dev/null)"
        [[ "$got" == "$value" ]] || problems+="$key is '$got', not '$value'; "
    done < <(config_properties)
    [[ -z "$problems" ]] && ok android-properties || fail android-properties "$problems"

    # the first-boot service applies config.json's android_settings once
    for _ in $(seq 20); do
        [[ "$(as_user timeout 10 waydroid prop get persist.borshevik.defaults 2>/dev/null)" == 1 ]] && break
        sleep 3
    done
    problems=""
    while read -r namespace key value; do
        got="$(timeout 20 lxc-attach -P /var/lib/waydroid/lxc -n waydroid --clear-env -v PATH=/system/bin:/system/xbin \
            -- /system/bin/settings get "$namespace" "$key" 2>/dev/null | tr -d '\r')"
        [[ "$got" == "$value" ]] || problems+="$namespace $key is '$got', not '$value'; "
    done < <(python3 -c 'import json, sys
for ns, kv in json.load(open(sys.argv[1])).get("android_settings", {}).items():
    for k, v in kv.items(): print(ns, k, v)' "$CONFIG")
    [[ -z "$problems" ]] && ok android-settings || fail android-settings "$problems"

    # the roots whited out in the overlay are gone from the trust store Android
    # itself sees, which only holds once overlayfs honours the whiteouts
    problems=""
    local f name
    for f in /var/lib/waydroid/overlay/system/etc/security/cacerts/*; do
        [[ -c "$f" ]] || continue
        name="$(basename "$f")"
        timeout 20 lxc-attach -P /var/lib/waydroid/lxc -n waydroid --clear-env -v PATH=/system/bin:/system/xbin \
            -- /system/bin/ls "/system/etc/security/cacerts/$name" >/dev/null 2>&1 \
            && problems+="$name still in Android's trust store; "
    done
    [[ -z "$problems" ]] && ok android-distrusted-cas || fail android-distrusted-cas "$problems"

    # theme-sync hands Android GNOME's colours and the theme service applies
    # them, also when the accent changes while Android runs. The install
    # started it in tester's session (step 4).
    theme_applied() { # colour, night (yes|no)
        local palette night
        for _ in $(seq 30); do
            palette="$(timeout 20 lxc-attach -P /var/lib/waydroid/lxc -n waydroid --clear-env -v PATH=/system/bin:/system/xbin \
                -- /system/bin/settings get secure theme_customization_overlay_packages 2>/dev/null | tr -d '\r')"
            night="$(timeout 20 lxc-attach -P /var/lib/waydroid/lxc -n waydroid --clear-env -v PATH=/system/bin:/system/xbin \
                -- /system/bin/cmd uimode night 2>/dev/null | tr -d '\r')"
            [[ "$palette" == *"\"android.theme.customization.system_palette\":\"$1\""* && "$night" == *"Night mode: $2"* ]] && return 0
            sleep 2
        done
        echo "palette '$palette', '$night'"
        return 1
    }
    local accent scheme
    accent="$(as_user gsettings get org.gnome.desktop.interface accent-color)"
    scheme="$(as_user gsettings get org.gnome.desktop.interface color-scheme)"
    as_user gsettings set org.gnome.desktop.interface accent-color blue
    as_user gsettings set org.gnome.desktop.interface color-scheme prefer-dark
    if got="$(theme_applied 3584e4 yes)"; then ok theme-sync; else fail theme-sync "blue and dark not applied: $got"; fi
    as_user gsettings set org.gnome.desktop.interface accent-color teal
    as_user gsettings set org.gnome.desktop.interface color-scheme default
    if got="$(theme_applied 2190a4 no)"; then ok theme-sync-change; else fail theme-sync-change "teal and light not applied: $got"; fi
    as_user gsettings set org.gnome.desktop.interface accent-color "${accent//\'/}"
    as_user gsettings set org.gnome.desktop.interface color-scheme "${scheme//\'/}"

    # keyboard-sync hands Android the layout GNOME types in, and the keyboard
    # service makes it the current layout of Waydroid's keyboard, read back
    # through InputManager (getCurrentKeyboardLayoutForInputDevice, transaction 17)
    keyboard_applied() { # Android's layout name
        local current
        for _ in $(seq 30); do
            current="$(timeout 20 lxc-attach -P /var/lib/waydroid/lxc -n waydroid --clear-env -v PATH=/system/bin:/system/xbin \
                -- /system/bin/service call input 17 i32 1 s16 vendor:1,product:1 i32 1 i32 1 2>/dev/null \
                | grep -o "'[^']*'" | tr -d "'\n." | grep -o 'keyboard_layout_[a-z_]*')"
            [[ "$current" == "keyboard_layout_$1" ]] && return 0
            sleep 2
        done
        echo "Android's layout '${current:-none}'"
        return 1
    }
    choose_layout() { # GNOME's sources, the current one first (mru-sources)
        as_user gsettings set org.gnome.desktop.input-sources sources "$1"
        as_user gsettings set org.gnome.desktop.input-sources mru-sources "$2"
    }
    local sources mru
    sources="$(as_user gsettings get org.gnome.desktop.input-sources sources)"
    mru="$(as_user gsettings get org.gnome.desktop.input-sources mru-sources)"
    choose_layout "[('xkb', 'us'), ('xkb', 'ru')]" "[('xkb', 'ru'), ('xkb', 'us')]"
    if got="$(keyboard_applied russian)"; then ok keyboard-sync; else fail keyboard-sync "ru chosen, russian not applied: $got"; fi
    choose_layout "[('xkb', 'us'), ('xkb', 'ru')]" "[('xkb', 'us'), ('xkb', 'ru')]"
    if got="$(keyboard_applied english_us)"; then ok keyboard-sync-switch; else fail keyboard-sync-switch "us chosen, english_us not applied: $got"; fi
    choose_layout "[('xkb', 'us'), ('xkb', 'ru')]" "[('xkb', 'ru'), ('xkb', 'us')]"
    keyboard_applied russian >/dev/null
    choose_layout "[('xkb', 'us'), ('xkb', 'am')]" "[('xkb', 'am'), ('xkb', 'us')]"
    if got="$(keyboard_applied english_us)"; then ok keyboard-sync-unknown; else fail keyboard-sync-unknown "am chosen, english_us not applied: $got"; fi

    # Neither hands anything to Android asleep: `waydroid prop set` would thaw the
    # frozen container for an instant. What changed meanwhile reaches it as it wakes.
    # memory-guard is stopped meanwhile: it stops a sleeping Android whenever memory runs
    # short, which a blip in the test machine can make, and has checks of its own below.
    local events=/sys/fs/cgroup/lxc.payload.waydroid/cgroup.events mark thaws
    as_user systemctl --user stop borshevik-android-memory.service
    as_user gsettings set org.gnome.desktop.interface accent-color teal
    as_user gsettings set org.gnome.desktop.interface color-scheme default
    choose_layout "[('xkb', 'us'), ('xkb', 'ru')]" "[('xkb', 'us'), ('xkb', 'ru')]"
    keyboard_applied english_us >/dev/null
    theme_applied 2190a4 no >/dev/null
    mark="$(wc -l </var/lib/waydroid/waydroid.log)"
    waydroid container freeze >/dev/null 2>&1
    # switched back and forth, as a user switches through a night: each a hand-over
    # that would have thawed Android, and only the last to reach it
    for current in ru us ru us ru; do
        if [[ "$current" == ru ]]; then
            choose_layout "[('xkb', 'us'), ('xkb', 'ru')]" "[('xkb', 'ru'), ('xkb', 'us')]"
        else
            choose_layout "[('xkb', 'us'), ('xkb', 'ru')]" "[('xkb', 'us'), ('xkb', 'ru')]"
        fi
        sleep 1
    done
    as_user gsettings set org.gnome.desktop.interface accent-color orange
    sleep 1
    as_user gsettings set org.gnome.desktop.interface accent-color purple
    sleep 10
    thaws="$(tail -n +$((mark + 1)) /var/lib/waydroid/waydroid.log | grep -c lxc-unfreeze)"
    if grep -qx 'frozen 1' "$events" && [[ "$thaws" == 0 ]]; then ok sync-leaves-sleep
    else fail sync-leaves-sleep "$(grep frozen "$events"), $thaws thaws since the freeze"; fi
    waydroid container unfreeze >/dev/null 2>&1
    if got="$(keyboard_applied russian)"; then ok keyboard-sync-asleep; else fail keyboard-sync-asleep "ru chosen asleep, russian not applied after waking: $got"; fi
    if got="$(theme_applied 9141ac no)"; then ok theme-sync-asleep; else fail theme-sync-asleep "purple chosen asleep, not applied after waking: $got"; fi
    as_user systemctl --user start borshevik-android-memory.service
    as_user gsettings set org.gnome.desktop.interface accent-color "${accent//\'/}"
    as_user gsettings set org.gnome.desktop.interface color-scheme "${scheme//\'/}"
    choose_layout "$sources" "$mru"

    # every package, not `waydroid app list`, which shows only those with a
    # launcher, and Google Play Services has none
    packages="$(timeout 20 lxc-attach -P /var/lib/waydroid/lxc -n waydroid --clear-env -v PATH=/system/bin:/system/xbin \
        -- /system/bin/pm list packages 2>/dev/null | tr -d '\r')"
    for p in com.google.android.gms com.google.android.gsf com.android.vending; do
        grep -qx "package:$p" <<<"$packages" || missing+="$p "
    done
    [[ -z "$missing" ]] && ok google-packages || fail google-packages "not in Android: $missing"

    local status
    for _ in $(seq 20); do
        status="$(env PKEXEC_UID="$uid" "$CONTROL" google 2>"$logs/google.err")"; rc=$?
        [[ "$rc" -eq 3 ]] || break
        sleep 6
    done
    id="$(sed -n 's/^android_id=//p' <<<"$status")"
    if [[ "$rc" -eq 0 && "$id" =~ ^[0-9]+$ ]] && grep -qx 'google_account=no' <<<"$status"; then
        ok "google ($id, no account)"
    elif [[ "$rc" -eq 3 ]]; then
        ok "google (not checked in with Google yet)"
    else
        fail google "exit $rc, printed '$status': $(head -c 300 "$logs/google.err")"
    fi

    # The sign-in watch runs inside Android and, the test machine having no
    # Google account, keeps looking; no flag, so the Image Manager reads false.
    local watch flag
    watch="$(timeout 20 lxc-attach -P /var/lib/waydroid/lxc -n waydroid --clear-env -v PATH=/system/bin:/system/xbin \
        -- /system/bin/getprop init.svc.borshevik_google 2>/dev/null | tr -d '\r')"
    flag="$(getent passwd "$user" | cut -d: -f6)/.local/share/waydroid/data/borshevik/google-signed-in"
    if [[ "$watch" == running && ! -e "$flag" ]]; then
        ok "google-watch-running"
    else
        fail google-watch-running "borshevik_google is '$watch', flag $([[ -e "$flag" ]] && echo present || echo absent)"
    fi

    # Waydroid freezes the container while Android sleeps, and a command
    # attached to a frozen one never runs, so each is preceded by a thaw.
    in_android() {
        [[ "$(lxc-info -P /var/lib/waydroid/lxc -n waydroid -sH 2>/dev/null)" == FROZEN ]] \
            && lxc-unfreeze -P /var/lib/waydroid/lxc -n waydroid
        timeout 20 lxc-attach -P /var/lib/waydroid/lxc -n waydroid --clear-env -v PATH=/system/bin:/system/xbin -- "$@"
    }

    # control#orphan-reaper: an app's cgroup still holding a process after
    # Zygote said the app's process exited has that process killed. Android's
    # apps must have cgroups at all first, which the LXC config's writable
    # cgroup tree allows. The dead app is staged: a cgroup of an app's uid for
    # a pid no process has, a sleep in it, and Zygote's line written for that
    # pid. A real app dying beside a plain child would have Android clean its
    # cgroup up itself; only a child holding the app's binder stops that.
    local app_groups fake_pid fake_group sleeper reaped=""
    app_groups="$(in_android /system/bin/sh -c 'ls -d /sys/fs/cgroup/uid_1[0-9][0-9][0-9][0-9]/pid_* 2>/dev/null | wc -l' | tr -d '\r')"
    if [[ "${app_groups:-0}" -gt 0 ]]; then
        ok "app-cgroups ($app_groups)"
    else
        fail app-cgroups "Android's apps have no cgroups of their own (is the cgroup tree writable?)"
    fi
    fake_pid=4000000
    while in_android /system/bin/sh -c "[ -e /proc/$fake_pid ]"; do fake_pid=$((fake_pid + 1)); done
    fake_group="/sys/fs/cgroup/uid_10999/pid_$fake_pid"
    sleeper="$(in_android /system/bin/sh -c "mkdir -p $fake_group && { sleep 600 </dev/null >/dev/null 2>&1 & echo \$! > $fake_group/cgroup.procs; echo \$!; }" | tr -d '\r')"
    if [[ ! "$sleeper" =~ ^[0-9]+$ ]] || ! in_android /system/bin/grep -qx "$sleeper" "$fake_group/cgroup.procs"; then
        fail orphan-reaper-kills "could not put a process into $fake_group ('$sleeper')"
    else
        in_android /system/bin/log -p i -t Zygote "Process $fake_pid exited due to signal 9 (Killed)"
        for _ in $(seq 10); do
            in_android /system/bin/sh -c "[ -e /proc/$sleeper ]" || { reaped=1; break; }
            sleep 1
        done
        if [[ -n "$reaped" ]]; then
            ok orphan-reaper-kills
        else
            { in_android /system/bin/getprop init.svc.borshevik_orphan_reaper
              in_android /system/bin/logcat -d -b main -s Zygote:I borshevik:W | tail -20
            } >"$logs/orphan-reaper.txt" 2>&1
            fail orphan-reaper-kills "the process left in $fake_group is still alive ten seconds after Zygote's line (see orphan-reaper.txt)"
            in_android /system/bin/kill -9 "$sleeper" 2>/dev/null
        fi
    fi
    in_android /system/bin/rmdir "$fake_group" "${fake_group%/*}" 2>/dev/null

    # Last, as it restarts Android: a SurfaceFlinger crash, as in Waydroid's,
    # makes control#crash-watchdog restart the whole container rather than leave
    # Android half-restarted without display, input or network.
    local init_before init_after sf gateway record answered="" problems="" entries_before last wait_s
    record="$home/.local/share/waydroid/data/borshevik/crash-restarts"
    # The watchdog answers a crash once, staying quiet for a minute after a
    # restart, since one crash passes through stopping and restarting both. The
    # hwcomposer's own abort at start (waydroid/waydroid#2085) can have had it
    # restart the container just before, so the crash waits out that minute and
    # Android's boot after it, and is checked by the one entry it adds.
    last="$(grep '^[0-9]' "$record" 2>/dev/null | tail -1)"
    wait_s=$(( ${last:-0} + 65 - $(date +%s) ))
    if (( wait_s > 0 )); then
        echo "the watchdog restarted the container $(( 65 - wait_s ))s ago; waiting ${wait_s}s before the crash"
        sleep "$wait_s"
        booted 180 || { fail crash-watchdog-restart "Android did not boot after the restart before the crash"; return; }
    fi
    entries_before="$(grep -c '^[0-9]' "$record" 2>/dev/null)"
    init_before="$(lxc-info -P /var/lib/waydroid/lxc -n waydroid -pH)"
    sf="$(in_android /system/bin/pidof surfaceflinger 2>/dev/null | tr -d '\r')"
    gateway="$(ip -4 -o addr show waydroid0 | awk '{print $4}' | cut -d/ -f1)"
    if [[ -z "$sf" ]]; then
        fail crash-watchdog-restart "no surfaceflinger running to crash"
        return
    fi
    # What happens in the first seconds is what tells a watchdog that did not
    # fire from a call that went nowhere, and it is gone from Android's log by
    # the time the checks below end: zygote's state, whether the host's
    # hardware service is still registered, and the host's own log, every half
    # second for fifteen, kept whatever the outcome.
    local trace="$logs/crash-watchdog-trace.txt" log_start
    log_start="$(wc -l < /var/lib/waydroid/waydroid.log)"
    echo "$(date +%T.%N) SIGABRT to surfaceflinger $sf, init $init_before" >"$trace"
    in_android /system/bin/kill -ABRT "$sf" 2>/dev/null
    for _ in $(seq 30); do
        printf '%s zygote=%s init=%s %s\n' "$(date +%T.%N)" \
            "$(in_android /system/bin/getprop init.svc.zygote 2>/dev/null | tr -d '\r')" \
            "$(lxc-info -P /var/lib/waydroid/lxc -n waydroid -pH 2>/dev/null)" \
            "$(in_android /system/bin/service check waydroidhardware 2>/dev/null | tr -d '\r')" >>"$trace"
        sleep 0.5
    done
    { echo "--- Android's borshevik lines"
      in_android /system/bin/logcat -d -b main -s borshevik:*
      echo "--- crash-restarts"
      cat "$record" 2>/dev/null
      echo "--- the host's waydroid.log since the crash"
      tail -n +$((log_start + 1)) /var/lib/waydroid/waydroid.log | grep -v 'lxc-info'
    } >>"$trace" 2>&1
    for _ in $(seq 60); do
        init_after="$(lxc-info -P /var/lib/waydroid/lxc -n waydroid -pH 2>/dev/null)"
        [[ -n "$init_after" && "$init_after" != "$init_before" ]] && break
        sleep 3
    done
    [[ -n "$init_after" && "$init_after" != "$init_before" ]] || problems+="the container was not restarted within three minutes (init pid $init_before); "
    session_running || problems+="the session ended; "
    booted 180 || problems+="Android did not boot again; "
    for _ in $(seq 20); do
        in_android /system/bin/ping -c1 -W2 "$gateway" >/dev/null 2>&1 && { answered=1; break; }
        sleep 3
    done
    [[ -n "$answered" ]] || problems+="Android's network did not come back (no answer from $gateway); "
    [[ "$(grep -c '^[0-9]' "$record" 2>/dev/null)" == $(( ${entries_before:-0} + 1 )) ]] ||
        problems+="crash-restarts holds '$(tr '\n' ' ' < "$record" 2>/dev/null)', not one entry more than the ${entries_before:-0} before the crash; "
    if [[ -z "$problems" ]]; then
        ok crash-watchdog-restart
    else
        { in_android /system/bin/getprop | grep -E 'init\.svc\.(zygote|surfaceflinger|borshevik_crash_watchdog|vendor\.hwcomposer)'
          in_android /system/bin/logcat -d -b all | grep -iE 'borshevik|zygote|surfaceflinger.*(restart|died|exit)|init *:.*(zygote|borshevik)' | tail -80
        } >"$logs/crash-watchdog.txt" 2>&1
        fail crash-watchdog-restart "$problems(see crash-watchdog.txt and crash-watchdog-trace.txt)"
    fi
}


# memory-guard stops a sleeping Android when the machine runs short of memory and
# leaves an awake one. The shortage is made by a process touching more memory, over
# and over, than its scope's MemoryHigh lets it keep: it stalls on memory as a whole
# machine short of it does, a full stall in /proc/pressure/memory.
memory_pressure() { # seconds
    systemd-run --scope --quiet -p MemoryHigh=150M -p MemorySwapMax=infinity python3 -c '
import sys, time
size = 1200 << 20; buf = bytearray(size); end = time.time() + int(sys.argv[1])
while time.time() < end:
    for i in range(0, size, 4096): buf[i] = (buf[i] + 1) & 255
' "$1"
}
android_shell() { timeout 20 lxc-attach -P /var/lib/waydroid/lxc -n waydroid --clear-env -v PATH=/system/bin:/system/xbin -- "$@"; }
memory_guard_checks() {
    local events=/sys/fs/cgroup/lxc.payload.waydroid/cgroup.events unit=borshevik-android-memory.service
    # the install started it in tester's session (check_installed)
    if ! as_user systemctl --user is-active -q "$unit"; then
        fail memory-guard "$unit not running: $(as_user journalctl --user -u "$unit" -o cat -n 3 --no-pager | tr '\n' ' ')"
        return
    fi
    # awake: the screen kept on, so Android does not fall asleep by itself meanwhile
    waydroid container unfreeze >/dev/null 2>&1
    android_shell /system/bin/svc power stayon true >/dev/null 2>&1
    memory_pressure 25
    if session_running && grep -qx 'frozen 0' "$events"; then ok memory-guard-awake
    else fail memory-guard-awake "under pressure while awake: $(grep frozen "$events" 2>/dev/null || echo no container), session $(session_running && echo running || echo gone)"; fi
    android_shell /system/bin/svc power stayon false >/dev/null 2>&1
    # asleep: stopped under the same pressure
    waydroid container freeze >/dev/null 2>&1
    memory_pressure 25
    for _ in $(seq 10); do session_running || break; sleep 3; done
    if session_running; then fail memory-guard-asleep "the session still runs after pressure while Android slept: $(as_user journalctl --user -u "$unit" -o cat -n 3 --no-pager | tr '\n' ' ')"
    else ok memory-guard-asleep; fi
}

# --- 8. the update service's conditions ---------------------------------------
# Each ExecCondition of the unit is run on its own, so the session condition is
# tested whatever the machine's connection makes of the metered one.
mapfile -t conditions < <(systemctl cat "$SERVICE" | sed -n 's/^ExecCondition=//p')
metered="$(busctl get-property org.freedesktop.NetworkManager /org/freedesktop/NetworkManager \
    org.freedesktop.NetworkManager Metered 2>/dev/null | cut -c 3-)"
if [[ "${#conditions[@]}" -eq 2 ]]; then
    eval "${conditions[0]}"; rc=$?
    if [[ ( "$metered" == 2 || "$metered" == 4 ) && "$rc" -eq 0 ]] || [[ "$metered" != 2 && "$metered" != 4 && "$rc" -ne 0 ]]; then
        ok "update-metered (Metered=$metered, condition exit $rc)"
    else
        fail update-metered "Metered=$metered but the condition exited $rc"
    fi

    as_user setsid waydroid session start >"$logs/session.log" 2>&1 < /dev/null &
    if wait_session 180; then
        eval "${conditions[1]}" && fail update-session-skip "the condition lets an upgrade run during a session" \
            || ok update-session-skip
        android_session_checks
        memory_guard_checks
    else
        fail update-session-skip "no session after three minutes: $(tail -n 3 "$logs/session.log" | tr '\n' ' ')"
    fi
    as_user waydroid session stop >/dev/null 2>&1
    for _ in $(seq 20); do session_running || break; sleep 3; done
    sleep 5
    eval "${conditions[1]}" && ok update-session-idle || fail update-session-idle "the condition refuses with no session"
else
    fail update-conditions "expected two ExecCondition lines, found ${#conditions[@]}"
fi

since="$(date '+%Y-%m-%d %H:%M:%S')"
systemctl start "$SERVICE"; rc=$?
result="$(systemctl show "$SERVICE" -p Result --value)"
skipped="$(journalctl -u "$SERVICE" --since "$since" -o cat | grep -c "exec-condition")"
if [[ "$rc" -eq 0 && "$result" == success ]]; then
    ok "update-service ($([[ "$skipped" -gt 0 ]] && echo skipped by a condition || echo ran))"
else
    fail update-service "start exit $rc, Result=$result"
fi

# --- 9. launch: out of sight, applying the configuration on the way ----------
# Every command runs as GNOME launches an app: in a scope of its own in tester's
# user manager, where polkit judges it by tester's graphical session, a session
# it starts outlives it, and its exit status and output are the command's own.
# It finds `waydroid` on PATH as the wrapper.
in_user_manager() { as_user systemd-run --user --scope --quiet -- "$@"; }
stop_session() {
    as_user waydroid session stop >/dev/null 2>&1
    for _ in $(seq 20); do session_running || break; sleep 3; done
    sleep 5
}
focus_in_android() { waydroid shell dumpsys window 2>/dev/null | grep -m1 mCurrentFocus; }
wait_focus() { # package, seconds
    for _ in $(seq $(($2 / 3))); do
        [[ "$(focus_in_android)" == *"$1"* ]] && return 0
        sleep 3
    done
    return 1
}
configure_starts() { # since: how many times the configure unit ran
    journalctl -u "$CONFIGURE" --since "$1" -o cat 2>/dev/null | grep -c '^Starting'
}
datetimes() { grep -E '^(system|vendor)_datetime' /var/lib/waydroid/waydroid.cfg; }
background_start() { as_user timeout 10 waydroid prop get waydroid.background_start 2>/dev/null; }

stop_session
# the configuration outdated, on a metered connection
con="$(nmcli -t -f NAME,DEVICE connection show --active | grep -v ':lo$' | head -n1)"
device="${con##*:}"; con="${con%:*}"
metered_before="$(nmcli -g connection.metered connection show "$con" 2>/dev/null)"
nmcli device modify "$device" connection.metered yes >/dev/null 2>&1
sleep 3
metered="$(busctl get-property org.freedesktop.NetworkManager /org/freedesktop/NetworkManager \
    org.freedesktop.NetworkManager Metered 2>/dev/null | cut -c 3-)"
echo stale > "$CONFIG_DIGEST"
times_before="$(datetimes)"
since="$(date '+%Y-%m-%d %H:%M:%S')"
in_user_manager waydroid app launch com.android.settings </dev/null >"$logs/launch-grid-1.log" 2>&1 &
first=$!
in_user_manager waydroid app launch com.android.settings </dev/null >"$logs/launch-grid-2.log" 2>&1 &
wait "$first" "$!"
problems=""
wait_focus com.android.settings 300 || problems+="Settings never in focus inside Android ($(focus_in_android)); "
starts="$(configure_starts "$since")"
[[ "$starts" == 1 ]] || problems+="$CONFIGURE ran $starts times, not once; "
[[ "$(systemctl show "$CONFIGURE" -p Result --value)" == success ]] || problems+="$CONFIGURE ended $(systemctl show "$CONFIGURE" -p Result --value); "
status="$(as_user "$CONTROL" config-status 2>&1)"
[[ "$status" == current ]] || problems+="config-status answers '$status'; "
sessions="$(pgrep -u "$user" -fc 'waydroid session start')"
[[ "$sessions" == 1 ]] || problems+="$sessions session processes; "
[[ "$(background_start)" == true ]] || problems+="waydroid.background_start is '$(background_start)'; "
[[ "$(datetimes)" == "$times_before" ]] || problems+="the images' datetimes changed; "
[[ "$metered" == 1 || "$metered" == 3 ]] || problems+="the connection did not become metered (Metered=$metered); "
[[ -z "$problems" ]] && ok "launch-from-grid (configured once, Metered=$metered)" || fail launch-from-grid "$problems"

# with Android running, configure changes nothing and restarts nothing
echo stale > "$CONFIG_DIGEST"
lxc_before="$(pgrep -f 'lxc-start -P /var/lib/waydroid/lxc')"
systemctl start "$CONFIGURE"; rc=$?
status="$(as_user "$CONTROL" config-status 2>&1)"
lxc_after="$(pgrep -f 'lxc-start -P /var/lib/waydroid/lxc')"
if [[ "$rc" -eq 0 && "$status" == outdated && -n "$lxc_before" && "$lxc_after" == "$lxc_before" ]]; then
    ok configure-while-running
else
    fail configure-while-running "start exit $rc, config-status '$status', lxc-start $lxc_before then $lxc_after"
fi

# every other command, and these with a session running, are Waydroid's own: the same
# output and exit status through the wrapper as directly, for a command that asks the
# running Android and answers the same every time. Not `app list`: Google's Restore app
# shows and hides its launcher entry in the first minutes after a boot, so two lists a
# second apart can differ; nor `status`, whose container state and address change with
# Android's sleep and network.
problems=""
through="$(as_user waydroid prop get ro.build.version.release 2>&1; echo "exit $?")"
direct="$(as_user /usr/bin/waydroid prop get ro.build.version.release 2>&1; echo "exit $?")"
[[ "$through" == "$direct" && "$direct" == "$(cat "$STAMP")"$'\nexit 0' ]] \
    || problems+="waydroid prop get gave '$through' through the wrapper, '$direct' directly, Android being $(cat "$STAMP"); "
since="$(date '+%Y-%m-%d %H:%M:%S')"
in_user_manager waydroid app launch com.android.settings </dev/null >>"$logs/launches.log" 2>&1
sleep 10
[[ "$(configure_starts "$since")" == 0 ]] || problems+="a launch with a session running ran $CONFIGURE; "
[[ -z "$problems" ]] && ok launch-hands-over || fail launch-hands-over "$problems"

# Android's own interface, from a stopped session, the configuration outdated
stop_session
since="$(date '+%Y-%m-%d %H:%M:%S')"
in_user_manager waydroid show-full-ui </dev/null >>"$logs/launches.log" 2>&1
problems=""
for _ in $(seq 100); do
    [[ "$(as_user timeout 10 waydroid prop get waydroid.active_apps 2>/dev/null)" == Waydroid ]] && break
    sleep 3
done
[[ "$(as_user timeout 10 waydroid prop get waydroid.active_apps 2>/dev/null)" == Waydroid ]] || problems+="the full interface never shown; "
[[ "$(background_start)" == true ]] || problems+="waydroid.background_start is '$(background_start)'; "
[[ "$(configure_starts "$since")" == 1 ]] || problems+="$CONFIGURE ran $(configure_starts "$since") times, not once; "
status="$(as_user "$CONTROL" config-status 2>&1)"
[[ "$status" == current ]] || problems+="config-status answers '$status'; "
[[ -z "$problems" ]] && ok launch-full-interface || fail launch-full-interface "$problems"

# the configuration current: a launch applies nothing
stop_session
since="$(date '+%Y-%m-%d %H:%M:%S')"
in_user_manager waydroid app launch com.android.settings </dev/null >>"$logs/launches.log" 2>&1
problems=""
wait_focus com.android.settings 300 || problems+="Settings never in focus inside Android ($(focus_in_android)); "
[[ "$(configure_starts "$since")" == 0 ]] || problems+="$CONFIGURE ran with the configuration current; "
[[ -z "$problems" ]] && ok launch-configuration-current || fail launch-configuration-current "$problems"

# the session ending before Android has booted: the launch gives up with 5
stop_session
in_user_manager waydroid app launch com.android.settings </dev/null >"$logs/launch-ended.log" 2>&1 &
waiter=$!
for _ in $(seq 100); do session_running && break; sleep 0.3; done
as_user waydroid session stop >/dev/null 2>&1
wait "$waiter"; rc=$?
sleep 10
if [[ "$rc" -eq 5 ]] && ! session_running; then
    ok launch-session-ends-first
else
    fail launch-session-ends-first "exit $rc (expected 5), session $(session_running && echo running || echo stopped): $(tail_of launch-ended)"
fi
stop_session

# the configuration that cannot be applied: a warning, and Android all the same
echo stale > "$CONFIG_DIGEST"
systemctl mask --runtime "$CONFIGURE" >/dev/null 2>&1
in_user_manager waydroid app launch com.android.settings </dev/null >"$logs/launch-unconfigured.log" 2>&1; rc=$?
problems=""
[[ "$rc" -eq 0 ]] || problems+="exit $rc; "
grep -q "configuration could not be applied" "$logs/launch-unconfigured.log" || problems+="no warning; "
wait_focus com.android.settings 300 || problems+="Settings never in focus inside Android ($(focus_in_android)); "
status="$(as_user "$CONTROL" config-status 2>&1)"
[[ "$status" == outdated ]] || problems+="config-status answers '$status'; "
[[ -z "$problems" ]] && ok launch-cannot-configure || fail launch-cannot-configure "$problems$(tail_of launch-unconfigured)"
systemctl unmask --runtime "$CONFIGURE" >/dev/null 2>&1
stop_session

# Android speaks the language of the user who starts it, from the launch on: each
# launch in a language of its own, the wrapper taking it from its environment as
# GNOME's apps have it, Android's language read from its running configuration.
android_language() { waydroid shell -- cmd activity get-config 2>/dev/null | grep -m1 -o '^config: [a-z]*\(-r[A-Z]*\)\?' | cut -c 9-; }
# Sessions started since a line of Waydroid's log: the wrapper's restart for the language
# is a session of its own, where borshevik-crash-watchdog's restart of the container is not.
sessions_since() { tail -n +$(($1 + 1)) /var/lib/waydroid/waydroid.log | grep -c 'Starting up container for a new session'; }
# The watchdog's restarts since a line of the log, and the aborts of Waydroid's hwcomposer at
# start (waydroid/waydroid#2085) since a mark file: every boot of the test machine risks one,
# the language's restart among them, and it leaves its tombstone before SurfaceFlinger and
# zygote fall with it and the watchdog restarts the container. Found by time, not counted:
# Android keeps 50 tombstones and overwrites the oldest.
watchdog_restarts_since() { tail -n +$(($1 + 1)) /var/lib/waydroid/waydroid.log | grep -c 'Received transaction: 4'; }
tombstones="$home/.local/share/waydroid/data/tombstones"
hwcomposer_aborts_since() {
    find "$tombstones" -maxdepth 1 -name 'tombstone_[0-9][0-9]' -newer "$1" -print0 2>/dev/null \
        | xargs -0 -r grep -l 'Binder threadpool cannot be shrunk after starting' | wc -l
}
launch_in() { # locale, name: Settings launched, and waited for to its end
    in_user_manager env -u LC_ALL -u LC_MESSAGES LANG="$1" waydroid app launch com.android.settings \
        </dev/null >"$logs/launch-language-$2.log" 2>&1
}
language_check() { # name, locale, Android's language expected, sessions expected (or any)
    local mark rc got sessions restarts aborts note=""
    stop_session
    mark="$(wc -l </var/lib/waydroid/waydroid.log)"; touch "$logs/language-$1.mark"
    launch_in "$2" "$1"; rc=$?
    got="$(android_language)"; sessions="$(sessions_since "$mark")"
    restarts="$(watchdog_restarts_since "$mark")"; aborts="$(hwcomposer_aborts_since "$logs/language-$1.mark")"
    (( restarts )) && note="; the watchdog restarted the container $restarts time(s), the hwcomposer having aborted at start $aborts time(s), waydroid/waydroid#2085"
    if [[ "$rc" -eq 0 && "$got" == "$3" && ( "$4" == any || "$sessions" -eq "$4" ) && "$restarts" -le "$aborts" ]]; then
        ok "language-$1 ($got$note)"
    else
        fail "language-$1" "LANG=$2: exit $rc, Android in '$got' (expected $3), $sessions sessions (expected $4)$note: $(tail_of "launch-language-$1")"
        # for the next look: Waydroid's log since the mark, and what crashed inside Android
        tail -n +$((mark + 1)) /var/lib/waydroid/waydroid.log >"$logs/language-$1-waydroid.log"
        find "$tombstones" -maxdepth 1 -name 'tombstone_[0-9][0-9]' -newer "$logs/language-$1.mark" 2>/dev/null \
            | while read -r t; do echo "$(stat -c %y "$t") $(basename "$t"): $(grep -m1 '^Cmdline:' "$t") | $(grep -m1 '^Abort message' "$t")"; done \
            >"$logs/language-$1-tombstones.txt"
    fi
}
# English, over whatever the launches before left: restarted for it or not, as they did
language_check first-start en_US.UTF-8 en-rUS any
# the user's language switched: handed once booted, the session restarted once for it,
# out of sight, before the app opens; borshevik-crash-watchdog recording no crash but the
# hwcomposer's aborts at start
crashes_before="$(cat $home/.local/share/waydroid/data/borshevik/crash-restarts 2>/dev/null | wc -l)"
language_check changed ru_RU.UTF-8 ru-rRU 2
crashes_after="$(cat $home/.local/share/waydroid/data/borshevik/crash-restarts 2>/dev/null | wc -l)"
aborts="$(hwcomposer_aborts_since "$logs/language-changed.mark")"
[[ "$((crashes_after - crashes_before))" -le "$aborts" ]] && ok language-restart-no-crash \
    || fail language-restart-no-crash "borshevik-crash-watchdog recorded $((crashes_after - crashes_before)) crash(es) while the language changed, the hwcomposer having aborted at start $aborts time(s)"
# French chosen inside Android, as its own settings store it: Russian again at the next
# start, from the boot on, nothing restarting
waydroid shell -- setprop persist.sys.locale fr-FR >/dev/null 2>&1
language_check chosen-in-android ru_RU.UTF-8 ru-rRU 1
# no locale: Android keeps the language it has
language_check none C.UTF-8 ru-rRU 1
stop_session

nmcli device modify "$device" connection.metered "${metered_before:-unknown}" >/dev/null 2>&1

# --- 10. upgrade -----------------------------------------------------------------
# refused while another operation holds control#busy, having changed nothing.
# The scenario holds it itself: a scope of that name around a sleep, described
# as an upgrade. The Image Manager's watchOperation, as tester, follows it from
# before it is refused to after it ends.
cfg_before="$(sha256sum /var/lib/waydroid/waydroid.cfg)"
digest_before="$(cat "$CONFIG_DIGEST" 2>/dev/null)"
systemd-run --scope --collect --quiet --unit="$OPERATION_UNIT" \
    --description='borshevik-waydroid upgrade' sleep infinity >/dev/null 2>&1 < /dev/null &
holder=$!
for _ in $(seq 100); do operation_active && break; sleep 0.1; done
gjs_as_user operation-watch "
import * as w from 'file:///usr/share/borshevik-image-manager/waydroid.js';
async function main() {
    const seen = [];
    return await new Promise((resolve) => {
        let stop = () => {};
        const end = () => { stop(); resolve({ seen }); };
        GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 60, () => { end(); return GLib.SOURCE_REMOVE; });
        stop = w.watchOperation((operation) => {
            seen.push(operation);
            print('seen ' + operation);
            if (operation === null && seen.includes('upgrade'))
                end();
        });
    });
}" >"$logs/operation-watch.out" &
watcher=$!
for _ in $(seq 200); do grep -q '^seen upgrade$' "$logs/operation-watch.out" && break; sleep 0.1; done
logged upgrade-busy "$CONTROL" upgrade; rc=$?
logged configure-busy "$CONTROL" configure; crc=$?
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
wait "$watcher"
operation_gone 10 || fail operation-scope-gone "$OPERATION_UNIT still loaded after the scenario's sleep was killed"
if [[ "$rc" -eq 4 && "$(sha256sum /var/lib/waydroid/waydroid.cfg)" == "$cfg_before" && -f "$STAMP" ]] \
    && grep -q 'Another Android operation is running: upgrade$' "$logs/upgrade-busy.log"; then
    ok upgrade-busy
else
    fail upgrade-busy "exit $rc (expected 4), waydroid.cfg $([[ "$(sha256sum /var/lib/waydroid/waydroid.cfg)" == "$cfg_before" ]] && echo unchanged || echo changed): $(tail_of upgrade-busy)"
fi
if [[ "$crc" -eq 4 && "$(sha256sum /var/lib/waydroid/waydroid.cfg)" == "$cfg_before" && "$(cat "$CONFIG_DIGEST" 2>/dev/null)" == "$digest_before" ]] \
    && grep -q 'Another Android operation is running: upgrade$' "$logs/configure-busy.log"; then
    ok configure-busy
else
    fail configure-busy "exit $crc (expected 4), waydroid.cfg or the digest changed: $(tail_of configure-busy)"
fi
res="$(cat "$logs/operation-watch.out")"
if [[ "$(json "$res" "d.get('seen') == ['upgrade', None]")" == True ]]; then
    ok image-manager-operation
else
    fail image-manager-operation "${res:-no output} $(head -c 300 "$logs/operation-watch.err")"
fi

# a configure killed with SIGKILL partway, which no trap sees: its scope goes
# once its last process has, and the next configure runs to its end
echo stale > "$CONFIG_DIGEST"
"$CONTROL" configure >"$logs/configure-killed.log" 2>&1 < /dev/null &
victim=$!
for _ in $(seq 200); do operation_active && break; sleep 0.05; done
was_active=""; operation_active && was_active=1
alive=""; kill -0 "$victim" 2>/dev/null && alive=1
kill -KILL "$victim" 2>/dev/null
wait "$victim" 2>/dev/null
problems=""
[[ -n "$was_active" ]] || problems+="configure's scope never became active: $(tail_of configure-killed); "
[[ -n "$alive" ]] || problems+="configure ended before it could be killed: $(tail_of configure-killed); "
operation_gone 120 || problems+="$OPERATION_UNIT still loaded two minutes after configure was killed: $(systemd-cgls --no-pager -u "$OPERATION_UNIT" 2>&1 | head -10 | tr '\n' ' '); "
logged configure-after-kill "$CONTROL" configure; rc=$?
status="$(as_user "$CONTROL" config-status 2>&1)"
[[ "$rc" -eq 0 && "$status" == current ]] || problems+="the next configure: exit $rc, config-status '$status': $(tail_of configure-after-kill); "
[[ -z "$problems" ]] && ok operation-killed || fail operation-killed "$problems"

# the configuration outdated, the approved images in place: the Image Manager
# offers Update for it alone, and the upgrade below applies it
echo stale > "$CONFIG_DIGEST"
res="$(gjs_as_user image-manager-config "
import * as w from 'file:///usr/share/borshevik-image-manager/waydroid.js';
async function main() {
    return await w.checkForUpdate(w.readImage());
}")"
if [[ "$(json "$res" "d.get('available') is True and d.get('images') is False and d.get('configOutdated') is True and d.get('downloadSize') is None")" == True ]]; then
    ok image-manager-config-outdated
else
    fail image-manager-config-outdated "${res:-no output} $(head -c 300 "$logs/image-manager-config.err")"
fi

logged upgrade "$CONTROL" upgrade; rc=$?
version="$(cat "$STAMP" 2>/dev/null)"
status="$(as_user "$CONTROL" config-status 2>&1)"
if [[ "$rc" -eq 0 && "$version" =~ ^(11|13)$ && "$status" == current ]]; then
    ok upgrade
else
    fail upgrade "exit $rc, stamp '$version', config-status '$status': $(tail_of upgrade)"
fi

# as on a machine installed from another channel: a vendor build other than
# the approved one recorded; upgrade must bring the approved one back
approved_vendor="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["images"]["vendor"]["datetime"])' "$CONFIG")"
sed -i 's/^vendor_datetime = .*/vendor_datetime = 1790542319/' /var/lib/waydroid/waydroid.cfg
logged upgrade-back "$CONTROL" upgrade; rc=$?
recorded="$(sed -n 's/^vendor_datetime = //p' /var/lib/waydroid/waydroid.cfg)"
if [[ "$rc" -eq 0 && "$recorded" == "$approved_vendor" ]] && grep -q "vendor image is not the approved one" "$logs/upgrade-back.log"; then
    ok upgrade-to-approved
else
    fail upgrade-to-approved "exit $rc, vendor_datetime '$recorded', approved $approved_vendor: $(tail_of upgrade-back)"
fi

# --- 11. remove as the Image Manager does, for tester ------------------------------
# for a look afterwards: Waydroid's log, which remove deletes, and what Android's user
# services said, memory-guard's stops among it
cp /var/lib/waydroid/waydroid.log "$logs/waydroid.log" 2>/dev/null
# by field: --user-unit, run as root, matches root's own user units
journalctl _SYSTEMD_USER_UNIT=borshevik-android-memory.service _SYSTEMD_USER_UNIT=borshevik-android-theme.service \
    _SYSTEMD_USER_UNIT=borshevik-android-keyboard.service -o short-iso --no-pager >"$logs/android-services.journal" 2>&1
logged remove env PKEXEC_UID="$uid" "$CONTROL" remove; rc=$?
problems="$(system_part_gone)"
[[ "$rc" -eq 0 ]] || problems+="exit $rc: $(tail_of remove); "
[[ -e "$home/.local/share/waydroid" ]] && problems+="$user's ~/.local/share/waydroid left; "
ls "$home"/.local/share/applications/waydroid.*.desktop >/dev/null 2>&1 && problems+="$user's Android app launchers left; "
status="$(as_user "$CONTROL" config-status 2>&1)"
[[ "$status" == not-installed ]] || problems+="config-status answers '$status'; "
[[ -z "$problems" ]] && ok remove || fail remove "$problems"

# --- 12. install again, as the Image Manager does -----------------------------
logged install env PKEXEC_UID="$uid" "$CONTROL" install; rc=$?
[[ "$rc" -eq 0 ]] && ok reinstall || fail reinstall "exit $rc: $(tail_of install)"
software_rendering_for_this_machine "-again"
check_installed "-again"

# --- 13. nothing failed along the way ------------------------------------------
units="$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')"
[[ -z "$units" ]] && ok system-units || fail system-units "$units"

# Leave Android's interface open for the screenshot taken after the scenario.
as_user setsid waydroid show-full-ui >"$logs/full-ui.log" 2>&1 < /dev/null &
sleep 60

if [[ "$failed" -eq 0 ]]; then
    echo "all checks pass"
fi
exit "$failed"
