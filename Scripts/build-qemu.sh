#!/bin/zsh

# Builds the QEMU that Hypervisaur runs Windows virtual machines with, and the libraries it needs, from source.
#
# Usage: Scripts/build-qemu.sh [--sources-archive <file>]
#
# The result is laid out like the inside of the app, in Build/QEMU/Contents, which the app's "Embed QEMU" build phase
# copies into Hypervisaur.app and signs:
#
#   Contents/MacOS/qemu-system-aarch64
#   Contents/Frameworks/*.dylib           the libraries that QEMU and the network helper load
#   Contents/Resources/QEMU/              the UEFI firmware, and the versions and licences of what was built
#
# Every source archive is pinned to a version and checked against its SHA-256 before it's unpacked. With
# --sources-archive, the archives are also gathered into one file, which is published with each release so that the
# source of everything in the app's QEMU is available: QEMU is GPL-2.0, and glib, usbredir and others are LGPL.
#
# Building takes a few minutes and about 2 GB in HYPERVISAUR_QEMU_WORK (by default ~/Library/Caches/HypervisaurQEMUBuild).
# It needs Xcode, and meson, ninja and pkg-config, for example from Homebrew. Nothing from Homebrew ends up in the result.

set -euo pipefail

ROOT="${0:A:h:h}"
CONFIG="$ROOT/VirtualBuddy/Config"
WORK="${HYPERVISAUR_QEMU_WORK:-$HOME/Library/Caches/HypervisaurQEMUBuild}"
OUTPUT="$ROOT/Build/QEMU"
SOURCES_ARCHIVE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sources-archive)
            [[ $# -ge 2 ]] || { echo "--sources-archive needs a file name" >&2; exit 64 }
            SOURCES_ARCHIVE="${2:A}"
            shift 2
            ;;
        *)
            echo "Usage: $0 [--sources-archive <file>]" >&2
            exit 64
            ;;
    esac
done

for tool in meson ninja pkg-config xcrun curl shasum make bzip2; do
    if ! command -v "$tool" > /dev/null; then
        echo "$tool is needed to build QEMU. Install meson, ninja and pkg-config with Homebrew: brew install meson ninja pkgconf" >&2
        exit 69
    fi
done

# The name, version, URL and SHA-256 of each source archive, in the order they're built. libusb is only needed to build
# usbredir, which always builds its host library: QEMU only uses usbredir's parser, and doesn't use libusb itself.
PACKAGES=(
    "libffi 3.8.3 https://github.com/libffi/libffi/releases/download/v3.8.3/libffi-3.8.3.tar.gz ec4eced49619165c5a18a66b00a0a501250e74eb1b0e7b6547c8beabf95a98e2"
    "pcre2 10.49 https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.49/pcre2-10.49.tar.bz2 53c156e1ba416a20da8e65395daa132da0d80e76910424caca3fcdae7831d384"
    "proxy-libintl 0.5 https://github.com/frida/proxy-libintl/archive/refs/tags/0.5.tar.gz f7a1cbd7579baaf575c66f9d99fb6295e9b0684a28b095967cfda17857595303"
    "glib 2.90.2 https://download.gnome.org/sources/glib/2.90/glib-2.90.2.tar.xz edf473b4f5ee70a31d2410622ee605dc4a2c8c46dbc0ec53c9abbaf3960232fd"
    "pixman 0.46.4 https://cairographics.org/releases/pixman-0.46.4.tar.gz d09c44ebc3bd5bee7021c79f922fe8fb2fb57f7320f55e97ff9914d2346a591c"
    "libslirp 4.9.8 https://gitlab.freedesktop.org/slirp/libslirp/-/archive/v4.9.8/libslirp-v4.9.8.tar.gz 8e6419aba575d9b35a188ae3c1f2c4ba5140469100823561122bd890e5b94bae"
    "dtc 1.8.1 https://mirrors.edge.kernel.org/pub/software/utils/dtc/dtc-1.8.1.tar.xz 23526015a6f1550e0541a53fe7acea1b5a11e3697cdf3a3bdc076abc38f6045d"
    "spice-protocol 0.14.5 https://www.spice-space.org/download/releases/spice-protocol-0.14.5.tar.xz baf58449f6e89d19f475899ad5fb9196fdc46c03cc53233f4e39cf2978f9cff7"
    "libusb 1.0.30 https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2 fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf"
    "usbredir 0.15.0 https://www.spice-space.org/download/usbredir/usbredir-0.15.0.tar.xz 6dc2a380277688a068191245dac2ab7063a552999d8ac3ad8e841c10ff050961"
    "qemu 11.1.4 https://download.qemu.org/qemu-11.1.4.tar.xz 2ec793f6eb71425797906837e05f7539df2ba580810d5bcfcbb06f2dc9b07458"
)

DOWNLOADS="$WORK/downloads"
SOURCE_TREES="$WORK/src"
BUILDS="$WORK/build"
PREFIX="$WORK/prefix"

DEPLOYMENT_TARGET="$(sed -n 's/^MACOSX_DEPLOYMENT_TARGET = //p' "$CONFIG/Versions.xcconfig" | head -1)"
[[ -n "$DEPLOYMENT_TARGET" ]] || { echo "MACOSX_DEPLOYMENT_TARGET is missing from Versions.xcconfig" >&2; exit 70 }

# The archive is named after the package as well as the URL, since some URLs end in just the version.
archive_path() {
    local name="$1" url="$3"
    echo "$DOWNLOADS/$name-${url:t}"
}

fetch() {
    local name="$1" version="$2" url="$3" sha256="$4"
    local archive="$(archive_path "$@")"

    if [[ -f "$archive" ]] && echo "$sha256  $archive" | shasum -a 256 -c --status; then
        return
    fi

    echo "Downloading $name $version"
    curl --fail --location --silent --show-error --output "$archive.partial" "$url"
    if ! echo "$sha256  $archive.partial" | shasum -a 256 -c --status; then
        rm -f "$archive.partial"
        echo "The download of $name $version doesn't match its checksum." >&2
        exit 65
    fi
    mv "$archive.partial" "$archive"
}

source_tree() {
    echo "$SOURCE_TREES/$1-$2"
}

unpack() {
    local name="$1" version="$2"
    local tree="$(source_tree "$name" "$version")"

    rm -rf "$tree" "$tree.partial"
    mkdir -p "$tree.partial"
    tar -xf "$(archive_path "$@")" -C "$tree.partial" --strip-components 1
    mv "$tree.partial" "$tree"
}

package_field() {
    local wanted="$1" field="$2" package
    for package in "${PACKAGES[@]}"; do
        local fields=(${=package})
        if [[ "${fields[1]}" == "$wanted" ]]; then
            echo "${fields[$field]}"
            return
        fi
    done
    echo "Unknown package $wanted" >&2
    exit 70
}

tree_of() {
    source_tree "$1" "$(package_field "$1" 2)"
}

meson_build() {
    local name="$1"
    shift
    local build="$BUILDS/$name"

    echo "Building $name"
    meson setup "$build" "$(tree_of "$name")" \
        --prefix="$PREFIX" --libdir=lib --buildtype=release -Ddefault_library=shared --wrap-mode=nodownload \
        "$@" > "$build.log" 2>&1 || { tail -40 "$build.log" >&2; exit 1 }
    meson compile -C "$build" >> "$build.log" 2>&1 || { tail -40 "$build.log" >&2; exit 1 }
    meson install -C "$build" >> "$build.log" 2>&1 || { tail -40 "$build.log" >&2; exit 1 }
}

autotools_build() {
    local name="$1"
    shift
    local build="$BUILDS/$name"

    echo "Building $name"
    mkdir -p "$build"
    (
        cd "$build"
        "$(tree_of "$name")/configure" --prefix="$PREFIX" --disable-static "$@"
        make -j "$(sysctl -n hw.ncpu)"
        make install
    ) > "$build.log" 2>&1 || { tail -40 "$build.log" >&2; exit 1 }
}

for package in "${PACKAGES[@]}"; do
    fetch ${=package}
done

if [[ -n "$SOURCES_ARCHIVE" ]]; then
    echo "Gathering the sources into ${SOURCES_ARCHIVE:t}"
    tar -cf "$SOURCES_ARCHIVE" -C "$DOWNLOADS" $(for package in "${PACKAGES[@]}"; do archive_path ${=package}; done | xargs -n 1 basename) \
        -C "$ROOT/Scripts" build-qemu.sh QEMUPatches
fi

rm -rf "$SOURCE_TREES" "$BUILDS" "$PREFIX"
mkdir -p "$SOURCE_TREES" "$BUILDS" "$PREFIX"

for package in "${PACKAGES[@]}"; do
    unpack ${=package}
done

# Hypervisaur's changes to QEMU, which are described at the top of each patch.
for patch in "$ROOT"/Scripts/QEMUPatches/*.patch(N); do
    patch -d "$(tree_of qemu)" -p1 --forward --quiet < "$patch" || { echo "${patch:t} doesn't apply to QEMU $(package_field qemu 2)" >&2; exit 1 }
done

# glib builds its fallback for libintl, which macOS doesn't have, as a subproject from where its wrap file expects it.
mv "$(tree_of proxy-libintl)" "$(tree_of glib)/subprojects/proxy-libintl-$(package_field proxy-libintl 2)"

# Only what's built here is found: nothing from Homebrew or anywhere else on this Mac.
unset PKG_CONFIG_PATH CPATH LIBRARY_PATH C_INCLUDE_PATH OBJC_INCLUDE_PATH CMAKE_PREFIX_PATH
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig:$PREFIX/share/pkgconfig"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export CC="$(xcrun --find clang)"
export CXX="$(xcrun --find clang++)"
export OBJC="$CC"
export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
# The libraries' install names are rewritten once they're in the app, which needs room in their headers.
export CFLAGS="-arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET -O2 -I$PREFIX/include"
export OBJCFLAGS="$CFLAGS"
export LDFLAGS="-arch arm64 -mmacosx-version-min=$DEPLOYMENT_TARGET -L$PREFIX/lib -Wl,-headerpad_max_install_names"
export PATH="$PREFIX/bin:$PATH"

autotools_build libffi --disable-docs --disable-multi-os-directory
# PCRE2's JIT would need QEMU to be allowed to write executable memory. glib uses PCRE2 for GRegex, which QEMU barely uses.
autotools_build pcre2 --enable-pcre2-8 --disable-pcre2-16 --disable-pcre2-32 --disable-jit
meson_build glib \
    -Dtests=false -Dinstalled_tests=false -Ddocumentation=false -Dxattr=false \
    -Dintrospection=disabled -Dnls=disabled -Dman-pages=disabled -Dsysprof=disabled -Dlibmount=disabled \
    -Dselinux=disabled -Ddtrace=disabled -Dsystemtap=disabled -Dlibelf=disabled -Dglib_debug=disabled
meson_build pixman -Dtests=disabled -Ddemos=disabled -Dgtk=disabled -Dlibpng=disabled
meson_build libslirp
meson_build dtc -Dtools=false -Dtests=false -Dyaml=disabled -Dvalgrind=disabled -Dpython=disabled
meson_build spice-protocol
autotools_build libusb --disable-examples-build --disable-tests-build
meson_build usbredir -Dtools=disabled -Dtests=disabled -Dfuzzing=disabled -Dgit_werror=disabled

# Only what Windows virtual machines use: the Hypervisor framework, the display over D-Bus and VNC, the SPICE agent's
# clipboard, Core Audio, the TPM, user networking for sessions saved before Hypervisaur ran the network itself, and
# USB redirection. Not the Mac display device (pvg), which Windows can't use, and which uses a function the macOS 27 SDK
# has removed.
#
# QEMU is installed laid out like the inside of the app, so that it finds its data, such as the network device's boot
# ROM, in Contents/Resources/QEMU: it looks for its data relative to where its binary is.
echo "Building qemu"
QEMU_BUILD="$BUILDS/qemu"
QEMU_PREFIX="$WORK/qemu"
rm -rf "$QEMU_PREFIX"
mkdir -p "$QEMU_BUILD"
(
    cd "$QEMU_BUILD"
    "$(tree_of qemu)/configure" \
        --prefix="$QEMU_PREFIX" --bindir=MacOS --datadir=Resources --with-suffix=QEMU \
        --target-list=aarch64-softmmu \
        --extra-cflags="$CFLAGS" --extra-ldflags="$LDFLAGS" \
        --enable-hvf --enable-dbus-display --enable-vnc --enable-pixman --enable-spice-protocol \
        --enable-coreaudio --audio-drv-list=coreaudio --enable-tpm --enable-slirp --enable-usb-redir --enable-fdt=system \
        --enable-strip --disable-pvg \
        --disable-docs --disable-tools --disable-guest-agent --disable-plugins --disable-rust \
        --disable-cocoa --disable-gtk --disable-sdl --disable-curses --disable-opengl --disable-spice \
        --disable-libusb --disable-gnutls --disable-nettle --disable-gcrypt --disable-capstone --disable-libssh \
        --disable-vde --disable-zstd --disable-snappy --disable-lzo --disable-png --disable-vnc-jpeg --disable-vnc-sasl \
        --disable-keyring --disable-qcow1 --disable-vdi --disable-vpc --disable-vvfat --disable-parallels --disable-qed \
        --disable-dmg --disable-bochs --disable-cloop --disable-replication
    make -j "$(sysctl -n hw.ncpu)"
    make install
) > "$QEMU_BUILD.log" 2>&1 || { tail -60 "$QEMU_BUILD.log" >&2; exit 1 }

echo "Assembling Build/QEMU"
rm -rf "$OUTPUT"
CONTENTS="$OUTPUT/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Frameworks" "$CONTENTS/Resources/QEMU/Licenses"

QEMU_BINARY="$CONTENTS/MacOS/qemu-system-aarch64"
cp "$QEMU_PREFIX/MacOS/qemu-system-aarch64" "$QEMU_BINARY"

# The libraries from the prefix that a binary links to, as the install names it refers to them by.
prefix_dependencies() {
    otool -L "$1" | tail -n +2 | awk '{ print $1 }' | grep "^$PREFIX/lib/" || true
}

# Copies QEMU's libraries, and theirs, under the names QEMU refers to them by. libslirp is among them, and the network
# helper loads it from the app too.
pending=("$QEMU_BINARY")
while [[ ${#pending[@]} -gt 0 ]]; do
    binary="${pending[1]}"
    pending=("${pending[@]:1}")
    for dependency in $(prefix_dependencies "$binary"); do
        destination="$CONTENTS/Frameworks/${dependency:t}"
        if [[ ! -f "$destination" ]]; then
            cp -L "$dependency" "$destination"
            chmod u+w "$destination"
            pending+=("$destination")
        fi
    done
done

# The libraries are found through the binary that loads them: QEMU looks in the app's Frameworks folder, and each
# library looks next to itself, so that the network helper can load libslirp, and libslirp its own libraries.
for library in "$CONTENTS/Frameworks"/*.dylib; do
    install_name_tool -id "@rpath/${library:t}" "$library" 2> /dev/null
    install_name_tool -add_rpath "@loader_path" "$library" 2> /dev/null
done
install_name_tool -add_rpath "@executable_path/../Frameworks" "$QEMU_BINARY" 2> /dev/null
for binary in "$QEMU_BINARY" "$CONTENTS/Frameworks"/*.dylib; do
    for dependency in $(prefix_dependencies "$binary"); do
        install_name_tool -change "$dependency" "@rpath/${dependency:t}" "$binary" 2> /dev/null
    done
    strip -x "$binary"
    # Rewriting the binary invalidates the linker's signature. The app's build phase signs it properly.
    codesign --force --sign - "$binary" 2> /dev/null
done

# QEMU installs firmware for every architecture. The app only needs the UEFI firmware for ARM, the boot ROM of the
# virtio network device, and the keyboard layouts that QEMU's VNC server reads.
QEMU_DATA="$QEMU_PREFIX/Resources/QEMU"
cp "$QEMU_DATA/edk2-aarch64-code.fd" "$QEMU_DATA/edk2-arm-vars.fd" "$QEMU_DATA/efi-virtio.rom" "$CONTENTS/Resources/QEMU/"
cp -R "$QEMU_DATA/keymaps" "$CONTENTS/Resources/QEMU/"

{
    echo "# Built by Scripts/build-qemu.sh for macOS $DEPLOYMENT_TARGET and later. Name, version, source and its SHA-256."
    for package in "${PACKAGES[@]}"; do
        echo "$package"
    done
} > "$CONTENTS/Resources/QEMU/Versions.txt"

for package in "${PACKAGES[@]}"; do
    fields=(${=package})
    tree="$(source_tree "${fields[1]}" "${fields[2]}")"
    # libusb is only used to build usbredir, and isn't part of the app.
    [[ "${fields[1]}" == libusb ]] && continue
    [[ "${fields[1]}" == proxy-libintl ]] && tree="$(tree_of glib)/subprojects/proxy-libintl-${fields[2]}"
    # Some licence files are links into a LICENSES folder, which is copied too; dtc names its licences after them.
    licenses=("$tree"/(COPYING|LICENSE|LICENCE|COPYRIGHT|README.license|BSD-2-Clause|GPL)*(N-.) "$tree"/LICENSES/*(N-.))
    # The UEFI firmware comes with QEMU, under licences of its own.
    [[ "${fields[1]}" == qemu ]] && licenses+=("$tree/pc-bios/edk2-licenses.txt")
    if [[ ${#licenses[@]} -eq 0 ]]; then
        echo "No licence found for ${fields[1]}" >&2
        exit 70
    fi
    mkdir -p "$CONTENTS/Resources/QEMU/Licenses/${fields[1]}"
    cp ${(u)licenses} "$CONTENTS/Resources/QEMU/Licenses/${fields[1]}/"
done

# Checks that nothing refers to where it was built or to Homebrew, and that QEMU has what Hypervisaur needs.
for binary in "$QEMU_BINARY" "$CONTENTS/Frameworks"/*.dylib; do
    if otool -L "$binary" | tail -n +2 | grep -q -e "$WORK" -e /opt/homebrew -e /usr/local; then
        echo "${binary:t} still refers to libraries outside the app:" >&2
        otool -L "$binary" >&2
        exit 70
    fi
    if otool -l "$binary" | grep -A2 LC_RPATH | grep -q -e "$WORK" -e /opt/homebrew -e /usr/local; then
        echo "${binary:t} still searches for libraries outside the app." >&2
        exit 70
    fi
done

DEVICES="$("$QEMU_BINARY" -machine virt -device help)"
for device in usb-redir qemu-xhci usb-audio usb-storage nvme virtio-net-pci virtio-gpu-pci tpm-tis-device virtio-serial-pci; do
    if ! grep -q "name \"$device\"" <<< "$DEVICES"; then
        echo "The QEMU that was built doesn't have the $device device." >&2
        exit 70
    fi
done

# Starts QEMU with the devices that Windows virtual machines have, as Hypervisaur does, so that anything a device needs
# that isn't in the app is found here rather than when a virtual machine starts. It runs QEMU's emulator rather than the
# Hypervisor framework, which this copy of QEMU isn't signed for, and leaves out the TPM, which needs swtpm.
CHECK="$WORK/check"
rm -rf "$CHECK"
mkdir -p "$CHECK"
cp "$CONTENTS/Resources/QEMU/edk2-arm-vars.fd" "$CHECK/vars.fd"
mkfile -n 64m "$CHECK/disk.img"
mkfile -n 16m "$CHECK/drivers.img"
for display in ramfb virtio-gpu-pci,xres=1920,yres=1080; do
    "$QEMU_BINARY" \
        -nodefaults -machine virt -accel tcg -cpu max -smp 2 -m 1024M -rtc base=localtime -boot menu=on,splash-time=0 \
        -drive "if=pflash,format=raw,readonly=on,file=$CONTENTS/Resources/QEMU/edk2-aarch64-code.fd" \
        -drive "if=pflash,format=raw,file=$CHECK/vars.fd" \
        -device "$display" \
        -device qemu-xhci,id=xhci -device usb-kbd,bus=xhci.0 -device usb-tablet,bus=xhci.0 \
        -drive "if=none,id=disk0,format=raw,file=$CHECK/disk.img" -device nvme,drive=disk0,serial=VBCHECK,bootindex=0 \
        -drive "if=none,id=drivers,format=raw,file=$CHECK/drivers.img,readonly=on" -device usb-storage,bus=xhci.0,drive=drivers,removable=on \
        -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
        -audiodev coreaudio,id=audio0 -device usb-audio,id=sound,bus=xhci.0,audiodev=audio0 \
        -device virtio-serial-pci,id=vbserial \
        -chardev "file,id=vbstatus,path=$CHECK/status" -device virtserialport,bus=vbserial.0,chardev=vbstatus,name=check.status \
        -chardev qemu-vdagent,id=vdagent,clipboard=on -device virtserialport,bus=vbserial.0,chardev=vdagent,name=com.redhat.spice.0 \
        -chardev "socket,id=usbredir0,path=$CHECK/usbredir.sock,server=on,wait=off" -device usb-redir,chardev=usbredir0,bus=xhci.0 \
        -display dbus,p2p=yes -vnc "unix:$CHECK/vnc.sock" -qmp "unix:$CHECK/qmp.sock,server=on,wait=off" -S \
        > "$CHECK/qemu.log" 2>&1 &
    check_pid=$!
    sleep 3
    if ! kill -0 "$check_pid" 2> /dev/null; then
        wait "$check_pid" || true
        echo "The QEMU that was built can't start a virtual machine with Hypervisaur's devices:" >&2
        cat "$CHECK/qemu.log" >&2
        exit 70
    fi
    kill "$check_pid"
    wait "$check_pid" 2> /dev/null || true
done
rm -rf "$CHECK"

echo "Built QEMU $(package_field qemu 2) in ${OUTPUT#$ROOT/}"
