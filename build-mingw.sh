#!/usr/bin/env bash

set -euo pipefail

root_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$root_dir"

prefix_dir=$PWD/mingw_prefix
mkdir -p "$prefix_dir"
ln -snf . "$prefix_dir/usr"
ln -snf . "$prefix_dir/local"

mpv_source_dir=${MPV_SOURCE_DIR:-$PWD/mpv}
mpv_repo=${MPV_REPO:-https://github.com/178meorg/mpv.git}
mpv_ref=${MPV_REF:-master}

wget="wget -nc --progress=bar:force"
gitclone="git clone --depth=1 --recursive --shallow-submodules"

if [[ -z "${TARGET:-}" || -z "${RUST_TARGET:-}" ]]; then
    echo "Error: must set TARGET and RUST_TARGET" >&2
    exit 1
fi
for command in pkg-config git wget meson ninja cmake nasm make ccache python3 \
    cargo rustc wine "${TARGET}-gcc-posix" "${TARGET}-g++-posix" \
    "${TARGET}-objdump"; do
    if ! command -v "$command" >/dev/null; then
        echo "Error: missing $command" >&2
        exit 1
    fi
done

# Meson resolves MinGW import libs through the pkg-config sysroot during mpv's
# link setup, so keep $prefix_dir/usr/$TARGET/... mapped to the system sysroot.
mingw_sysroot="/usr/$TARGET"
if [ ! -d "$mingw_sysroot" ]; then
    echo "Error: MinGW sysroot $mingw_sysroot was not found" >&2
    exit 1
fi
if [ -e "$prefix_dir/$TARGET" ] && [ ! -L "$prefix_dir/$TARGET" ]; then
    echo "Error: $prefix_dir/$TARGET exists but is not a symlink" >&2
    exit 1
fi
ln -snf "$mingw_sysroot" "$prefix_dir/$TARGET"

# -posix is Ubuntu's variant with pthreads support
export CC=$TARGET-gcc-posix
export AS=$TARGET-gcc-posix
export CXX=$TARGET-g++-posix
export AR=$TARGET-ar
export NM=$TARGET-nm
export RANLIB=$TARGET-ranlib

winpthread_archive=$("${TARGET}-gcc-posix" -print-file-name=libwinpthread.a)
if [ "$winpthread_archive" = libwinpthread.a ] || [ ! -f "$winpthread_archive" ]; then
    echo "Error: static libwinpthread.a was not found" >&2
    exit 1
fi
stdcpp_archive=$("${TARGET}-g++-posix" -print-file-name=libstdc++.a)
if [ "$stdcpp_archive" = libstdc++.a ] || [ ! -f "$stdcpp_archive" ]; then
    echo "Error: static libstdc++.a was not found" >&2
    exit 1
fi

static_runtime_libs="-lwinpthread"
stack_protector_flags=
ssp_archive=$("${TARGET}-gcc-posix" -print-file-name=libssp.a)
if [ "$ssp_archive" != libssp.a ] && [ -f "$ssp_archive" ]; then
    stack_protector_flags=-fstack-protector-strong
    static_runtime_libs+=" -lssp"
else
    echo "Warning: static libssp.a was not found; stack protector is disabled" >&2
fi

export CFLAGS="-O2 -pipe -Wall -ffunction-sections -fdata-sections $stack_protector_flags"
export LDFLAGS="$stack_protector_flags -static-libgcc -static-libstdc++ -Wl,--gc-sections"

build_subrandr() {
    [ -d subrandr ] || $gitclone https://github.com/afishhh/subrandr.git
    pushd subrandr
    cargo xtask install --prefix "$@"
    popd
}

if [[ "$TARGET" == "i686-"* ]]; then
    export WINEPATH="`$CC -print-file-name=`;/usr/$TARGET/lib"
fi

# anything that uses pkg-config
export PKG_CONFIG_SYSROOT_DIR="$prefix_dir"
export PKG_CONFIG_LIBDIR="$PKG_CONFIG_SYSROOT_DIR/lib/pkgconfig:$PKG_CONFIG_SYSROOT_DIR/share/pkgconfig"
unset PKG_CONFIG_PATH

# autotools(-like)
at_flags="--enable-static --disable-shared"

# meson
fam=x86_64
[[ "$TARGET" == "i686-"* ]] && fam=x86
cat >"$prefix_dir/crossfile" <<EOF
[built-in options]
buildtype = 'release'
wrap_mode = 'nodownload'
default_library = 'static'
prefer_static = true
[binaries]
c = ['ccache', '${CC}']
cpp = ['ccache', '${CXX}']
rust = ['rustc', '--target', '${RUST_TARGET}']
ar = '${AR}'
nm = '${NM}'
strip = '${TARGET}-strip'
pkgconfig = 'pkg-config'
pkg-config = 'pkg-config'
windres = '${TARGET}-windres'
dlltool = '${TARGET}-dlltool'
nasm = 'nasm'
exe_wrapper = 'wine'
[host_machine]
system = 'windows'
cpu_family = '${fam}'
cpu = '${TARGET%%-*}'
endian = 'little'
EOF

# CMake
cmake_args=(
    -Wno-dev
    -GNinja
    -DCMAKE_SYSTEM_PROCESSOR="${fam}"
    -DCMAKE_SYSTEM_NAME=Windows
    -DCMAKE_FIND_ROOT_PATH="$PKG_CONFIG_SYSROOT_DIR"
    -DCMAKE_RC_COMPILER="${TARGET}-windres"
    -DCMAKE_ASM_COMPILER="$AS"
    -DCMAKE_BUILD_TYPE=Release
    -DBUILD_SHARED_LIBS=OFF
)

export CC="ccache $CC"
export CXX="ccache $CXX"

function builddir {
    [ -d "$1/builddir" ] && rm -rf "$1/builddir"
    mkdir -p "$1/builddir"
    pushd "$1/builddir"
}

function makeplusinstall {
    if [ -f build.ninja ]; then
        ninja
        DESTDIR="$prefix_dir" ninja install
    else
        make -j$(nproc)
        make DESTDIR="$prefix_dir" install
    fi
}

# $1: URL to download
# $2: directory name inside tar (optional)
function gettar {
    local fname="${1##*/}"
    local dname="${2:-}"
    [ -z "$dname" ] && dname="${fname%.tar.*}"
    [ -d "$dname" ] && return 0
    local cachename="$(md5sum <<<"$1" | cut -d " " -f 1)"
    if [[ -n "${DOWNLOAD_CACHE:-}" && -s "$DOWNLOAD_CACHE/$cachename" ]]; then
        cp -v "$DOWNLOAD_CACHE/$cachename" "$fname"
        cachename=
    else
        $wget "$1" -O "$fname"
    fi
    tar -xaf "$fname"
    if [ ! -d "$dname" ]; then
        echo "Error: expected $fname to extract to $dname but it was not created" >&2
        return 2
    fi
    if [[ -n "${DOWNLOAD_CACHE:-}" && -n "$cachename" ]]; then
        # assume successful extraction means the file was fine
        mkdir -p "$DOWNLOAD_CACHE"
        cp -v "$fname" "$DOWNLOAD_CACHE/$cachename"
    fi
}

function build_if_missing {
    local name=${1//-/_}
    local mark_var=_${name}_mark
    local mark_file=$prefix_dir/${!mark_var}
    [ -e "$mark_file" ] && return 0
    echo "::group::Building $1"
    _$name
    echo "::endgroup::"
    if [ ! -e "$mark_file" ]; then
        echo "Error: Build of $1 completed but $mark_file was not created" >&2
        return 2
    fi
}


## mpv's dependencies

_iconv () {
    local ver=1.19
    gettar "https://ftpmirror.gnu.org/gnu/libiconv/libiconv-${ver}.tar.gz"
    builddir libiconv-${ver}
    ../configure --host=$TARGET $at_flags
    makeplusinstall
    popd
}
_iconv_mark=lib/libiconv.a

_zlib_ng () {
    local ver=2.3.3
    gettar "https://github.com/zlib-ng/zlib-ng/archive/refs/tags/${ver}.tar.gz" zlib-ng-${ver}
    builddir zlib-ng-${ver}
    cmake .. "${cmake_args[@]}" \
        -DZLIB_COMPAT=ON -DBUILD_TESTING=OFF
    makeplusinstall
    popd
}
_zlib_ng_mark=lib/libz.a

_dav1d () {
    [ -d dav1d ] || $gitclone https://code.videolan.org/videolan/dav1d.git
    builddir dav1d
    meson setup .. --cross-file "$prefix_dir/crossfile" \
        -Denable_{tools,tests}=false
    makeplusinstall
    popd
}
_dav1d_mark=lib/libdav1d.a

_lcms2 () {
    [ -d lcms2 ] || $gitclone https://github.com/mm2/Little-CMS.git lcms2
    builddir lcms2
    meson setup .. --cross-file "$prefix_dir/crossfile" \
        -Dtests=disabled -D{utils,versionedlibs}=false
    makeplusinstall
    popd
}
_lcms2_mark=lib/liblcms2.a

_amf_headers () {
    local ver=1.5.2
    gettar "https://github.com/GPUOpen-LibrariesAndSDKs/AMF/releases/download/v${ver}/AMF-headers-v${ver}.tar.gz" amf-headers-v${ver}
    pushd amf-headers-v${ver}
    mkdir -p "$prefix_dir/include"
    cp -r AMF "$prefix_dir/include/"
    popd
}
_amf_headers_mark=include/AMF/core/Version.h

_ffmpeg () {
    [ -d ffmpeg ] || $gitclone https://github.com/FFmpeg/FFmpeg.git ffmpeg
    builddir ffmpeg
    local args=(
        --pkg-config=pkg-config --target-os=mingw32 --enable-gpl
        --enable-cross-compile --cross-prefix=$TARGET- --arch=${TARGET%%-*}
        --cc="$CC" --cxx="$CXX" --pkg-config-flags=--static $at_flags
        --disable-{doc,programs}
        --enable-muxer=spdif --enable-encoder=mjpeg,png --enable-libdav1d
        --disable-vulkan
    )
    ../configure "${args[@]}"
    makeplusinstall
    popd
}
_ffmpeg_mark=lib/libavcodec.a

_write_shaderc_pc () {
    local pc="$prefix_dir/lib/pkgconfig/shaderc.pc"
    if [ ! -f "$pc" ]; then
        echo "Error: shaderc did not install shaderc.pc" >&2
        return 2
    fi
    sed -i \
        's|^Libs:.*|Libs: -L${libdir} -lshaderc_combined -Wl,-Bstatic -lstdc++ -Wl,-Bdynamic|' \
        "$pc"
}

_shaderc () {
    if [ ! -d shaderc ]; then
        $gitclone https://github.com/google/shaderc.git
        (cd shaderc && ./utils/git-sync-deps)
    fi
    builddir shaderc
    cmake .. "${cmake_args[@]}" \
        -DBUILD_SHARED_LIBS=OFF -DSHADERC_SKIP_TESTS=ON
    makeplusinstall
    popd

    # mpv asks pkg-config for "shaderc", whose upstream .pc file points to
    # shaderc_shared even when the static targets were built. The combined
    # archive contains shaderc, glslang and SPIRV-Tools in one static library.
    _write_shaderc_pc
}
_shaderc_mark=lib/libshaderc_combined.a

_write_spirv_cross_pc () {
    local static_pc="$prefix_dir/lib/pkgconfig/spirv-cross-c.pc"
    local version
    if [ ! -f "$static_pc" ]; then
        echo "Error: SPIRV-Cross did not install spirv-cross-c.pc" >&2
        return 2
    fi
    version=$(awk '/^Version:/ {print $2; exit}' "$static_pc")
    if [ -z "$version" ]; then
        echo "Error: cannot read the SPIRV-Cross version" >&2
        return 2
    fi

    mkdir -p "$prefix_dir/lib/pkgconfig"
    {
        cat <<'EOF'
prefix=/usr/local
exec_prefix=${prefix}
libdir=${exec_prefix}/lib
includedir=${prefix}/include/spirv_cross

Name: spirv-cross-c-shared
Description: Static SPIRV-Cross C API compatibility package
EOF
        printf 'Version: %s\n' "$version"
        cat <<'EOF'
Libs: -L${libdir} -Wl,--start-group -lspirv-cross-c -lspirv-cross-cpp -lspirv-cross-reflect -lspirv-cross-msl -lspirv-cross-hlsl -lspirv-cross-glsl -lspirv-cross-core -Wl,--end-group -Wl,-Bstatic -lstdc++ -Wl,-Bdynamic
Cflags: -I${includedir}
EOF
    } >"$prefix_dir/lib/pkgconfig/spirv-cross-c-shared.pc"
}

_spirv_cross () {
    [ -d SPIRV-Cross ] || $gitclone https://github.com/KhronosGroup/SPIRV-Cross
    builddir SPIRV-Cross
    cmake .. "${cmake_args[@]}" \
        -DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_CLI=OFF \
        -DSPIRV_CROSS_STATIC=ON -DSPIRV_CROSS_ENABLE_TESTS=OFF
    makeplusinstall
    popd


    # mpv intentionally uses the shared pkg-config name. Keep that API-facing
    # name, but resolve it to the complete set of static SPIRV-Cross archives.
    _write_spirv_cross_pc
}
_spirv_cross_mark=lib/libspirv-cross-c.a

_nv_headers () {
    [ -d nv-codec-headers ] || $gitclone https://github.com/FFmpeg/nv-codec-headers
    pushd nv-codec-headers
    makeplusinstall
    popd
}
_nv_headers_mark=include/ffnvcodec/dynlink_loader.h

_libplacebo () {
    [ -d libplacebo ] || $gitclone https://code.videolan.org/videolan/libplacebo.git
    builddir libplacebo
    meson setup .. --cross-file "$prefix_dir/crossfile" \
        -Ddemos=false -D{opengl,d3d11,lcms}=enabled -Dvulkan=disabled
    makeplusinstall
    popd
}
_libplacebo_mark=lib/libplacebo.a

_freetype () {
    local ver=2.14.3
    gettar "https://download.savannah.gnu.org/releases/freetype/freetype-${ver}.tar.xz"
    builddir freetype-${ver}
    meson setup .. --cross-file "$prefix_dir/crossfile"
    makeplusinstall
    popd
}
_freetype_mark=lib/libfreetype.a

_fribidi () {
    local ver=1.0.16
    gettar "https://github.com/fribidi/fribidi/releases/download/v${ver}/fribidi-${ver}.tar.xz"
    builddir fribidi-${ver}
    meson setup .. --cross-file "$prefix_dir/crossfile" \
        -D{tests,docs}=false
    makeplusinstall
    popd
}
_fribidi_mark=lib/libfribidi.a

_harfbuzz () {
    local ver=14.2.0
    gettar "https://github.com/harfbuzz/harfbuzz/releases/download/${ver}/harfbuzz-${ver}.tar.xz"
    builddir harfbuzz-${ver}
    meson setup .. --cross-file "$prefix_dir/crossfile" \
        -Dtests=disabled
    makeplusinstall
    popd
}
_harfbuzz_mark=lib/libharfbuzz.a

_libass () {
    [ -d libass ] || $gitclone https://github.com/libass/libass.git
    builddir libass
    meson setup .. --cross-file "$prefix_dir/crossfile"
    makeplusinstall
    popd
}
_libass_mark=lib/libass.a

_luajit () {
    [ -d LuaJIT ] || $gitclone https://github.com/LuaJIT/LuaJIT.git
    pushd LuaJIT
    local hostcc="ccache cc"
    local flags=
    if [[ "$TARGET" == "i686-"* ]]; then
        hostcc="$hostcc -m32"
        flags=XCFLAGS=-DLUAJIT_NO_UNWIND
    fi
    make TARGET_SYS=Windows clean
    make TARGET_SYS=Windows HOST_CC="$hostcc" CROSS="ccache $TARGET-" \
        BUILDMODE=static $flags amalg
    make DESTDIR="$prefix_dir" INSTALL_DEP= FILE_T=luajit.exe install
    popd
}
_luajit_mark=lib/libluajit-5.1.a

_subrandr () {
    build_subrandr "$prefix_dir" --target "$RUST_TARGET" \
        --shared-library=false --static-library=true -- -- -L"$prefix_dir"/lib
}
_subrandr_mark=lib/libsubrandr.a

_curl () {
    local ver=8.20.0
    gettar "https://curl.se/download/curl-${ver}.tar.xz"
    builddir curl-${ver}
    cmake .. "${cmake_args[@]}" \
        -DCURL_{USE_SCHANNEL,ZLIB}=ON -DCURL_DISABLE_LDAP=ON \
        -DCURL_USE_LIBPSL=OFF -DBUILD_CURL_EXE=OFF -DBUILD_EXAMPLES=OFF \
        -DBUILD_TESTING=OFF
    makeplusinstall
    popd
}
_curl_mark=lib/libcurl.a

for x in iconv zlib-ng shaderc spirv-cross amf-headers nv-headers dav1d lcms2; do
    build_if_missing "$x"
done
_write_shaderc_pc
_write_spirv_cross_pc
for x in ffmpeg libplacebo freetype fribidi harfbuzz libass luajit curl; do
    build_if_missing "$x"
done
if [[ "$TARGET" != "i686-"* ]]; then
    build_if_missing "subrandr"
fi

## mpv

if [ "${1:-build}" = deps ]; then
    echo "Dependencies are ready in $prefix_dir"
    exit 0
fi

prepare_mpv_source () {
    if [ ! -f "$mpv_source_dir/meson.build" ]; then
        rm -rf "$mpv_source_dir"
        git clone --depth=1 --recursive "$mpv_repo" "$mpv_source_dir"
        if [ "$mpv_ref" != master ]; then
            git -C "$mpv_source_dir" fetch --depth=1 origin "$mpv_ref"
            git -C "$mpv_source_dir" checkout --detach FETCH_HEAD
        fi
    fi

    if [ ! -f "$mpv_source_dir/meson.build" ]; then
        echo "Error: $mpv_source_dir is not an mpv source tree" >&2
        return 2
    fi
}

prepare_mujs_wrap () {
    pushd "$mpv_source_dir"
    mkdir -p subprojects
    if [ ! -f subprojects/mujs.wrap ]; then
        meson wrap install mujs
    fi
    meson subprojects download mujs
    popd
}

patch_mpv_dll_name () {
    local meson_file="$mpv_source_dir/meson.build"
    local patched="version: client_api_version, soversion: win32 ? '' : major, install:"

    if grep -Fq "$patched" "$meson_file"; then
        return 0
    fi
    if ! grep -Fq "version: client_api_version, install:" "$meson_file"; then
        echo "Error: mpv's libmpv definition changed; cannot make an unversioned libmpv.dll" >&2
        return 2
    fi

    sed -i \
        "s/version: client_api_version, install:/version: client_api_version, soversion: win32 ? '' : major, install:/" \
        "$meson_file"
}

prepare_mpv_source
prepare_mujs_wrap
patch_mpv_dll_name

CFLAGS+=" -I$prefix_dir/include"
LDFLAGS+=" -L$prefix_dir/lib -Wl,-Bstatic $static_runtime_libs -Wl,-Bdynamic"
export CFLAGS LDFLAGS
build=$PWD/mingw_build
rm -rf "$build"

mpv_args=(
    --cross-file "$prefix_dir/crossfile"
    --buildtype debugoptimized
    -Ddefault_library=shared
    -Dprefer_static=true
    -Dlibmpv=true
    -Dcplayer=false
    -Dtests=false
    --force-fallback-for=mujs
    -Dmujs:werror=false
    -Dmujs:default_library=static
    -Dlua=luajit
    -D{shaderc,spirv-cross,d3d11,javascript}=enabled
    -Dvulkan=disabled
)
meson setup "$build" "$mpv_source_dir" "${mpv_args[@]}"
meson compile -C "$build"

dll="$build/libmpv.dll"
implib="$build/libmpv.dll.a"
if [ ! -f "$dll" ] || [ ! -f "$implib" ]; then
    echo "Error: expected libmpv.dll and libmpv.dll.a in $build" >&2
    find "$build" -maxdepth 2 -type f \( -name '*mpv*.dll' -o -name '*mpv*.a' \) -print >&2
    exit 2
fi

rm -rf artifact
mkdir -p artifact/include/mpv
cp -pv "$dll" "$implib" artifact/
cp -pv "$mpv_source_dir"/include/mpv/*.h artifact/include/mpv/

# A static-dependency build may still import Windows system DLLs. Reject the
# third-party/runtime DLLs that this SDK is specifically intended to absorb.
imports=$(
    "${TARGET}-objdump" -p artifact/libmpv.dll |
        awk '/DLL Name:/ {print $3}' |
        sort -fu
)
printf 'Imported Windows DLLs:\n%s\n' "$imports"
if grep -Eiq '^(av(codec|device|filter|format|util)|sw(resample|scale)|postproc|zlib|lib(gcc|ssp|stdc\+\+|winpthread|ass|av|charset|curl|dav1d|freetype|fribidi|harfbuzz|iconv|lcms2|placebo|shaderc|spirv|zlib)|subrandr|vulkan-1).*\.dll$' <<<"$imports"; then
    echo "Error: libmpv.dll still imports a bundled third-party/runtime DLL" >&2
    exit 2
fi

echo "Static libmpv SDK created in $PWD/artifact"
