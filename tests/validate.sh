#!/usr/bin/env bash
# Static checks over the repository, run before a change is committed. Not tests: nothing here
# builds or boots an image — it catches what breaks silently before a build ever runs, such as a
# translation file that no longer parses (the app swallows the error and falls back to English)
# or a message key the dictionaries do not have (the user sees the key itself).
#
# Needs bash, python3 (with PyYAML), jq, gjs and desktop-file-validate — all present on Borshevik.
set -uo pipefail

cd "$(dirname "$(readlink -f "$0")")/.."   # the repository root; every path below is relative to it

FAILED=0
pass() { printf '  ok    %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; FAILED=1; }

APP_MANAGER=build_files/root/usr/share/borshevik-app-manager
IMAGE_MANAGER=build_files/root/usr/share/borshevik-image-manager

echo "shell syntax"
while IFS= read -r f; do
    if out="$(bash -n "$f" 2>&1)"; then pass "$f"; else fail "$f: $out"; fi
done < <(
    find build_files installer tests -type f \( -name '*.sh' -o -perm -u+x \) 2>/dev/null |
        while IFS= read -r f; do
            head -n1 "$f" | grep -qE '^#!.*\b(ba)?sh\b' && echo "$f"
        done | sort
)

echo "python syntax"
while IFS= read -r f; do
    if out="$(python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])' "$f" 2>&1)"; then pass "$f"; else fail "$f: $out"; fi
done < <(
    find build_files installer tests -type f \( -name '*.py' -o -perm -u+x \) 2>/dev/null |
        while IFS= read -r f; do
            [[ "$f" == *.py ]] || head -n1 "$f" | grep -qE '^#!.*\bpython' && echo "$f"
        done | sort
)

echo "json"
while IFS= read -r f; do
    if out="$(jq empty "$f" 2>&1)"; then pass "$f"; else fail "$f: $out"; fi
done < <(find build_files -name '*.json' | sort)

echo "yaml"
for f in .github/workflows/*.yml .github/dependabot.yml; do
    if out="$(python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$f" 2>&1)"; then
        pass "$f"
    else
        fail "$f: $out"
    fi
done

echo "toml"
for f in *.toml; do
    if out="$(python3 -c 'import sys, tomllib; tomllib.load(open(sys.argv[1], "rb"))' "$f" 2>&1)"; then
        pass "$f"
    else
        fail "$f: $out"
    fi
done

echo "desktop entries"
while IFS= read -r f; do
    if out="$(desktop-file-validate "$f" 2>&1)" && [[ -z "$out" ]]; then pass "$f"; else fail "$f: $out"; fi
done < <(find build_files/root/usr/share/applications build_files/root/usr/share/borshevik -name '*.desktop' | sort)

# The rule for user units (@Services#guidelines): the GNOME session pulls them in, and none pulls
# a session target in — one that does brings graphical-session.target up before GNOME, and
# gnome-session then aborts the login ("A graphical session is already running!").
echo "user units"
USER_UNITS=build_files/root/usr/lib/systemd/user
for f in "$USER_UNITS"/*.service "$USER_UNITS"/*.timer "$USER_UNITS"/*.path "$USER_UNITS"/*.target; do
    if out="$(python3 - "$f" "$USER_UNITS" <<'PY'
import configparser, glob, os, re, sys

path, units_dir = sys.argv[1], sys.argv[2]
name = os.path.basename(path)

def read(p):
    parser = configparser.ConfigParser(strict=False, interpolation=None, delimiters=("=",))
    parser.optionxform = str
    parser.read(p)
    return parser

def values(parser, section, key):
    if not parser.has_section(section) or not parser.has_option(section, key):
        return []
    return parser.get(section, key).split()

unit = read(path)
session = re.compile(r"^(graphical-session(-pre)?|gnome-session.*)\.target$")
problems = []
for key in ("Wants", "Requires", "BindsTo"):
    pulled = [t for t in values(unit, "Unit", key) if session.match(t)]
    if pulled:
        problems.append(f"{key}= pulls in {' '.join(pulled)}")

# a service some timer here starts is the timer's to schedule, and hangs off nothing itself
started_by_timer = any(
    values(read(t), "Timer", "Unit") == [name]
    or (not values(read(t), "Timer", "Unit") and os.path.basename(t)[:-6] == name[:-8])
    for t in glob.glob(os.path.join(units_dir, "*.timer"))
) if name.endswith(".service") else False

# a unit a path unit here starts, or a target here wants, is started by it, and is
# ordered after the session and part of it, but not wanted by it
started_by_unit = any(
    values(read(p), "Path", "Unit") == [name] for p in glob.glob(os.path.join(units_dir, "*.path"))
) or any(
    name in values(read(t), "Unit", "Wants") for t in glob.glob(os.path.join(units_dir, "*.target"))
)

target = "gnome-session@gnome.target"
if not started_by_timer:
    needed = ["PartOf", "WantedBy"] if name.endswith(".timer") else ["After", "PartOf", "WantedBy"]
    if started_by_unit:
        needed.remove("WantedBy")
    for key in needed:
        section = "Install" if key == "WantedBy" else "Unit"
        if target not in values(unit, section, key):
            problems.append(f"no {key}={target}")
if problems:
    print("; ".join(problems))
    sys.exit(1)
PY
)"; then pass "$f"; else fail "$f: $out"; fi
done

# Every module is imported, which parses it and resolves its imports. The two main.js files are
# left out: importing them starts the application.
echo "gjs modules"
modules=()
for f in "$APP_MANAGER"/*.js "$IMAGE_MANAGER"/*.js; do
    [[ "$(basename "$f")" == main.js ]] || modules+=("$(readlink -f "$f")")
done
probe="$(mktemp --suffix=.mjs)"
trap 'rm -f "$probe"' EXIT
{
    printf 'const modules = %s;\n' "$(printf '%s\n' "${modules[@]}" | jq -R . | jq -s .)"
    cat <<'EOF'
for (const m of modules) {
    try { await import(`file://${m}`); print(`ok ${m}`); }
    catch (e) { print(`FAIL ${m}: ${e}`); }
}
EOF
} > "$probe"
while IFS= read -r line; do
    case "$line" in
        ok\ *) pass "${line#ok }" ;;
        FAIL\ *) fail "${line#FAIL }" ;;
    esac
done < <(gjs -m "$probe" 2>&1)

# Both apps fall back quietly when a key is missing — the Image Manager to English, the App
# Manager to the key itself — so an incomplete dictionary never shows up as an error anywhere.
echo "translations"
cat > "$probe" <<EOF
import { TRANSLATIONS } from "file://$(readlink -f "$APP_MANAGER/i18n.js")";
print(JSON.stringify(Object.fromEntries(Object.entries(TRANSLATIONS).map(([l, d]) => [l, Object.keys(d)]))));
EOF
app_manager_keys="$(gjs -m "$probe" 2>&1)"
while IFS= read -r line; do
    case "$line" in
        ok\ *) pass "${line#ok }" ;;
        *) fail "$line" ;;
    esac
done < <(python3 - "$APP_MANAGER" "$IMAGE_MANAGER" "$app_manager_keys" <<'EOF'
import glob, json, os, re, sys

app_manager, image_manager, app_manager_keys = sys.argv[1:4]

def used_keys(files):
    """Keys passed to t(): every quoted identifier before the first comma of the call, so a
    ternary such as t(skipped ? "a" : "b", vars) yields both."""
    keys = set()
    for f in files:
        for args in re.findall(r'\bt\(([^,)]*)', open(f, encoding='utf-8').read()):
            keys |= set(re.findall(r'[\'"]([A-Za-z_][\w.]*)[\'"]', args))
    return keys

def report(app, dictionaries, code_files):
    en = dictionaries.get('en', set())
    ok = True
    for lang, keys in sorted(dictionaries.items()):
        missing, extra = sorted(en - keys), sorted(keys - en)
        if missing or extra:
            ok = False
            print(f'{app}: {lang} differs from en — missing {missing}, not in en {extra}')
    unknown = sorted(used_keys(code_files) - en)
    if unknown:
        ok = False
        print(f'{app}: keys used in the code but absent from en: {unknown}')
    if ok:
        print(f'ok {app}: {len(dictionaries)} languages, {len(en)} keys each, every key used exists')

try:
    dictionaries = {l: set(k) for l, k in json.loads(app_manager_keys).items()}
except ValueError:
    print(f'app-manager: could not read the dictionaries from i18n.js: {app_manager_keys}')
else:
    report('app-manager', dictionaries, glob.glob(os.path.join(app_manager, '*.js')))

dictionaries = {}
for f in sorted(glob.glob(os.path.join(image_manager, 'i18n', '*.json'))):
    try:
        dictionaries[os.path.basename(f)[:-5]] = set(json.load(open(f, encoding='utf-8')))
    except ValueError as e:
        print(f'image-manager: {f} does not parse: {e}')
report('image-manager', dictionaries, glob.glob(os.path.join(image_manager, '*.js')))
EOF
)

# plymouth's client aborts on a message over 255 bytes, so the MOK message would never show; the
# boot then reboots into the blue screen with no word of what to do there.
echo "boot messages"
MOK_SCRIPT=build_files/root/usr/libexec/borshevik/setup-ublue-mok.sh
for lang in en ru; do
    bytes="$(bash -c 'eval "$(sed -n "/^PASSWORD=/p; /^instructions()/,/^}/p; /^message()/,/^}/p" "$1")"
        printf %s "$(message 10 "$2")"' _ "$MOK_SCRIPT" "$lang" | wc -c)"
    if ((bytes == 0)); then fail "MOK message ($lang): could not be built from $MOK_SCRIPT"
    elif ((bytes <= 255)); then pass "MOK message ($lang): $bytes bytes"
    else fail "MOK message ($lang): $bytes bytes, over plymouth's 255"; fi
done

# The installer sets the kernel arguments so a fresh install need not reboot to add them; a list
# changed in setup-kargs.sh alone brings that reboot back, or leaves installs an argument too many.
echo "installer kernel arguments"
while IFS= read -r line; do
    case "$line" in
        ok\ *) pass "${line#ok }" ;;
        *) fail "$line" ;;
    esac
done < <(python3 - build_files/root/usr/libexec/borshevik/setup-kargs.sh installer/lorax_templates/bootc-switch*.tmpl <<'EOF'
import os, re, sys

script = open(sys.argv[1]).read()
base = re.search(r'^NEEDED_ARGS=\((.*)\)$', script, re.M)
nvidia = re.search(r'^\s+NEEDED_ARGS\+=\((.*)\)$', script, re.M)
if not base or not nvidia:
    print(f'{sys.argv[1]}: NEEDED_ARGS not found where expected')
    sys.exit()
base, nvidia = re.findall(r'"([^"]*)"', base[1]), re.findall(r'"([^"]*)"', nvidia[1])

for template in sys.argv[2:]:
    name = os.path.basename(template)
    expected = base + nvidia if 'nvidia' in name else base
    found = re.findall(r"bootloader --append='([^']*)'", open(template).read())
    if len(found) != 1:
        print(f'{name}: expected one bootloader --append line, found {len(found)}')
    elif sorted(found[0].split()) != sorted(expected):
        print(f'{name}: appends [{found[0]}], setup-kargs.sh sets [{" ".join(expected)}]')
    else:
        print(f'ok {name}: {found[0]}')
EOF
)

# Every package Borshevik rebuilds needs a scenario showing its patches still fix what they
# fix (@BorshevikWorkflow#guidelines): Fedora moves it to new versions with no change here.
echo "package scenarios"
for dir in build_files/scripts/borshevik-packages/*/; do
    [[ -d "$dir" ]] || continue
    covered=""
    for paths in tests/scenarios/*/paths; do
        specs=()
        while IFS= read -r line; do
            line="${line%%#*}"; line="${line//[[:space:]]/}"
            [[ -z "$line" ]] || specs+=(":(glob)$line")
        done <"$paths"
        ((${#specs[@]})) || continue
        if git ls-files --cached --others --exclude-standard -- "${specs[@]}" | grep -q "^$dir"; then
            covered="$(basename "$(dirname "$paths")")"
            break
        fi
    done
    if [[ -n "$covered" ]]; then pass "$dir: scenario $covered"; else fail "$dir: no scenario's paths cover it"; fi
done

echo
if ((FAILED)); then echo "validation failed"; exit 1; fi
echo "all checks pass"
