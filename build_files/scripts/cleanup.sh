#!/bin/bash

set -ouex pipefail

echo "Remove redundant RPMs"
# those the base image has: rpm-ostree refuses the whole list over one it does not find,
# and the base drops one now and then (Firefox, December 2026)
mapfile -t REDUNDANT < <(rpm -q --qf '%{NAME}\n' firefox firefox-langpacks toolbox gnome-classic-session nvtop ptyxis 2>/dev/null | grep -v ' ')

if ((${#REDUNDANT[@]})); then
  rpm-ostree override remove "${REDUNDANT[@]}"
else
  echo "None of them installed, skipping."
fi

echo "Removing GNOME Shell extension RPMs"
mapfile -t EXT_PKGS < <(rpm -qa --qf '%{NAME}\n' 'gnome-shell-extension-*' | sort -u)

if ((${#EXT_PKGS[@]})); then
  rpm-ostree override remove "${EXT_PKGS[@]}"
else
  echo "No gnome-shell-extension-* RPMs installed, skipping."
fi

echo "Remove Gnome Software DKMS helper"
rm /usr/lib64/gnome-software/plugins-*/libgs_plugin_dkms.so
rm /usr/libexec/gnome-software-dkms-helper
rm /usr/share/polkit-1/actions/org.gnome.software.dkms-helper.policy

echo "Remove Gnome Software DNF5 plugin"
rm /usr/lib64/gnome-software/plugins-*/libgs_plugin_dnf5.so

echo "Disable Fedora flapak service"
systemctl disable flatpak-add-fedora-repos.service

echo "Cleaned up"
df -h