# Ghostty, Borshevik's terminal, built from its release tarball with the Zig its build.zig.zon
# names. See @GhosttyApp#package in spec/. A new release is a change to Version: and, when its
# build.zig.zon moved on, to zig_version.
#
# Both tarballs are checked against their minisign signatures before anything of them runs:
# Ghostty's key is the one PACKAGING.md gives, Zig's the one ziglang.org/download gives.
# Ghostty's own Zig dependencies are fetched by its script in %prep, each pinned by content
# hash in build.zig.zon; the build itself then runs offline.

%global ghostty_key RWQlAjJC23149WL2sEpT/l0QKy7hMIFhYdQOFy0Z7z7PbneUgvlsnYcV
%global zig_key RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U
%global zig_version 0.17.1
%global appid com.mitchellh.ghostty

# No debuginfo subpackages: the install takes every RPM a build makes, and debug info has no
# place in the image. The binary is still stripped by the usual post-install step.
%global debug_package %{nil}

Name:           ghostty
Version:        1.4.0
Release:        1
Summary:        Fast, native, feature-rich terminal emulator
License:        MIT AND MPL-2.0 AND OFL-1.1 AND (WTFPL OR CC0-1.0) AND Apache-2.0
URL:            https://ghostty.org/
Source0:        https://release.files.ghostty.org/%{version}/ghostty-%{version}.tar.gz
Source1:        https://release.files.ghostty.org/%{version}/ghostty-%{version}.tar.gz.minisig
Source2:        https://ziglang.org/download/%{zig_version}/zig-x86_64-linux-%{zig_version}.tar.xz
Source3:        https://ziglang.org/download/%{zig_version}/zig-x86_64-linux-%{zig_version}.tar.xz.minisig
ExclusiveArch:  x86_64

BuildRequires:  minisign
BuildRequires:  tar
BuildRequires:  xz
BuildRequires:  git-core
BuildRequires:  gettext
BuildRequires:  gtk4-devel
BuildRequires:  libadwaita-devel
BuildRequires:  libX11-devel
BuildRequires:  ncurses
BuildRequires:  ncurses-devel
BuildRequires:  pandoc-cli
BuildRequires:  systemd-rpm-macros
BuildRequires:  pkgconfig(blueprint-compiler)
BuildRequires:  pkgconfig(bzip2)
BuildRequires:  pkgconfig(egl)
BuildRequires:  pkgconfig(freetype2)
BuildRequires:  pkgconfig(fontconfig)
BuildRequires:  pkgconfig(gtk4)
BuildRequires:  pkgconfig(gtk4-layer-shell-0)
BuildRequires:  pkgconfig(harfbuzz)
BuildRequires:  pkgconfig(libadwaita-1)
BuildRequires:  pkgconfig(libpng)
BuildRequires:  pkgconfig(libxml-2.0)
BuildRequires:  pkgconfig(oniguruma)
BuildRequires:  pkgconfig(zlib)
Requires:       gtk4
Requires:       gtk4-layer-shell
Requires:       libadwaita
# the Open in Ghostty item of Nautilus is a nautilus-python extension
Requires:       nautilus-python

%description
Ghostty is a fast, feature-rich terminal emulator that uses platform-native UI and GPU
acceleration. Built for Borshevik, with no bundled colour themes.

%prep
minisign -V -m %{SOURCE0} -x %{SOURCE1} -P %{ghostty_key}
minisign -V -m %{SOURCE2} -x %{SOURCE3} -P %{zig_key}
%autosetup -n ghostty-%{version}
mkdir -p %{_builddir}/zig
tar -xf %{SOURCE2} -C %{_builddir}/zig --strip-components=1
export PATH="%{_builddir}/zig:$PATH"
ZIG_GLOBAL_CACHE_DIR="%{_builddir}/zig-cache" ./nix/build-support/fetch-zig-cache.sh
# Zig 0.17 keeps each fetched package as an archive, p/<hash>.tar.gz, holding <hash>/ and in it
# the source archive as it was; the offline build wants p/<hash>/ holding the package itself.
# Zig dropped the source archive's top directory when it fetched, if that directory was all it
# held, so the same one is dropped here.
for f in "%{_builddir}"/zig-cache/p/*.tar.gz; do
    d="${f%.tar.gz}"
    tops="$(tar -tzf "$f" | cut -d/ -f2 | grep -v '^$' | sort -u)"
    if [ "$(printf '%%s\n' "$tops" | wc -l)" = 1 ] && tar -tzf "$f" | grep -q "^[^/]*/$tops/."; then
        n=2
    else
        n=1
    fi
    mkdir -p "$d"
    tar -xzf "$f" -C "$d" --strip-components=$n
done

%build

%install
export PATH="%{_builddir}/zig:$PATH"
DESTDIR="%{buildroot}" ZIG_GLOBAL_CACHE_DIR="%{_builddir}/zig-cache" \
zig build \
    --prefix "%{_prefix}" \
    --system "%{_builddir}/zig-cache/p" \
    -Doptimize=ReleaseFast \
    -Dcpu=baseline \
    -Dpie=true \
    -Dstrip=false \
    -Dversion-string="%{version}" \
    -Demit-docs \
    -Demit-themes=false

# ncurses-term has the entry named ghostty; xterm-ghostty, the TERM Ghostty sets, it has not
rm -f %{buildroot}%{_datadir}/terminfo/g/ghostty
# KDE's service menu, and libghostty-vt, which the ghostty binary does not use
rm -rf %{buildroot}%{_datadir}/kio
rm -rf %{buildroot}%{_includedir}
rm -f %{buildroot}%{_prefix}/lib*/libghostty-vt* %{buildroot}%{_datadir}/pkgconfig/libghostty-vt*.pc

%find_lang %{appid}

%post
%systemd_user_post app-%{appid}.service

%preun
%systemd_user_preun app-%{appid}.service

%postun
%systemd_user_postun app-%{appid}.service

%files -f %{appid}.lang
%license LICENSE
%doc README.md
%{_bindir}/ghostty
%{_datadir}/applications/%{appid}.desktop
%{_datadir}/metainfo/%{appid}.metainfo.xml
%{_datadir}/dbus-1/services/%{appid}.service
%{_userunitdir}/app-%{appid}.service
%{_datadir}/icons/hicolor/*/apps/%{appid}.png
%{_datadir}/ghostty
%{_datadir}/terminfo/x/xterm-ghostty
%{_datadir}/bash-completion/completions/ghostty.bash
%{_datadir}/fish/vendor_completions.d/ghostty.fish
%{_datadir}/zsh/site-functions/_ghostty
%{_datadir}/nautilus-python/extensions/ghostty.py
%{_datadir}/vim/vimfiles/*/ghostty.vim
%{_datadir}/nvim/site/*/ghostty.vim
%{_datadir}/bat/syntaxes/ghostty.sublime-syntax
%{_mandir}/man1/ghostty.1*
%{_mandir}/man5/ghostty.5*
