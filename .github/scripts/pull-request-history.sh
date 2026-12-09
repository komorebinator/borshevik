#!/usr/bin/env bash
#
# pull-request-history.sh <output file> <repository URL>
#
# Writes the pull requests merged into main that HEAD contains, for the Image Manager
# to tell which ones an update brings. Taken from git alone: GitHub's merge commits read
# "Merge pull request #<n> from <branch>" with the title on the next line, and main's
# first-parent line from where HEAD and origin/main meet holds exactly those merged into
# main — not the ones merged into experimental itself, such as Dependabot's.
# Needs the whole history, and origin/main, in the checkout.

set -euo pipefail

out="${1:?usage: pull-request-history.sh <output file> <repository URL>}"
repo="${2:?usage: pull-request-history.sh <output file> <repository URL>}"

base="$(git merge-base HEAD origin/main)"

git log --first-parent --merges --format=%H "$base" | while read -r sha; do
    subject="$(git log -1 --format=%s "$sha")"
    [[ "$subject" =~ ^Merge\ pull\ request\ \#([0-9]+)\ from\  ]] || continue
    title="$(git log -1 --format=%b "$sha" | sed -n '/[^[:space:]]/{p;q}')"
    jq -cn --argjson number "${BASH_REMATCH[1]}" --arg title "$title" '{number: $number, title: $title}'
done | jq -s --arg repository "$repo" '{repository: $repository, pull_requests: .}' >"$out"

echo "$(jq '.pull_requests | length' "$out") pull requests written to $out"
