#!/bin/zsh
# Builds the QEMU that runs Windows guests and Linux guests with graphics acceleration, with what it
# needs to run from inside the app, and prints the folder it is in. scripts/bundle-app.sh copies that
# folder into the app. The other build scripts run this; there is rarely a reason to run it by hand.
#   scripts/build-qemu.sh
#
# Only what a Mac needs is built: the one machine for 64-bit ARM, run on Apple's Hypervisor framework
# with no emulator, CoreAudio, 9p shared folders, a VNC server for the app to show the screen through,
# and SPICE with OpenGL for machines with graphics acceleration. Their OpenGL is replayed on the Mac's
# GPU by virglrenderer through ANGLE, which draws with Metal, and the app shows it with CocoaSpice. The
# patches in Native/QEMU carry what that takes on macOS, after UTM's. Windows guests get a TPM 2.0 from
# swtpm, with libtpms, which runs next to QEMU.
#
# Experimental Direct3D for Windows guests is included by default. Windows' driver hands its Direct3D
# calls to virglrenderer's render server, which replays them on one of two backends. DXMT turns
# Direct3D 11 into Metal; its shader translator is built with LLVM 15, which makes the first build far
# longer. d3dmetal-native runs them on Apple's D3DMetal, from the Game Porting Toolkit, which has
# Direct3D 12 besides. D3DMetal isn't built or brought here: the user installs it. Its code is for Intel
# processors, so the render server has an Intel half for it, which Rosetta runs. Set
# SWIFTVM_QEMU_DIRECT3D=0 to leave Direct3D out while keeping Linux graphics acceleration.
#
# Every source is pinned in Native/QEMU/sources.tsv by its checksum, and every library that goes in is
# built from them, for the macOS the app runs on. The tools to build with are Homebrew's:
#   brew install cmake ninja meson pkgconf gettext python autoconf automake libtool libtasn1
# and Xcode's Metal toolchain: xcodebuild -downloadComponent MetalToolchain
#
# QEMU is GPL. What goes into the app carries the licences and says where the source is, which is also
# what the README in the result is for. The result is kept in .build/qemu and used again until this
# script or what is in Native/QEMU change.
set -euo pipefail
script=${0:A}
root=${script:h:h}
source "$root/scripts/common.sh"

qemu_version=11.1.2
native=$root/Native/QEMU
bridge=$root/Packages/SwiftVMKit/Sources/GuestDisplayBridge/include
direct3d=$([[ ${SWIFTVM_QEMU_DIRECT3D:-1} == 1 ]] && print yes || print no)
# The app runs on macOS 26 and later, as its packages say, and so has what it brings.
export MACOSX_DEPLOYMENT_TARGET=26.0
# Everything that isn't asked for here is left out.
configure_options=(
    --target-list=aarch64-softmmu --without-default-features
    --enable-hvf --disable-tcg --enable-coreaudio --enable-pixman --enable-fdt=internal --enable-virtfs
    --enable-vnc --enable-spice --enable-opengl --enable-virglrenderer --enable-tpm --enable-libusb
    --disable-docs --disable-tools --disable-werror --enable-trace-backends=nop
)

brew_prefix=${HOMEBREW_PREFIX:-/opt/homebrew}
for tool in cmake ninja meson pkg-config clang xcrun autoreconf glibtoolize; do
    (( $+commands[$tool] )) || fail "Building QEMU takes $tool, which isn't installed: brew install cmake ninja meson pkgconf gettext python autoconf automake libtool libtasn1"
done
# swtpm's configure asks for libtasn1, which only its certificate tools link, and those aren't built.
pkg-config --exists libtasn1 || fail "Building QEMU takes libtasn1, which isn't installed: brew install libtasn1"
xcrun -sdk macosx metal --version > /dev/null 2>&1 || fail "Building QEMU's display takes Xcode's Metal toolchain: xcodebuild -downloadComponent MetalToolchain"
# QEMU's build reads TOML, which Python's own library does from 3.11 on, and the sources are unpacked
# with tarfile's safe filter, from 3.11.4 on.
python=""
for candidate in $brew_prefix/bin/python3 /usr/bin/python3 ${commands[python3]:-}; do
    if [[ -x $candidate ]] && "$candidate" -c 'import tomllib, tarfile; tarfile.data_filter' 2> /dev/null; then
        python=$candidate
        break
    fi
done
[[ -n $python ]] || fail "Building QEMU takes Python 3.11.4 or newer: brew install python"

# What the result depends on: this script, Native/QEMU, the display's interface, and whether Direct3D
# is in.
key=$( { cat "$script" "$native"/* "$bridge"/*; print -r -- "$direct3d"; } | shasum -a 256 | cut -c1-12)
cache=$root/.build/qemu
result=$cache/$qemu_version-$key/QEMU
if [[ -x $result/bin/qemu-system-aarch64 && -f $result/lib/libSwiftVMDisplay.dylib ]]; then
    print -r -- "$result"
    exit 0
fi

# The sources stay, unpacked, and the libraries made from them, for the next build to go faster. The
# rest of a build goes when it ends.
sources=$cache/sources prefix=$cache/prefix
# What is built for Intel Macs, for the render server's half that runs D3DMetal. Not named with a
# hyphen, which earlier results are, and are deleted by.
intel_prefix=$cache/intel intel_cross=$cache/intel.cross
mkdir -p "$sources" "$prefix"
work=$(mktemp -d "$cache/work.XXXXXX")
log=$cache/build.log
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM HUP

fetch_sources() {
    local name checksum url part archive
    while IFS=$'\t' read -r name checksum url part; do
        [[ $part == all || $direct3d == yes ]] || continue
        archive=$sources/$name
        if [[ ! -f $archive || $(shasum -a 256 "$archive" | cut -d' ' -f1) != $checksum ]]; then
            print -u2 "Downloading $name…"
            curl --fail --silent --show-error --location --retry 3 -o "$archive.download" "$url" \
                || fail "$name couldn't be downloaded from $url."
            [[ $(shasum -a 256 "$archive.download" | cut -d' ' -f1) == $checksum ]] \
                || fail "$name from $url isn't the one Native/QEMU/sources.tsv names: its checksum differs."
            mv "$archive.download" "$archive"
        fi
    done < "$native/sources.tsv"
}

# Unpacks the archive $1 into the sources, as $2, with the patches after it applied. A source whose
# archive, patches or macOS have changed since it was unpacked is unpacked again: its build, which is
# kept with it, wouldn't see a new macOS and would keep what it compiled for the old one.
unpack() {
    local archive=$sources/$1 directory=$sources/$2 stamp
    shift 2
    stamp=$( { print -r -- "$MACOSX_DEPLOYMENT_TARGET"; shasum -a 256 "$archive"; (( $# == 0 )) || cat "$@"; } | shasum -a 256 | cut -d' ' -f1)
    [[ -f $directory/.swiftvm-stamp && $(<"$directory/.swiftvm-stamp") == $stamp ]] && return 0
    rm -rf "$directory" "$sources/.unpacking"
    mkdir "$sources/.unpacking"
    # Python's safe filter, except that links out of the tree are left out rather than failing the
    # whole archive: QEMU's carries one for a firmware build this doesn't make.
    "$python" - "$archive" "$sources/.unpacking" <<'PY'
import sys, tarfile
def keep(member, path):
    if member.issym() and member.linkname.startswith('/'):
        return None
    return tarfile.data_filter(member, path)
with tarfile.open(sys.argv[1]) as source:
    source.extractall(sys.argv[2], filter=keep)
PY
    local unpacked=("$sources/.unpacking"/*(N))
    (( ${#unpacked} == 1 )) || fail "${archive:t} doesn't unpack into one folder."
    mv "$unpacked[1]" "$directory"
    rmdir "$sources/.unpacking"
    local patch_file
    for patch_file in "$@"; do
        patch --batch --forward -d "$directory" -p1 < "$patch_file" > /dev/null \
            || fail "${patch_file:t} doesn't apply to ${archive:t}."
    done
    print -r -- "$stamp" > "$directory/.swiftvm-stamp"
}

meson_build() {
    local directory=$1
    shift
    local reconfigure=()
    # Meson keeps the dependencies it found from one setup to the next, and with them Homebrew's
    # versioned folders, which go when Homebrew moves to another version.
    [[ ! -f $directory/build/build.ninja ]] || reconfigure=(--reconfigure --clearcache)
    meson setup $reconfigure "$directory/build" "$directory" --prefix="$prefix" --libdir=lib --buildtype=release -Dauto_features=disabled "$@"
    meson compile -C "$directory/build"
    meson install -C "$directory/build"
}

# Builds the Meson project in $1 for Intel Macs, as meson_build does for this one, in a folder of its
# own. pkg-config finds only what was built for Intel, and nothing that is built is run: this Mac
# needn't have Rosetta to build it.
intel_meson_build() {
    local directory=$1
    shift
    local reconfigure=()
    [[ ! -f $directory/build-x86_64/build.ninja ]] || reconfigure=(--reconfigure --clearcache)
    PKG_CONFIG_PATH=$intel_prefix/lib/pkgconfig PKG_CONFIG_LIBDIR=$intel_prefix/lib/pkgconfig \
        meson setup $reconfigure "$directory/build-x86_64" "$directory" --cross-file "$intel_cross" --prefix="$intel_prefix" \
        --libdir=lib --buildtype=release -Dauto_features=disabled "-Dpkg_config_path=$intel_prefix/lib/pkgconfig" "$@"
    meson compile -C "$directory/build-x86_64"
    meson install -C "$directory/build-x86_64"
}

# Puts the directx-native unpacked as $1 where the Meson project in $2 looks for its subproject, so that
# the build fetches nothing. Each project takes the one it was pinned with, as its own.
provide_directx_native() {
    mkdir -p "$2/subprojects"
    ln -sfn "$sources/$1" "$2/subprojects/directx-native"
}

# Configures the autotools project in $1, in its own folder, with the options after it. Its scripts are
# made once, as its releases come without them. They look for OpenSSL where the compiler does, which
# the one built here isn't.
autotools_configure() {
    local directory=$1
    shift
    (
        cd "$directory"
        [[ -x configure ]] || NOCONFIGURE=1 LIBTOOLIZE=glibtoolize ./autogen.sh
        CPPFLAGS="$(pkg-config --cflags openssl)" LDFLAGS="$(pkg-config --libs-only-L openssl)" \
            ./configure --prefix="$prefix" --libdir="$prefix/lib" --disable-static --disable-dependency-tracking "$@"
    )
}

# The TPM that Windows guests get: swtpm, on libtpms. Only swtpm itself is built, not its tools for
# setting a TPM up with certificates: QEMU's guests start with an empty one.
build_tpm() {
    unpack libtpms-0.10.2.tar.gz libtpms
    autotools_configure "$sources/libtpms" --with-openssl --with-tpm2 --without-tpm1 --disable-hardening
    make -C "$sources/libtpms" -j"$(sysctl -n hw.ncpu)"
    make -C "$sources/libtpms" install
    unpack swtpm-0.10.2.tar.gz swtpm
    autotools_configure "$sources/swtpm" --with-openssl --without-gnutls --without-seccomp --without-cuse --without-selinux \
        --disable-tests --disable-hardening
    make -C "$sources/swtpm/src/utils" -j"$(sysctl -n hw.ncpu)"
    make -C "$sources/swtpm/src/swtpm" -j"$(sysctl -n hw.ncpu)"
    make -C "$sources/swtpm/src/swtpm" install
}

build_libraries() {
    if [[ ! -x $cache/tools/bin/python3 ]]; then "$python" -m venv "$cache/tools"; fi
    "$cache/tools/bin/python3" -m pip install --quiet PyYAML==6.0.3 pyparsing==3.2.3 six==1.17.0
    # Some of the projects run their generators with Meson's own Python, which needs these too.
    export PYTHONPATH=$("$cache/tools/bin/python3" -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
    export PKG_CONFIG_PATH=$prefix/lib/pkgconfig:$prefix/share/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}
    export PATH=$cache/tools/bin:$brew_prefix/opt/gettext/bin:$PATH
    local jobs=$(sysctl -n hw.ncpu)

    # What glib and the rest stand on. The system's libffi, zlib and libiconv do for the others.
    unpack gettext-1.0.tar.gz gettext
    (
        # Only libintl, which is all glib takes of gettext. configure finds that macOS's iconv fails its
        # test, which Homebrew also overrides: libintl uses it the way macOS supports.
        cd "$sources/gettext/gettext-runtime"
        [[ -f Makefile ]] || am_cv_func_iconv_works=yes ./configure --prefix="$prefix" --libdir="$prefix/lib" --disable-static \
            --disable-dependency-tracking --disable-java --disable-csharp --disable-libasprintf
        make -C intl -j"$jobs"
        make -C intl install
    )
    unpack pcre2-10.49.tar.bz2 pcre2
    (
        cd "$sources/pcre2"
        [[ -f Makefile ]] || ./configure --prefix="$prefix" --libdir="$prefix/lib" --disable-static --disable-dependency-tracking --enable-jit
        make -j"$jobs"
        make install
    )
    # What QEMU hands a guest this Mac's USB devices with.
    unpack libusb-1.0.30.tar.bz2 libusb "$native"/libusb-*.patch
    (
        # pipe2 came with macOS 27, and configure finds it whatever macOS the result is to run on.
        cd "$sources/libusb"
        [[ -f Makefile ]] || ac_cv_func_pipe2=no ./configure --prefix="$prefix" --libdir="$prefix/lib" --disable-static --disable-dependency-tracking
        make -j"$jobs"
        make install
    )
    unpack openssl-3.5.10.tar.gz openssl
    (
        cd "$sources/openssl"
        [[ -f Makefile ]] || ./Configure darwin64-arm64-cc enable-ec_nistp_64_gcc_128 no-ssl3 no-ssl3-method no-zlib no-tests no-docs \
            shared --prefix="$prefix" --libdir=lib
        make -j"$jobs"
        make install_sw
    )
    unpack pixman-0.46.4.tar.gz pixman
    meson_build "$sources/pixman" -Da64-neon=enabled -Dtests=disabled -Ddemos=disabled
    unpack glib-2.90.3.tar.xz glib "$native/glib-pipe2.patch"
    meson_build "$sources/glib" -Dtests=false -Dintrospection=disabled -Ddtrace=disabled -Dbsymbolic_functions=false \
        "-Dc_args=-I$prefix/include" "-Dc_link_args=-L$prefix/lib"

    unpack spice-protocol-0.14.5.tar.xz spice-protocol
    meson_build "$sources/spice-protocol"
    unpack libjpeg-turbo-3.1.2.tar.gz libjpeg-turbo
    cmake -S "$sources/libjpeg-turbo" -B "$sources/libjpeg-turbo/build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DENABLE_STATIC=OFF -DWITH_TURBOJPEG=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF
    cmake --build "$sources/libjpeg-turbo/build"
    # CMake's install edits the library's search paths in place, even when it is up to date already.
    rm -f "$prefix"/lib/libjpeg*.dylib(N)
    cmake --install "$sources/libjpeg-turbo/build"
    unpack json-glib-1.10.0.tar.xz json-glib
    meson_build "$sources/json-glib" -Dintrospection=disabled -Dtests=false
    unpack libucontext.tar.gz libucontext
    meson_build "$sources/libucontext" -Ddefault_library=static -Dfreestanding=true
    # The display needs neither video pipelines nor SPICE's audio: QEMU plays through CoreAudio.
    unpack gstreamer-1.19.1.tar.xz gstreamer
    meson_build "$sources/gstreamer" -Dgst_parse=false -Dtests=disabled -Dexamples=disabled -Dbenchmarks=disabled -Dtools=disabled -Dintrospection=disabled
    unpack gst-plugins-base-1.19.1.tar.xz gst-plugins-base "$sources/gst-plugins-base-1.19.1.patch"
    meson_build "$sources/gst-plugins-base" -Dtests=disabled -Dexamples=disabled -Dtools=disabled -Dgl=disabled -Dintrospection=disabled
    unpack spice-0.16.0.tar.bz2 spice "$native/spice-server.patch" "$native/spice-input-lifetime.patch"
    meson_build "$sources/spice" -Dlz4=false -Dsasl=false -Dgstreamer=no -Dmanual=false -Dtests=false
    unpack spice-gtk-0.42.tar.xz spice-gtk "$sources/spice-gtk-0.42.patch"
    meson_build "$sources/spice-gtk" -Dcoroutine=libucontext -Dintrospection=disabled -Dgtk=disabled -Dwebdav=disabled -Dusbredir=disabled -Dwayland-protocols=disabled

    # ANGLE as UTM's WebKit carries it, which shares its textures with Metal. A sparse checkout leaves
    # the rest of WebKit out.
    if [[ ! -d $sources/WebKit/.git ]]; then
        git clone --quiet --filter=tree:0 --no-checkout https://github.com/utmapp/WebKit.git "$sources/WebKit"
        git -C "$sources/WebKit" sparse-checkout set Source/ThirdParty/ANGLE Configurations Tools/ccache
    fi
    local angle=$sources/WebKit/Source/ThirdParty/ANGLE angle_patch=$native/angle-dylibs.patch
    if [[ $(git -C "$sources/WebKit" rev-parse HEAD 2> /dev/null) != ed78ab6e1a37f4f11583a0bd038f22ec91f3ff10 || ! -f $angle/.swiftvm-patched ]]; then
        git -C "$sources/WebKit" checkout --quiet --force ed78ab6e1a37f4f11583a0bd038f22ec91f3ff10
        patch --batch -d "$angle" -p1 < "$angle_patch" > /dev/null || fail "${angle_patch:t} doesn't apply to ANGLE."
        touch "$angle/.swiftvm-patched"
    fi
    local angle_build=(xcodebuild archive -archivePath "$prefix/ANGLE" -scheme ANGLE -sdk macosx -arch arm64 -configuration Release
        WEBCORE_LIBRARY_DIR=/usr/local/lib NORMAL_UMBRELLA_FRAMEWORKS_DIR= CODE_SIGNING_ALLOWED=NO GCC_TREAT_WARNINGS_AS_ERRORS=NO
        MACOSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET 'WK_LIBCPP_ASSERTIONS_CFLAGS_MACOS_SINCE_1400=-D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_EXTENSIVE')
    # Xcode keeps what it built outside the cache, so ANGLE is built again only when what goes into it
    # changes, rather than from the start whenever anything else does.
    local angle_stamp=$( { print -r -- "${angle_build[*]}"; git -C "$sources/WebKit" rev-parse HEAD; cat "$angle_patch"; xcodebuild -version; } | shasum -a 256 | cut -d' ' -f1)
    if [[ ! -f $prefix/ANGLE.xcarchive/.swiftvm-stamp || $(<"$prefix/ANGLE.xcarchive/.swiftvm-stamp") != $angle_stamp ]]; then
        (cd "$angle" && $angle_build)
        print -r -- "$angle_stamp" > "$prefix/ANGLE.xcarchive/.swiftvm-stamp"
    fi
    cp -R "$prefix/ANGLE.xcarchive/Products/usr/local/lib/" "$prefix/lib/"
    cp -R "$angle/include/" "$prefix/include/"
    unpack epoxy.tar.gz epoxy "$native/epoxy-dylibs.patch"
    meson_build "$sources/epoxy" -Dtests=false -Dglx=no -Degl=yes -Dx11=false "-Dc_args=-I$prefix/include"
    unpack virglrenderer.tar.gz virglrenderer "$native/virglrenderer-dual-source.patch" "$native/virglrenderer-integer-select.patch"
    unpack directx-native-virglrenderer.tar.gz directx-native-virglrenderer
    provide_directx_native directx-native-virglrenderer "$sources/virglrenderer"
    local virglrenderer_options=(-Dtests=false -Dvtest=false -Dvenus=false -Dneptune=true -Dcheck-gl-errors=false
        -Drender-server-mode=process --wrap-mode=nodownload --force-fallback-for=directx-native "-Dc_args=-I$prefix/include")
    meson_build "$sources/virglrenderer" $virglrenderer_options

    [[ $direct3d == yes ]] || return 0
    # DXMT's shader translator takes LLVM 15: its libraries alone, apart from any LLVM on this Mac.
    unpack llvm-project-15.0.7.src.tar.xz llvm-project
    cmake -S "$sources/llvm-project/llvm" -B "$sources/llvm-project/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$prefix/llvm15" -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_TERMINFO=OFF \
        -DLLVM_TARGETS_TO_BUILD= -DLLVM_BUILD_TOOLS=OFF -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_VERSION_PRINTER_SHOW_HOST_TARGET_INFO=OFF
    cmake --build "$sources/llvm-project/build"
    cmake --install "$sources/llvm-project/build"
    unpack directx.tar.gz directx-headers
    unpack dxmt.tar.gz dxmt "$native/dxmt-shared-resource-initialization.patch" "$native/dxmt-shared-resource-tests.patch"
    if [[ ! -e $sources/dxmt/include/native/directx/d3d11.h ]]; then
        rmdir "$sources/dxmt/include/native/directx"
        ln -s ../../../directx-headers "$sources/dxmt/include/native/directx"
    fi
    unpack directx-native.tar.gz directx-native
    provide_directx_native directx-native "$sources/dxmt"
    # directx-native's headers stay out of the prefix, where they would stand in for the ones
    # virglrenderer was pinned with.
    meson_build "$sources/dxmt" -Dnative_llvm_path="$prefix/llvm15" --wrap-mode=nodownload --force-fallback-for=directx-native \
        -Ddirectx-native:install_headers=false

    # The render server's half for Intel, which Rosetta runs for D3DMetal. virglrenderer won't be set
    # up without an epoxy for the same processor, although that half draws no OpenGL and loads none:
    # Linux's OpenGL is drawn by the half for this Mac.
    cat > "$intel_cross" <<'EOF'
[binaries]
c = ['clang', '-arch', 'x86_64']
cpp = ['clang++', '-arch', 'x86_64']
objc = ['clang', '-arch', 'x86_64']
objcpp = ['clang++', '-arch', 'x86_64']
ar = 'ar'
strip = 'strip'
pkg-config = 'pkg-config'

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'darwin'
subsystem = 'macos'
kernel = 'xnu'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
EOF
    mkdir -p "$intel_prefix"
    intel_meson_build "$sources/epoxy" -Dtests=false -Dglx=no -Degl=yes -Dx11=false "-Dc_args=-I$prefix/include"
    intel_meson_build "$sources/virglrenderer" $virglrenderer_options
    # D3DMetal's host, for Intel processors, as D3DMetal's code is. It finds D3DMetal where the app says; the place
    # it would look otherwise, in its own sources, is one that can't be.
    unpack d3dmetal-native.tar.gz d3dmetal-native
    provide_directx_native directx-native "$sources/d3dmetal-native"
    intel_meson_build "$sources/d3dmetal-native" -Dtests=disabled --wrap-mode=nodownload --force-fallback-for=directx-native \
        -Ddirectx-native:install_headers=false -Ddev_framework_path=/dev/null/D3DMetal.framework/Versions/A/D3DMetal
}

# The library the app shows a machine's screen with: CocoaSpice, UTM's SPICE client for Metal, and
# SpiceDisplay.m, which gives it the interface in GuestDisplayBridge.
build_display() {
    unpack cocoaspice-pinned.tar.gz cocoaspice "$native/cocoaspice-renderer.patch" "$native/cocoaspice-screenshot.patch" \
        "$native/cocoaspice-seamless.patch"
    local cocoa=$sources/cocoaspice
    local renderer=$cocoa/Sources/CocoaSpiceRenderer client=$cocoa/Sources/CocoaSpice module=$work/display-module objects=$work/display-objects
    mkdir -p "$module/CocoaSpiceRenderer" "$objects" "$prefix/share/CocoaSpice_CocoaSpiceRenderer.bundle"
    cp "$renderer"/include/*.h "$module/CocoaSpiceRenderer/"
    print 'module CocoaSpiceRenderer { umbrella header "CocoaSpiceRenderer.h" export * }' > "$module/CocoaSpiceRenderer/module.modulemap"
    local flags=(-fobjc-arc -fmodules -O2 -arch arm64 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -I"$module" -I"$client" -I"$client/include" -I"$renderer/include" -I"$bridge")
    flags+=(${(z)$(pkg-config --cflags spice-client-glib-2.0 gstreamer-1.0)})
    local compiled=() file
    for file in "$client"/*.m "$renderer/CSMetalRenderer.m" "$native/SpiceDisplay.m"; do
        case ${file:t} in gst_ios_init.m|CSUSBDevice.m|CSUSBManager.m) continue ;; esac
        clang $flags -c "$file" -o "$objects/${file:t:r}.o"
        compiled+=("$objects/${file:t:r}.o")
    done
    clang -dynamiclib -arch arm64 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -install_name @rpath/libSwiftVMDisplay.dylib $compiled \
        -framework AppKit -framework Metal -framework MetalKit -framework IOSurface -framework QuartzCore -framework CoreGraphics \
        ${(z)$(pkg-config --libs spice-client-glib-2.0 gstreamer-1.0)} -o "$prefix/lib/libSwiftVMDisplay.dylib"
    xcrun -sdk macosx metal -c "$renderer/CSShaders.metal" -I"$renderer/include" -o "$objects/CSShaders.air"
    xcrun -sdk macosx metallib "$objects/CSShaders.air" -o "$prefix/share/CocoaSpice_CocoaSpiceRenderer.bundle/default.metallib"
}

build_qemu() {
    # Its build stays with the sources, and goes with them when its patches change, so that the next
    # compiles only what changed. configure sets Meson up afresh each time.
    unpack qemu-$qemu_version.tar.xz qemu "$native"/qemu-*.patch
    mkdir -p "$sources/qemu/build"
    (
        cd "$sources/qemu/build"
        ../configure --python="$python" --prefix=/ --extra-cflags="-I$prefix/include" $configure_options
        ninja qemu-system-aarch64
    )
}

typeset -A copied
# Copies the libraries $1 loads into lib/, as far as they aren't the system's, and the ones those load
# in turn. Each is found by its name next to the others, wherever the result goes.
copy_libraries() {
    local file=$1 reference original name
    # otool heads what each half of a universal file loads with the half's name, ending in a colon.
    for reference in $(otool -L "$file" | awk '!/:$/ { print $1 }'); do
        [[ $reference == /usr/lib/* || $reference == /System/* ]] && continue
        name=${reference:t}
        [[ $name == ${file:t} ]] && continue
        original=$reference
        [[ $reference != @* ]] || original=$prefix/lib/$name
        if [[ -z ${copied[$name]:-} ]]; then
            [[ -f $original ]] || fail "QEMU needs $original, which isn't there."
            cp -L "$original" "$out/lib/$name"
            chmod u+w "$out/lib/$name"
            copied[$name]=1
            install_name_tool -id "@rpath/$name" "$out/lib/$name" 2> /dev/null
            copy_libraries "$out/lib/$name"
        fi
        install_name_tool -change "$reference" "@rpath/$name" "$file" 2> /dev/null
    done
}

# Imports newer than the app's macOS which the code checks for before it uses them, as file:name.
checked_imports=()
# Prints what the Mach-O file $1 imports that came after the macOS the app runs on. There, a weak import
# is missing and crashes what calls it, and any other keeps the file from loading. clang knows from the
# SDK's headers when each came. It can't tell for what no header declares, nor for C++.
newer_imports() {
    local architecture answer
    for architecture in $(lipo -archs "$1"); do
        # The last line is there to be told about, which shows that clang got through all of them.
        nm -arch "$architecture" -m -u "$1" | awk -v file="${1:t}" -v checked=" ${checked_imports[*]} " '
            BEGIN { print "#import <Foundation/Foundation.h>\n#import <sqlite3.h>\n#import <zlib.h>" }
            / external _/ {
                library = name = $0
                sub(/.*\(from /, "", library); sub(/\).*/, "", library)
                sub(/.* external _/, "", name); sub(/ .*/, "", name)
                class = sub(/^OBJC_CLASS_\$_/, "", name)
                sub(/\$.*/, "", name)
                if (/ weak external / && index(checked, " " file ":" name " ")) next
                if (!seen[library]++) print "#if __has_include(<" library "/" library ".h>)\n#import <" library "/" library ".h>\n#endif"
                uses = uses "void use" NR "(void) { " (class ? "[" name " class]" : "(void)&" name) "; }\n"
            }
            END { print uses "void newer(void) __attribute__((availability(macos, introduced=9999)));\nvoid use(void) { newer(); }" }
        ' > "$work/imports.m"
        # What no header declares is an error to it, so it always fails.
        answer=$({ xcrun -sdk macosx clang -arch "$architecture" -fmodules -fsyntax-only -ferror-limit=0 -fno-spell-checking \
            -Wunguarded-availability "$work/imports.m" 2>&1 || true; } | sed -nE "s/.*: '([^']+)' is only available on (macOS [0-9.]+) or newer.*/\1 (\2)/p")
        [[ $answer == *"newer (macOS 9999)" ]] || fail "There is no telling whether ${1:t} needs a later macOS than the app."
        print -r -- "$answer" | sed '$d'
    done | sort -u
}

package() {
    local source_dir=$sources/qemu
    out=$work/QEMU
    mkdir -p "$out/bin" "$out/lib" "$out/share/keymaps" "$out/licenses"
    cp "$source_dir/build/qemu-system-aarch64" "$out/bin/"
    if [[ $direct3d == yes ]]; then
        # One render server with both halves. QEMU starts the Intel one for D3DMetal.
        lipo -create "$prefix/libexec/virgl_render_server" "$intel_prefix/libexec/virgl_render_server" -output "$out/bin/virgl_render_server"
        # That half has nothing of this Mac's to load.
        if otool -arch x86_64 -L "$out/bin/virgl_render_server" | awk '!/:$/ { print $1 }' | grep -q -v -e '^/usr/lib/' -e '^/System/'; then
            fail "The render server's half for Intel loads more than the system's libraries."
        fi
    else
        cp "$prefix/libexec/virgl_render_server" "$out/bin/"
    fi
    cp "$prefix/bin/swtpm" "$out/bin/"
    # What nothing links, as these are opened while QEMU runs: ANGLE by epoxy, and DXMT and
    # d3dmetal-native by virglrenderer.
    local name file search_path minimum newer
    local opened=(libSwiftVMDisplay.dylib libEGL.dylib libGLESv2.dylib)
    [[ $direct3d != yes ]] || opened+=(libdxmt-native.dylib libd3dmetal-native.dylib)
    for name in $opened; do
        if [[ $name == libd3dmetal-native.dylib ]]; then
            cp -L "$intel_prefix/lib/$name" "$out/lib/$name"
        else
            cp -L "$prefix/lib/$name" "$out/lib/$name"
        fi
        chmod u+w "$out/lib/$name"
        copied[$name]=1
        install_name_tool -id "@rpath/$name" "$out/lib/$name"
        copy_libraries "$out/lib/$name"
    done
    for file in "$out"/bin/*; do copy_libraries "$file"; done
    for file in "$out"/bin/* "$out"/lib/*.dylib; do
        # The build's own search paths go; what is left is the place the libraries are in.
        for search_path in $(otool -l "$file" | awk '/cmd LC_RPATH/ { found=1; next } found && $1 == "path" { print $2; found=0 }'); do
            install_name_tool -delete_rpath "$search_path" "$file" 2> /dev/null
        done
        if [[ $file == "$out/bin/"* ]]; then
            install_name_tool -add_rpath @executable_path/../lib "$file" 2> /dev/null
            strip -x "$file" 2> /dev/null
        else
            install_name_tool -add_rpath @loader_path "$file" 2> /dev/null
        fi
        if otool -L "$file" | awk '!/:$/ { print $1 }' | grep -q -e "^$brew_prefix" -e "^$cache"; then
            fail "${file:t} still looks for a library in Homebrew's folder or the build's."
        fi
        # A library built for a later macOS than the app's, as Homebrew builds its own for the one it
        # runs on, keeps the app's QEMU from starting on the earlier one.
        minimum=$(vtool -show-build "$file" | awk '$1 == "minos" { print $2; exit }')
        [[ $(printf '%s\n%s\n' "$minimum" "$MACOSX_DEPLOYMENT_TARGET" | sort -V | tail -1) == "$MACOSX_DEPLOYMENT_TARGET" ]] \
            || fail "${file:t} needs macOS $minimum, and the app runs on $MACOSX_DEPLOYMENT_TARGET."
        newer=$(newer_imports "$file")
        [[ -z $newer ]] || fail "${file:t} uses ${newer//$'\n'/, }, and the app runs on macOS $MACOSX_DEPLOYMENT_TARGET."
    done

    # The firmware comes padded to the 64 MB of the machine's flash, almost all of it zeros. The program
    # takes it without the padding; the template for a machine's own variables is padded again by the
    # app, as a sparse file, when it makes one.
    for name in edk2-aarch64-code.fd edk2-arm-vars.fd; do
        bunzip2 -c "$source_dir/pc-bios/$name.bz2" > "$work/$name"
        "$python" -c '
import sys
data = open(sys.argv[1], "rb").read().rstrip(b"\0")
open(sys.argv[2], "wb").write(data + b"\0" * (-len(data) % 65536))
' "$work/$name" "$out/share/$name"
    done
    # The VNC server won't start without a keyboard layout, although the app hands it keys by their
    # place on the keyboard, which no layout changes.
    cp "$source_dir/pc-bios/keymaps/en-us" "$out/share/keymaps/"
    # CocoaSpice looks for its Metal shaders in a bundle of this name.
    cp -R "$prefix/share/CocoaSpice_CocoaSpiceRenderer.bundle" "$out/share/"
    # Windows' 3D driver, which its guest tools install.
    [[ $direct3d != yes ]] || cp "$sources/viogpu3d-arm64x-signed.zip" "$out/share/"

    cp "$source_dir/COPYING" "$out/licenses/QEMU-COPYING"
    cp "$source_dir/COPYING.LIB" "$out/licenses/QEMU-COPYING.LIB"
    cp "$source_dir/LICENSE" "$out/licenses/QEMU-LICENSE"
    cp "$source_dir/pc-bios/edk2-licenses.txt" "$out/licenses/"
    cp "$native"/*.patch "$native/sources.tsv" "$out/licenses/"
    cp "$script" "$out/licenses/build-qemu.sh"
    [[ $direct3d != yes ]] || cp "$sources"/triton-*LICENSE "$sources"/mesa-* "$out/licenses/"
    "$python" - "$sources" "$out/licenses" "$direct3d" <<'PY'
import pathlib, shutil, sys
source, target = map(pathlib.Path, sys.argv[1:3])
direct3d = sys.argv[3] == 'yes'
for component in source.iterdir():
    if not component.is_dir() or component.name in ('WebKit', 'llvm-project', 'qemu'):
        continue
    if not direct3d and component.name in ('dxmt', 'directx-headers', 'directx-native', 'd3dmetal-native'):
        continue
    for pattern in ('COPYING*', 'LICENSE*', 'LICENCE*'):
        for path in component.glob(pattern):
            dest = target / component.name
            dest.mkdir(exist_ok=True)
            if path.is_file():
                shutil.copy2(path, dest / path.name)
            elif path.is_dir():
                shutil.copytree(path, dest / path.name, dirs_exist_ok=True)
angle = source / 'WebKit/Source/ThirdParty/ANGLE'
for pattern in ('LICENSE*', 'COPYING*'):
    for path in angle.rglob(pattern):
        if path.is_file():
            dest = target / 'ANGLE' / path.relative_to(angle)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, dest)
if direct3d:
    shutil.copy2(source / 'llvm-project/llvm/LICENSE.TXT', target / 'LLVM-LICENSE.TXT')
    shutil.copy2(source / 'dxmt/src/util/dxvk.LICENSE', target / 'DXVK-LICENSE')
PY
    # gettext's own licence is the GPL of its tools. Its libintl is under the LGPL 2.1 or later, as glib is.
    # glib's libffi is the system's.
    cp "$sources/gettext/gettext-runtime/intl/COPYING.LIB" "$out/licenses/gettext/libintl-COPYING.LIB"
    cat > "$out/README.txt" <<EOF
QEMU $qemu_version, built for SwiftVM to run Windows guests and Linux guests with graphics
acceleration.

QEMU is free software under the GNU General Public License, version 2. Its source is at
https://download.qemu.org/qemu-$qemu_version.tar.xz, with the patches in licenses/, and it was
configured with:
  ${configure_options[*]}
licenses/build-qemu.sh, which is scripts/build-qemu.sh in SwiftVM's repository, builds it and
everything else here. licenses/sources.tsv names every source that went in, with its checksum.

qemu-graphics.patch and qemu-hvf-ipa-granule.patch carry graphics acceleration on macOS
over from UTM's QEMU (github.com/utmapp/qemu). qemu-tpm-crb.patch adds the TPM CRB device that
Windows on Arm needs, after UTM's "tpm: introduce TPM CRB SysBus device". qemu-vnc-refresh.patch adjusts VNC's
refresh timing for a local display. The libusb-*.patch and qemu-usb-host-*.patch files keep QEMU to the one USB device
that a guest is handed, and fix how it opens that device and lets go of it.

bin/swtpm is swtpm (BSD 3-Clause), the TPM 2.0 of Windows guests, on libtpms (BSD 3-Clause).

The libraries in lib/ are glib, pixman, OpenSSL, PCRE2, gettext's libintl, SPICE, GStreamer,
json-glib, libjpeg-turbo, libusb, libepoxy, virglrenderer (with directx-native's headers, Apache 2.0),
ANGLE, libtpms and swtpm's own, all built from those sources. SPICE, GStreamer, glib, libusb and
libintl are under the GNU Lesser General Public License 2.1 or later. libSwiftVMDisplay is
CocoaSpice (Apache 2.0) with SwiftVM's display code. The firmware in share/ is EDK II, as it
comes with QEMU's source. The licences are in licenses/.
EOF
    [[ $direct3d != yes ]] || print -r -- "
lib/libdxmt-native.dylib is DXMT (LGPL 2.1), built with LLVM 15. lib/libd3dmetal-native.dylib is
d3dmetal-native (MIT), for Intel Macs, which the Intel half of bin/virgl_render_server loads under
Rosetta. Both carry directx-native (Apache 2.0). d3dmetal-native runs Apple's D3DMetal.framework, from
the Game Porting Toolkit, which is not included: whoever uses it installs it under Apple's licence.
share/viogpu3d-arm64x-signed.zip is the Windows driver from
github.com/osy/kvm-guest-drivers-windows v0.5." >> "$out/README.txt"

    # Signed to run on this Mac, so that it does so by itself. In the app it is signed again.
    for file in "$out"/lib/*.dylib "$out/bin/virgl_render_server" "$out/bin/swtpm"; do
        codesign --force --sign - "$file" 2> /dev/null
    done
    print '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>com.apple.security.hypervisor</key><true/></dict></plist>' > "$work/entitlements.plist"
    codesign --force --sign - --entitlements "$work/entitlements.plist" "$out/bin/qemu-system-aarch64" 2> /dev/null
    "$out/bin/qemu-system-aarch64" --version > /dev/null || fail "The QEMU that was built doesn't run."
    # QEMU lists them on standard error.
    local tpm_types=$("$out/bin/qemu-system-aarch64" -tpmdev help 2>&1 || true)
    [[ $tpm_types == *emulator* ]] || fail "The QEMU that was built has no TPM emulator."
    local devices=$("$out/bin/qemu-system-aarch64" -device help 2>&1 || true)
    [[ $devices == *'"tpm-crb-device"'* ]] || fail "The QEMU that was built has no TPM CRB device."
    [[ $devices == *'"usb-host"'* ]] || fail "The QEMU that was built can't hand a guest USB devices."
    "$out/bin/swtpm" socket --print-capabilities > /dev/null || fail "The swtpm that was built doesn't run."
    if [[ $direct3d == yes ]]; then
        [[ $(lipo -archs "$out/bin/virgl_render_server") == *x86_64* && $(lipo -archs "$out/lib/libd3dmetal-native.dylib") == x86_64 ]] \
            || fail "The render server has no half for D3DMetal."
    fi
}

print -u2 "Building QEMU $qemu_version and its graphics (the first build takes a while)…"
fetch_sources
# zsh leaves errexit off in a subshell whose failure is handled, so it is turned on in there, with the
# failure handled outside.
set +e
(
    set -e
    build_libraries
    build_tpm
    build_display
    build_qemu
) > "$log" 2>&1
built=$?
set -e
(( built == 0 )) || fail "QEMU couldn't be built. What the build said is in $log."$'\n'"$(tail -30 "$log")"
package

# Results of earlier versions of this script are of no use any more.
for earlier in "$cache"/*-*(N/); do
    [[ $earlier == $cache/$qemu_version-$key ]] || rm -rf "$earlier"
done
mkdir -p "${result:h}"
mv "$out" "$result"
print -r -- "$result"
