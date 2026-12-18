#!/usr/bin/env bash
# Builds every package in borshevik-packages/ locally, the way build-borshevik-packages.yml
# does with nothing to reuse - plan, then build of every package the plan names, in a
# container of the base image after configure-repos - and checks that it works.
# See @ImageBuild#tests#borshevik-packages in spec/.
# Runs on the host (podman); prints `ok <step>` or `FAIL <step>: ...` per step, and keeps the
# logs when one fails. Takes as long as building every package takes.
set -uo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
image="ghcr.io/ublue-os/silverblue-main:${FEDORA_MAJOR_VERSION:-45}"
work="$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/borshevik-packages-test.XXXXXX")"
failed=0
cleanup() {
    if [[ "$failed" -eq 0 ]]; then podman unshare rm -rf "$work"; else echo "logs kept in $work"; fi
}
trap cleanup EXIT
ok() { echo "ok $1"; }
fail() { echo "FAIL $1: $2"; failed=1; }
finish() { [[ "$failed" -eq 0 ]] && echo "all checks pass"; exit "$failed"; }

shopt -s nullglob
packages=()
for d in "$repo"/build_files/scripts/borshevik-packages/*/; do
    packages+=("$(basename "$d")")
done
((${#packages[@]})) || { echo "no Borshevik packages in the repository: nothing to test"; exit 0; }

in_base() { # step command: as build-borshevik-packages.yml runs it
    podman run --rm --security-opt label=disable -v "$repo/build_files/scripts:/build_scripts:ro" \
        -v "$work/out:/out" "$image" \
        bash -c "/build_scripts/configure-repos.sh && $2" >"$work/$1.log" 2>&1
}

# The base image as published now, as the workflow's runner has it: a copy pulled days ago
# may carry a version whose source RPM Fedora's repositories no longer have
if podman pull -q "$image" >"$work/pull.log" 2>&1; then
    ok "pull ($image)"
else
    fail pull "$(tail -3 "$work/pull.log" | tr '\n' ' ')"
    finish
fi

mkdir -p "$work/out"
if ! in_base plan '/build_scripts/build-borshevik-packages.sh plan >/out/plan'; then
    fail plan "$(tail -3 "$work/plan.log" | tr '\n' ' ')"
    finish
fi
mv "$work/out/plan" "$work/plan"
mapfile -t planned < <(cut -d' ' -f1 "$work/plan")
absent="$(comm -23 <(printf '%s\n' "${packages[@]}" | sort) <(printf '%s\n' "${planned[@]}" | sort) | tr '\n' ' ')"
[[ -z "$absent" ]] && ok "plan ($(tr '\n' ' ' <"$work/plan"))" || fail plan "names no tag for ${absent}"

started=$SECONDS
if in_base build "/build_scripts/build-borshevik-packages.sh build /out ${planned[*]}"; then
    ok "build ($(((SECONDS - started) / 60)) min)"
else
    fail build "$(tail -5 "$work/build.log" | tr '\n' ' ')"
    finish
fi
for src in "${planned[@]}"; do
    rpms=("$work/out/$src"/*.rpm)
    if [[ -f "$work/out/$src/build-info" ]] && ((${#rpms[@]})); then
        ok "build $src (${rpms[*]##*/})"
    else
        fail "build $src" "no RPMs and build-info in /out/$src"
    fi
done

finish
