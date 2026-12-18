#!/usr/bin/env bash
# Runs borshevik-ghostty-defaults against throwaway config directories: what it does to a
# user's Ghostty config with none, with Ghostty's template, with a block from older defaults,
# with a config of the user's own and with a block the user edited, and that a second run
# changes nothing. See @GhosttyApp#tests#defaults-sync in spec/.
# Runs anywhere bash is; prints `ok <case>` or `FAIL <case>: ...` per case.
set -uo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
script="$repo/build_files/root/usr/libexec/borshevik/borshevik-ghostty-defaults"
defaults="$repo/build_files/root/usr/share/borshevik/ghostty/defaults.ghostty"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0
ok() { echo "ok $1"; }
fail() { echo "FAIL $1: $2"; failed=1; }

BEGIN_RE='^# >>> Borshevik defaults [0-9a-f]{16} >>>$'
END='# <<< Borshevik defaults <<<'

run() { # case [defaults]: the script on <case>'s own config directory
    HOME="$work/$1" XDG_CONFIG_HOME="$work/$1" BORSHEVIK_GHOSTTY_DEFAULTS="${2:-$defaults}" \
        bash "$script" >>"$work/$1.log" 2>&1
}
cfg() { echo "$work/$1/ghostty/$2"; }

# the block: its begin line, then comments, then <defaults> as they are, then its end line;
# printed are the lines of <file> from the block's end on
block_ok() { # file defaults
    local f="$1" d="$2" b e
    b="$(grep -nE "$BEGIN_RE" "$f" | head -1 | cut -d: -f1)"
    e="$(grep -nxF "$END" "$f" | head -1 | cut -d: -f1)"
    [[ "$b" == 1 && -n "$e" ]] || return 1
    # the defaults are the block's last lines
    diff -q <(sed -n "$((e - $(wc -l <"$d"))),$((e - 1))p" "$f") "$d" >/dev/null || return 1
    # and the rest of it is comments
    ! sed -n "2,$((e - $(wc -l <"$d") - 1))p" "$f" | grep -qvE '^#'
}
after_block() { sed -n "$(($(grep -nxF "$END" "$1" | head -1 | cut -d: -f1) + 1)),\$p" "$1"; }

# a second run changes nothing: the same bytes, the same file
again() { # case file
    local before after
    before="$(stat -c '%i %Y' "$2")"
    cp "$2" "$work/$1.before"
    sleep 1
    run "$1"
    after="$(stat -c '%i %Y' "$2")"
    if cmp -s "$2" "$work/$1.before" && [[ "$before" == "$after" ]]; then
        ok "$1-again"
    else
        fail "$1-again" "a second run changed the file"
    fi
}

# 1. no config: config.ghostty holding the block alone
c=none
run $c
f="$(cfg $c config.ghostty)"
if [[ -f "$f" ]] && block_ok "$f" "$defaults" && [[ -z "$(after_block "$f")" ]]; then
    ok "$c ($(grep -vE '^#' "$f" | tr '\n' ' '))"
else
    fail $c "$(cat "$work/$c.log")"
fi
[[ ! -e "$(cfg $c config)" ]] || fail "$c-name" "wrote the old name config too"
again $c "$f"

# 2. Ghostty's template, comments and blank lines only: the block at its top, the template kept
c=template
mkdir -p "$work/$c/ghostty"
printf '# This is the configuration file for Ghostty.\n#\n# theme = Dracula\n\n# font-size = 12\n' >"$(cfg $c config.ghostty)"
cp "$(cfg $c config.ghostty)" "$work/$c.template"
run $c
f="$(cfg $c config.ghostty)"
if block_ok "$f" "$defaults" && diff -q <(after_block "$f" | sed '1{/^$/d}') "$work/$c.template" >/dev/null; then
    ok $c
else
    fail $c "$(cat "$work/$c.log"; head -c 400 "$f")"
fi
again $c "$f"

# 3. a block from older defaults, the user's lines below it: the block rewritten, the lines kept
c=update
printf 'theme = Something Older\nfont-size = 11\n' >"$work/old-defaults"
run $c "$work/old-defaults"
f="$(cfg $c config.ghostty)"
printf 'font-size = 14\nconfirm-close-surface = false\n' >>"$f"
after_block "$f" >"$work/$c.user"
run $c
if block_ok "$f" "$defaults" && diff -q <(after_block "$f") "$work/$c.user" >/dev/null &&
    ! grep -q 'Something Older' "$f"; then
    ok $c
else
    fail $c "$(cat "$work/$c.log"; head -c 400 "$f")"
fi
again $c "$f"

# 4. a config of the user's own, with no block, under either name: left byte for byte
for name in config.ghostty config; do
    c="own-$name"
    mkdir -p "$work/$c/ghostty"
    printf 'theme = Dracula\nclipboard-trim-trailing-spaces = true\n' >"$(cfg "$c" "$name")"
    f="$(cfg "$c" "$name")"
    cp "$f" "$work/$c.before"
    run "$c"
    other="$(cfg "$c" "$([[ $name == config ]] && echo config.ghostty || echo config)")"
    if cmp -s "$f" "$work/$c.before" && [[ ! -e "$other" ]]; then
        ok "$c"
    else
        fail "$c" "changed, or wrote $(basename "$other"): $(cat "$work/$c.log")"
    fi
    again "$c" "$f"
done

# 5. a block the user edited: left byte for byte, even when the defaults changed since
c=edited
run $c "$work/old-defaults"
f="$(cfg $c config.ghostty)"
sed -i 's/^theme = Something Older$/theme = My Own/' "$f"
cp "$f" "$work/$c.before"
run $c
if cmp -s "$f" "$work/$c.before"; then
    ok $c
else
    fail $c "changed: $(cat "$work/$c.log")"
fi
again $c "$f"

# 6. a symlinked config: written where the link points, the link kept
c=symlink
mkdir -p "$work/$c/ghostty" "$work/$c/dotfiles"
printf '# only comments\n' >"$work/$c/dotfiles/ghostty.conf"
ln -s ../dotfiles/ghostty.conf "$(cfg $c config.ghostty)"
run $c
if [[ -L "$(cfg $c config.ghostty)" ]] && block_ok "$work/$c/dotfiles/ghostty.conf" "$defaults"; then
    ok $c
else
    fail $c "$(cat "$work/$c.log")"
fi

[[ "$failed" -eq 0 ]] && echo "all checks pass"
exit "$failed"
