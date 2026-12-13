#!/bin/bash
#
# Build the release packages for all three bootstrap schemes.
#
# The layout and checks follow docs/reference/jailbreak-packaging.md in the maintainer
# knowledge base: each line is built with its native Theos scheme, FINALPACKAGE=1, an
# explicit scheme, compression level 6, and a single .deb per line in out/. Every package
# is then unpacked, cleaned of host metadata, fixed to 644/755, and repacked with numeric
# 0:0 ownership, because dm.pl on a non-root macOS host writes 501/20.
#
# Local build workaround, not part of the packaging spec: this machine's Theos checkouts
# carry no iPhoneOS SDK, and the current Xcode SDK has no Preferences.framework stub. Set
# PL_PRIVATE_SDK to a directory that has
#   System/Library/PrivateFrameworks/Preferences.framework/Preferences.tbd
# and the link flags below let libprefs and the tweak resolve Preferences symbols at
# runtime. A release built this way is still tested on a device before it is published.

set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root"

: "${THEOS:?set THEOS to a roothide-capable Theos checkout}"
if [[ ! -d "$THEOS/vendor/mod/roothide" ]]; then
    echo "error: THEOS has no roothide module: $THEOS" >&2
    exit 1
fi
if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
    echo "error: no iOS SDK from xcrun --sdk iphoneos" >&2
    exit 1
fi
if [[ -z "${PL_PRIVATE_SDK:-}" ||
      ! -f "$PL_PRIVATE_SDK/System/Library/PrivateFrameworks/Preferences.framework/Preferences.tbd" ]]; then
    echo "error: set PL_PRIVATE_SDK to a directory containing" >&2
    echo "  System/Library/PrivateFrameworks/Preferences.framework/Preferences.tbd" >&2
    exit 1
fi

export COPYFILE_DISABLE=1
export THEOS

expected_pkg="$(awk -F': ' '/^Package:/ { print $2; exit }' "$repo_root/control")"
[[ -n "$expected_pkg" ]] || {
    echo "error: no Package field in $repo_root/control" >&2
    exit 1
}

out="$repo_root/out"
mkdir -p "$out"

# One build at a time: several schemes share .theos.
lock_dir="${TMPDIR:-/tmp}/$(basename "$repo_root").build.lock"
if ! mkdir "$lock_dir" 2>/dev/null; then
    echo "error: another build holds $lock_dir" >&2
    exit 1
fi
trap 'rm -rf "$lock_dir"' EXIT

local_link_flags=(
    "libprefs_LDFLAGS=-undefined dynamic_lookup"
    "PreferenceLoader_LDFLAGS=-L\$(THEOS_OBJ_DIR) -undefined dynamic_lookup"
)

sanitize_repack() {
    local src="$1" dst="$2"
    local unpack_dir
    unpack_dir="$(mktemp -d "${TMPDIR:-/tmp}/preferenceLoader-pkg.XXXXXX")"
    dpkg-deb -R "$src" "$unpack_dir"

    # Host metadata must never reach the device: a stray .DS_Store can collide with another
    # package at unpack time.
    find "$unpack_dir" -type f \( -name '.DS_Store' -o -name '._*' \) -delete
    find "$unpack_dir" -name '__MACOSX' -type d -prune -exec rm -rf {} +

    # Debian Policy §10.10: 644 for resources/headers, 755 for Mach-O and maintainer
    # scripts, 755 for every directory. A 600/700 filter plist is unreadable to the
    # injector running as mobile, which silently disables the tweak.
    find "$unpack_dir" -type f -name '*.plist' -exec chmod 644 {} +
    find "$unpack_dir" -type f -name '*.h' -exec chmod 644 {} +
    find "$unpack_dir" -type f -name '*.dylib' -exec chmod 755 {} +
    find "$unpack_dir/DEBIAN" -type f -exec chmod 644 {} +
    for script in preinst postinst prerm postrm extrainst_ config; do
        if [[ -f "$unpack_dir/DEBIAN/$script" ]]; then
            chmod 755 "$unpack_dir/DEBIAN/$script"
        fi
    done
    find "$unpack_dir" -type d -exec chmod 755 {} +

    # --root-owner-group fixes the numeric 501/20 dm.pl writes; --no-uniform-compression
    # keeps control in gzip and data in xz (8 MiB dictionary at the default level 6).
    dpkg-deb -b --root-owner-group --no-uniform-compression "$unpack_dir" "$dst"
    rm -rf "$unpack_dir"
}

check_numeric_ownership() {
    local deb="$1"
    dpkg-deb --fsys-tarfile "$deb" | python3 -I -c '
import sys, tarfile
bad = []
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as tf:
    for m in tf:
        if (m.uid, m.gid) != (0, 0):
            bad.append("%d:%d %s" % (m.uid, m.gid, m.name))
if bad:
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
'
    dpkg-deb --ctrl-tarfile "$deb" | python3 -I -c '
import sys, tarfile
bad = []
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as tf:
    for m in tf:
        if (m.uid, m.gid) != (0, 0):
            bad.append("%d:%d %s" % (m.uid, m.gid, m.name))
if bad:
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
'
}

verify_package() {
    local deb="$1" scheme="$2" expected_arch="$3"
    local pkg version arch installed list_dict
    pkg="$(dpkg-deb -f "$deb" Package)"
    version="$(dpkg-deb -f "$deb" Version)"
    arch="$(dpkg-deb -f "$deb" Architecture)"
    [[ "$pkg" == "$expected_pkg" ]] || {
        echo "error: unexpected Package $pkg (control says $expected_pkg)" >&2
        return 1
    }
    [[ "$arch" == "$expected_arch" ]] || {
        echo "error: $deb has Architecture $arch, expected $expected_arch" >&2
        return 1
    }
    dpkg-deb -f "$deb" Installed-Size | grep -Eq '^[0-9]+$' || {
        echo "error: $deb has no numeric Installed-Size" >&2
        return 1
    }

    local listing
    listing="$(dpkg-deb -c "$deb")"
    if grep -Eq '\.DS_Store|/\._|__MACOSX' <<<"$listing"; then
        echo "error: $deb contains host metadata" >&2
        return 1
    fi
    case "$scheme" in
        rootful)
            if grep -q 'var/jb/' <<<"$listing"; then
                echo "error: rootful package contains var/jb" >&2
                return 1
            fi
            ;;
        rootless)
            if ! grep -q 'var/jb/' <<<"$listing"; then
                echo "error: rootless package has no var/jb root" >&2
                return 1
            fi
            ;;
        roothide)
            if grep -q 'var/jb/' <<<"$listing"; then
                echo "error: roothide package contains var/jb" >&2
                return 1
            fi
            ;;
    esac

    # Files may only be 644 or 755; directories 755.
    if ! awk '{
            m = $1;
            if (substr(m, 1, 1) == "d") {
                if (m != "drwxr-xr-x") exit 1;
            } else if (substr(m, 1, 1) == "-") {
                if (m != "-rw-r--r--" && m != "-rwxr-xr-x") exit 1;
            }
        }' <<<"$listing"; then
        echo "error: $deb has a mode other than 644/755" >&2
        return 1
    fi

    check_numeric_ownership "$deb" || {
        echo "error: $deb has non-zero numeric ownership" >&2
        return 1
    }

    # The repack uses dpkg-deb's xz level 6: 8 MiB dictionary, not Theos' 64 MiB lzma 9.
    local member
    member="$(ar t "$deb" | grep -E '^data\.tar\.(xz|lzma)$' | head -n 1)"
    [[ -n "$member" ]] || { echo "error: $deb has no data tarball" >&2; return 1; }
    local dict_check
    dict_check="$(mktemp "${TMPDIR:-/tmp}/dict.XXXXXX")"
    ar p "$deb" "$member" > "$dict_check"
    if [[ "$member" == "data.tar.xz" ]]; then
        xz -lvv "$dict_check" | grep -q -- '--lzma2=dict=8MiB' || {
            echo "error: $deb is not xz with an 8 MiB dictionary" >&2
            rm -f "$dict_check"
            return 1
        }
    else
        lzmainfo "$dict_check" 2>/dev/null | grep -q 'Dictionary size:.*8 MiB' || {
            echo "error: $deb is not lzma with an 8 MiB dictionary" >&2
            rm -f "$dict_check"
            return 1
        }
    fi
    rm -f "$dict_check"

    echo "ok: $(basename "$deb") ($pkg $version $arch, $member, 8 MiB dict)"
}

build_scheme() {
    local scheme="$1" archs="$2" shortarch="$3" expected_arch="$4"
    local package_dir="$repo_root/packages/$scheme"

    echo
    echo "=== $scheme (ARCHS=$archs) ==="
    rm -rf "$package_dir"
    mkdir -p "$package_dir"
    make clean >/dev/null

    env -u THEOS_PACKAGE_SCHEME make package \
        FINALPACKAGE=1 \
        SCHEME="$scheme" \
        ARCHS="$archs" \
        THEOS_PACKAGE_DIR="$package_dir" \
        THEOS_PLATFORM_DEB_COMPRESSION_LEVEL=6 \
        PL_PRIVATE_SDK="$PL_PRIVATE_SDK" \
        "${local_link_flags[@]}"

    local built version
    built="$(find "$package_dir" -maxdepth 1 -name '*.deb' -type f)"
    if [[ -z "$built" || "$(printf '%s\n' "$built" | wc -l | tr -d ' ')" != "1" ]]; then
        echo "error: expected exactly one .deb in $package_dir, found:" >&2
        printf '%s\n' "$built" >&2
        exit 1
    fi
    version="$(dpkg-deb -f "$built" Version)"
    local final="$out/PreferenceLoader_${version}_${scheme}_${shortarch}.deb"
    rm -f "$final"
    sanitize_repack "$built" "$final"
    verify_package "$final" "$scheme" "$expected_arch"
    sha256sum "$final" >> "$out/BUILD-INFO.txt.tmp"
}

rm -f "$out/BUILD-INFO.txt.tmp"
{
    echo "build date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "host: $(sw_vers -productVersion) $(uname -m)"
    echo "theos: ${THEOS} ($(git -C "$THEOS" describe --tags --always --dirty 2>/dev/null || echo unknown))"
    echo "xcode: $(xcodebuild -version 2>/dev/null | tr '\n' ' ')"
    echo "ios sdk: $(xcrun --sdk iphoneos --show-sdk-path)"
    echo "dpkg-deb: $(dpkg-deb --version | head -n 1)"
    echo "local workaround: PL_PRIVATE_SDK=$PL_PRIVATE_SDK; dynamic-lookup link flags for libprefs/PreferenceLoader"
    echo
} > "$out/BUILD-INFO.txt"

build_scheme rootful "arm64 arm64e" arm iphoneos-arm
build_scheme rootless "arm64 arm64e" arm64 iphoneos-arm64
build_scheme roothide arm64e arm64e iphoneos-arm64e

cat "$out/BUILD-INFO.txt.tmp" >> "$out/BUILD-INFO.txt"
rm -f "$out/BUILD-INFO.txt.tmp"

echo
echo "Release packages:"
ls -l "$out"/*.deb
echo
echo "Build info: $out/BUILD-INFO.txt"
