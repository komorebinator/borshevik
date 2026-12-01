#!/usr/bin/env bash
set -euo pipefail

# Runs before the base layer's first package transaction; what it changes stays
# in the image.

# Cisco's openh264: nothing is installed from it, and it broke builds. A server
# behind codecs.fedoraproject.org that GitHub's runners resolve to answers 404
# for its metadata, and rpm-ostree fails every transaction on it, ignoring the
# repository's skip_if_unavailable. The openh264 packages the base ships stay.
# Fedora keeps its repository files in /usr/share/dnf5/repos.d, which
# rpm-ostree reads too.
OPENH264_REPO=/usr/share/dnf5/repos.d/fedora-cisco-openh264.repo
if [[ -f "$OPENH264_REPO" ]]; then
    sed -i '/^\[fedora-cisco-openh264\]$/,/^\[/ s/^enabled=1$/enabled=0/' "$OPENH264_REPO"
fi
