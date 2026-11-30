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
APK_ENTRY=/usr/local/share/applications/borshevik-apk-install.desktop
MIMEAPPS=/usr/local/share/applications/mimeapps.list
APK_MIME=application/vnd.android.package-archive
# A system-wide default of someone else's in the same mimeapps.list, which
# install and remove must leave as they found it.
FOREIGN_DEFAULT=text/x-borshevik-test=org.gnome.TextEditor.desktop
TIMER=borshevik-waydroid-update.timer
SERVICE=borshevik-waydroid-update.service
CONTAINER=waydroid-container.service
CONFIG=/usr/share/borshevik/waydroid/config.json
CHANNEL=file:///var/lib/borshevik/waydroid-ota
BUSY=/run/borshevik/waydroid-busy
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

    [[ -f "$ENTRY" && -f "$APPS_ENTRY" ]] && ok "entry$s" || fail "entry$s" "no $ENTRY or $APPS_ENTRY"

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

    # the machine's virtio GPU cannot render Android in hardware: install must
    # have switched it to software rendering, or Android never boots here
    if [[ "$("$CONTROL" rendering)" == software ]]; then
        local gralloc egl
        gralloc="$(sed -n 's/^ro\.hardware\.gralloc[[:space:]]*=[[:space:]]*//p' /var/lib/waydroid/waydroid.cfg | tail -n1)"
        egl="$(sed -n 's/^ro\.hardware\.egl[[:space:]]*=[[:space:]]*//p' /var/lib/waydroid/waydroid.cfg | tail -n1)"
        [[ "$gralloc" == default && "$egl" == swiftshader ]] && ok "software-rendering$s" \
            || fail "software-rendering$s" "rendering is software, but waydroid.cfg has gralloc='$gralloc' egl='$egl'"
    fi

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
for k, v in json.load(open(sys.argv[1])).get("lxc", {}).items(): print(f"{k}\t{v}")' /usr/share/borshevik/waydroid/config.json)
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

    grep -qE '^done (install|upgrade) [0-9]+$' "$BUSY" && ok "not-busy$s" \
        || fail "not-busy$s" "$BUSY holds '$(cat "$BUSY")', not the record of an ended operation"
}

# What remove's system part takes away, and a failed install too: prints what
# is still there, nothing when all of it is gone.
system_part_gone() {
    local problems="" market_default
    [[ -e "$STAMP" ]] && problems+="stamp left; "
    [[ -e /var/lib/waydroid ]] && problems+="/var/lib/waydroid left; "
    [[ -e /var/lib/borshevik/waydroid-ota ]] && problems+="/var/lib/borshevik/waydroid-ota left; "
    [[ -e "$ENTRY" || -e "$APPS_ENTRY" ]] && problems+="an Android entry left; "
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
[[ -e "$ENTRY" || -e "$APPS_ENTRY" ]] && problems+="an Android entry exists; "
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
# and leaves the busy lock free, so the install that follows runs.
cut_short install-cut '{ pgrep -g "$pgid" -f "bin/waydroid init" >/dev/null && sleep 5; }' install
problems="$(system_part_gone)"
[[ -n "$cut_in_time" ]] || problems+="install ended on its own before it could be cut short; "
[[ "$cut_rc" -eq 143 ]] || problems+="exit $cut_rc, not 143 (SIGTERM): $(tail_of install-cut); "
grep -qE '^done install [0-9]+$' "$BUSY" || problems+="$BUSY holds '$(cat "$BUSY")', not the record of an ended install; "
[[ -z "$problems" ]] && ok install-cut-short || fail install-cut-short "$problems"

# --- 4. install as the App Manager does --------------------------------------
logged prepare "$MODULES" prepare android; rc=$?
if [[ "$rc" -eq 0 ]] && grep -qx '::module android' "$logs/prepare.log" \
    && grep -qx '::result android ok' "$logs/prepare.log"; then
    ok modules-prepare
else
    fail modules-prepare "exit $rc: $(tail_of prepare)"
fi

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
    # them, also when the accent changes while Android runs. tester's session
    # began before Android was installed, so its condition kept it stopped.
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
    as_user systemctl --user start borshevik-android-theme.service
    if got="$(theme_applied 3584e4 yes)"; then ok theme-sync; else fail theme-sync "blue and dark not applied: $got"; fi
    as_user gsettings set org.gnome.desktop.interface accent-color teal
    as_user gsettings set org.gnome.desktop.interface color-scheme default
    if got="$(theme_applied 2190a4 no)"; then ok theme-sync-change; else fail theme-sync-change "teal and light not applied: $got"; fi
    as_user gsettings set org.gnome.desktop.interface accent-color "${accent//\'/}"
    as_user gsettings set org.gnome.desktop.interface color-scheme "${scheme//\'/}"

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

# --- 9. upgrade ------------------------------------------------------------------
# refused while another operation holds the busy lock, having changed nothing
# The scenario holds the lock itself, on a descriptor of its own that no
# child keeps after it is closed - a background `flock ... sleep` would leave
# the sleep holding it after the flock process is killed.
cfg_before="$(sha256sum /var/lib/waydroid/waydroid.cfg)"
exec 8<>"$BUSY"
flock 8
logged upgrade-busy "$CONTROL" upgrade 8>&-; rc=$?
flock -u 8
exec 8>&-
if [[ "$rc" -eq 4 && "$(sha256sum /var/lib/waydroid/waydroid.cfg)" == "$cfg_before" && -f "$STAMP" ]]; then
    ok upgrade-busy
else
    fail upgrade-busy "exit $rc (expected 4), waydroid.cfg $([[ "$(sha256sum /var/lib/waydroid/waydroid.cfg)" == "$cfg_before" ]] && echo unchanged || echo changed): $(tail_of upgrade-busy)"
fi

logged upgrade "$CONTROL" upgrade; rc=$?
version="$(cat "$STAMP" 2>/dev/null)"
if [[ "$rc" -eq 0 && "$version" =~ ^(11|13)$ ]]; then
    ok upgrade
else
    fail upgrade "exit $rc, stamp '$version': $(tail_of upgrade)"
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

# --- 10. remove as the Image Manager does, for tester ------------------------------
logged remove env PKEXEC_UID="$uid" "$CONTROL" remove; rc=$?
problems="$(system_part_gone)"
[[ "$rc" -eq 0 ]] || problems+="exit $rc: $(tail_of remove); "
[[ -e "$home/.local/share/waydroid" ]] && problems+="$user's ~/.local/share/waydroid left; "
ls "$home"/.local/share/applications/waydroid.*.desktop >/dev/null 2>&1 && problems+="$user's Android app launchers left; "
[[ -z "$problems" ]] && ok remove || fail remove "$problems"

# --- 11. install again, as the Image Manager does -----------------------------
logged install "$CONTROL" install; rc=$?
[[ "$rc" -eq 0 ]] && ok reinstall || fail reinstall "exit $rc: $(tail_of install)"
check_installed "-again"

# --- 12. nothing failed along the way ------------------------------------------
units="$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')"
[[ -z "$units" ]] && ok system-units || fail system-units "$units"

# Leave Android's interface open for the screenshot taken after the scenario.
as_user setsid waydroid show-full-ui >"$logs/full-ui.log" 2>&1 < /dev/null &
sleep 60

if [[ "$failed" -eq 0 ]]; then
    echo "all checks pass"
fi
exit "$failed"
