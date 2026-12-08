#!/usr/bin/env bash
#
# Installs GNOME Shell extensions listed in extensions/list.json.
# Supports:
#   • branch   – shallow git-clone of a branch/tag
#   • asset    – named .zip asset from the latest GitHub release, or from
#                the release named by `tag`
#   • archive  – "zip" (default) or "tar": zipball/tarball of latest release
#   • script   – run a custom install script you provide alongside list.json
# Optional fields:
#   • dir      – sub-directory inside the source (for metadata root)
#   • schemas  – relative path to GSettings schemas to compile
#   • enabledByDefault – false to ship the extension switched off: its uuid goes to
#                OFF_BY_DEFAULT, which apply-dconf and borshevik-enable-new-extensions
#                read; absent or true, it is switched on like the rest
#
# For GitHub Actions:
#   env: GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXT_JSON="${SCRIPT_DIR}/gs-extensions/list.json"
DEST="/usr/share/gnome-shell/extensions"
OFF_BY_DEFAULT=/usr/share/borshevik/extensions-off-by-default
# What each entry installed, for the Image Manager to tell which extensions an update changes
MANIFEST=/usr/share/borshevik/extensions.json
MANIFEST_LINES="$(mktemp)"

# Dependencies: jq curl unzip git glib-compile-schemas rsync tar
for cmd in jq curl unzip git glib-compile-schemas rsync tar patch; do
    command -v "$cmd" >/dev/null || {
        echo "Error: $cmd is required" >&2
        exit 1
    }
done

# GitHub API auth if token provided
auth=()
[[ -n "${GH_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer $GH_TOKEN")

echo ">>> Installing GNOME extensions…"
mkdir -p "$(dirname "$OFF_BY_DEFAULT")"
: >"$OFF_BY_DEFAULT"

# Records as off by default what one entry installed: whatever it added to DEST, so an
# extension installed by its own script is found too.
record_off() { # entry, DEST's listing before it
    local enabled added
    enabled="$(jq -r 'if has("enabledByDefault") then .enabledByDefault else true end' <<<"$1")"
    [[ "$enabled" == false ]] || return 0
    added="$(LC_ALL=C comm -13 <(echo "$2") <(LC_ALL=C ls "$DEST"))"
    [[ -n "$added" ]] || { echo "Error: an entry off by default installed no extension" >&2; exit 1; }
    echo "$added" >>"$OFF_BY_DEFAULT"
    echo "   → Off by default: $(tr '\n' ' ' <<<"$added")"
}

# Records the entry's repository, exactly what was installed from it (ref), and the uuid and
# name of each extension it added to DEST.
record_manifest() { # repository URL, ref, DEST's listing before the entry
    local added uuid exts
    [[ -n "$2" ]] || { echo "Error: no ref known for $1" >&2; exit 1; }
    added="$(LC_ALL=C comm -13 <(echo "$3") <(LC_ALL=C ls "$DEST"))"
    exts="$(for uuid in $added; do
        jq -c --arg uuid "$uuid" '{uuid: $uuid, name: (.name // $uuid)}' "$DEST/$uuid/metadata.json"
    done | jq -sc .)"
    jq -cn --arg repo "${1%.git}" --arg ref "$2" --argjson extensions "$exts" \
        '{repo: $repo, ref: $ref, extensions: $extensions}' >>"$MANIFEST_LINES"
}

jq -e 'type=="array"' "$EXT_JSON" >/dev/null || {
    echo "Error: JSON must be an array" >&2
    exit 1
}

# Iterate each extension entry
jq -c '.[]' "$EXT_JSON" | while read -r ENTRY; do
    repo_url=$(jq -r '.repo' <<<"$ENTRY")
    branch=$(jq -r '.branch  // empty' <<<"$ENTRY")
    commit=$(jq -r '.commit  // empty' <<<"$ENTRY")
    asset=$(jq -r '.asset   // empty' <<<"$ENTRY")
    tag=$(jq -r '.tag     // empty' <<<"$ENTRY")
    archive=$(jq -r '.archive // "zip"' <<<"$ENTRY")
    dir=$(jq -r '.dir     // empty' <<<"$ENTRY")
    script_rel=$(jq -r '.script // empty' <<<"$ENTRY")
    schemas=$(jq -r '.schemas // empty' <<<"$ENTRY")
    forceGnomeVersion=$(jq -r '.forceGnomeVersion // false' <<<"$ENTRY")

    [[ -n "$repo_url" ]] || {
        echo "Error: entry missing repo" >&2
        exit 1
    }

    repo_path=$(sed -E 's|https://[^/]+/([^/]+/[^/]+).*|\1|' <<<"$repo_url")
    before=$(LC_ALL=C ls "$DEST" 2>/dev/null || true)
    tmp=$(mktemp -d)
    ext_src=""
    ref=""

    # Resolve source → ext_src
    if [[ "$repo_url" =~ github\.com ]]; then
        api_rel="https://api.github.com/repos/$repo_path/releases/latest"

        if [[ -n "$asset" ]]; then
            echo " • Downloading asset '$asset' from $repo_path${tag:+ (release $tag)}"
            # The release's own download URL, not the API: no token reaches the
            # build, and the API refuses anonymous calls from a runner's shared
            # IP once their hourly limit is spent
            if [[ -n "$tag" ]]; then
                dl="https://github.com/$repo_path/releases/download/$tag/$asset"
                ref="$tag"
            else
                dl="https://github.com/$repo_path/releases/latest/download/$asset"
                # The latest release's page redirects to .../releases/tag/<tag>, outside the API too
                ref="$(curl -fsSI -o /dev/null -w '%{redirect_url}' "https://github.com/$repo_path/releases/latest")"
                ref="${ref##*/releases/tag/}"
                [[ "$ref" != *"/"* ]] || ref=""
            fi
            curl -fsSL "$dl" -o "$tmp/ext.zip" || {
                echo "Error: cannot download $dl"
                rm -rf "$tmp"
                exit 1
            }
            unzip -q "$tmp/ext.zip" -d "$tmp/unpacked"
            ext_src="$tmp/unpacked"

        elif [[ -z "$branch" ]]; then
            echo " • Downloading $archive-ball of latest release for $repo_path"
            release_json=$(curl -fsSL "${auth[@]}" "$api_rel")
            ref=$(jq -r '.tag_name' <<<"$release_json")
            if [[ "$archive" == "tar" ]]; then
                dl=$(jq -r '.tarball_url' <<<"$release_json")
                curl -fsSL "${auth[@]}" "$dl" -o "$tmp/source.tar.gz"
                mkdir "$tmp/unpacked" && tar -xzf "$tmp/source.tar.gz" -C "$tmp/unpacked"
            else
                dl=$(jq -r '.zipball_url' <<<"$release_json")
                curl -fsSL "${auth[@]}" "$dl" -o "$tmp/source.zip"
                unzip -q "$tmp/source.zip" -d "$tmp/unpacked"
            fi
            # strip first-level wrapper
            ext_src=$(find "$tmp/unpacked" -mindepth 1 -maxdepth 1 -type d | head -n1)

        elif [[ -n "$commit" ]]; then
            echo " • Cloning $repo_path at commit $commit"
            git clone ${branch:+--branch "$branch"} "$repo_url" "$tmp/repo"
            git -C "$tmp/repo" checkout "$commit"
            ext_src="$tmp/repo"
        else
            echo " • Cloning $repo_path (branch/tag: $branch)"
            git clone --depth 1 --branch "$branch" "$repo_url" "$tmp/repo"
            ext_src="$tmp/repo"
        fi
        if [[ -d "$tmp/repo" ]]; then
            ref="$(git -C "$tmp/repo" rev-parse HEAD)"
        fi
    else
        if [[ -n "$commit" ]]; then
            echo " • Cloning $repo_path${branch:+ (branch: $branch)} at commit $commit"
            git clone ${branch:+--branch "$branch"} "$repo_url" "$tmp/repo"
            git -C "$tmp/repo" checkout "$commit"
        else
            echo " • Cloning $repo_path${branch:+ (branch/tag: $branch)}"
            git clone --depth 1 ${branch:+--branch "$branch"} "$repo_url" "$tmp/repo"
        fi
        ext_src="$tmp/repo"
        ref="$(git -C "$tmp/repo" rev-parse HEAD)"
    fi

    # apply dir
    [[ -n "$dir" ]] && ext_src="$ext_src/$dir"

    # Apply patches
    if jq -e '.patches? | type=="object" and (length>0)' <<<"$ENTRY" >/dev/null; then
        echo "   → Applying patches"
        while read -r patch_file rel_target; do
            patch_src="$SCRIPT_DIR/gs-extensions/$patch_file"
            [[ -f "$patch_src" ]] || {
                echo "Error: $patch_file not found" >&2
                exit 1
            }
            echo "     • $patch_file → $rel_target"
            # A directory target takes a patch of that whole directory, which can add files.
            if [[ -d "$ext_src/$rel_target" ]]; then
                patch -d "$ext_src/$rel_target" -p1 <"$patch_src"
            else
                patch "$ext_src/$rel_target" <"$patch_src"
            fi
        done < <(jq -r '.patches|to_entries[]|"\(.key) \(.value)"' <<<"$ENTRY")
    fi

    # Custom script override (use only local scripts next to list.json)
    if [[ -n "$script_rel" ]]; then
        script_path="$SCRIPT_DIR/gs-extensions/$script_rel"
        if [[ ! -x "$script_path" ]]; then
            echo "Error: script '$script_rel' not found or not executable" >&2
            rm -rf "$tmp"
            exit 1
        fi

        echo "   → Running custom script $script_rel"
        (cd "$ext_src" && exec "$script_path")
        record_off "$ENTRY" "$before"
        record_manifest "$repo_url" "$ref" "$before"

        rm -rf "$tmp"
        continue
    fi

    # Default install: validate metadata + copy + schemas
    meta="$ext_src/metadata.json"
    [[ -f "$meta" ]] || {
        echo "Error: metadata.json not found in $ext_src"
        rm -rf "$tmp"
        exit 1
    }

    uuid=$(jq -r '.uuid' "$meta")
    echo "   → Installing $uuid"
    mkdir -p "$DEST/$uuid"
    rsync -a --delete --exclude=.git "$ext_src/" "$DEST/$uuid/"

    if [[ -n "$schemas" ]]; then
        echo "   → Compiling schemas in $schemas"
        glib-compile-schemas "$DEST/$uuid/$schemas"
    fi

    # Force shell-version if requested
    if [[ "$forceGnomeVersion" == "true" ]]; then
        # Extract version from RPM package
        ver=$(rpm -q --queryformat '%{VERSION}' gnome-shell)
        meta_dest="$DEST/$uuid/metadata.json"
        jq --arg v "$ver" '.["shell-version"] = [$v]' "$meta_dest" >"$meta_dest.tmp" && mv "$meta_dest.tmp" "$meta_dest"
        echo " → Forced shell-version to [$ver]"
    fi
    record_off "$ENTRY" "$before"
    record_manifest "$repo_url" "$ref" "$before"

    rm -rf "$tmp"
done

jq -s . "$MANIFEST_LINES" >"$MANIFEST"
rm -f "$MANIFEST_LINES"

echo "✔ All GNOME extensions installed."
