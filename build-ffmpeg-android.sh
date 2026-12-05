#!/usr/bin/env bash
# =============================================================================
#  FFmpeg for Android (arm64-v8a) - full quality build for Media Point
#
#  Output: ffbuild/out/ffmpeg-android-arm64-jniLibs.zip  (folder arm64-v8a/ with
#  libffmpeg_bin.so, libffprobe_bin.so, libavcodec.so ... libc++_shared.so)
#
#  Libraries: x264, x265, fdk-aac (best AAC), mp3lame, opus, ogg+vorbis, vpx
#  (VP8/VP9), SVT-AV1 (AV1 encode), dav1d (AV1 decode)
#
#  Design: every library is built on its own. If a LIBRARY fails it is skipped
#  (warning) and the rest continues; if FFmpeg fails to link with a library it
#  drops the riskiest ones one by one and retries. x264 and mp3lame are required.
#
#  License: result is GPL v3 + nonfree (fdk-aac). Fine for your own use,
#  do NOT redistribute the binaries.
# =============================================================================
set -Eeuo pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# ------------------------------ versions (edit here) --------------------------
FFMPEG_REF="${FFMPEG_REF:-release/8.0}"
X264_REF="${X264_REF:-stable}"
X265_VER="${X265_VER:-4.1}"
FDKAAC_REF="${FDKAAC_REF:-v2.0.3}"
LAME_VER="${LAME_VER:-3.100}"
OPUS_VER="${OPUS_VER:-1.5.2}"
OGG_VER="${OGG_VER:-1.3.5}"
VORBIS_VER="${VORBIS_VER:-1.3.7}"
VPX_REF="${VPX_REF:-v1.14.1}"
SVTAV1_REF="${SVTAV1_REF:-v2.3.0}"        # 2.3.0 matches FFmpeg 7.1 (3.x needs newer FFmpeg)
DAV1D_REF="${DAV1D_REF:-1.5.1}"
API="${API:-24}"                           # Android API level of the build
REQUIRED_LIBS=(x264 lame)

# ------------------------------ paths ----------------------------------------
ROOT="${ROOT:-$(pwd)/ffbuild}"; export ROOT
SRC="$ROOT/src"; PREFIX="$ROOT/prefix"; OUT="$ROOT/out"; LOGS="$ROOT/logs"; DL="$ROOT/dl"; FFOUT="$ROOT/ffmpeg-install"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
TARGET=aarch64-linux-android
LIBS=(x264 x265 fdkaac lame opus ogg vorbis vpx svtav1 dav1d)
FF_DROP_ORDER=(x265 svtav1 dav1d vpx)
declare -A FFFLAG=( [x264]=libx264 [x265]=libx265 [fdkaac]=libfdk-aac [lame]=libmp3lame [opus]=libopus
                    [vorbis]=libvorbis [vpx]=libvpx [svtav1]=libsvtav1 [dav1d]=libdav1d )

say()  { echo -e "\n=== $* ==="; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

retry() { local n=0; until "$@"; do n=$((n+1)); [[ $n -ge 4 ]] && return 1; echo "retry $n: $*" >&2; sleep $((n*5)); done; }

# ------------------------------ NDK ------------------------------------------
find_ndk() {
  local c cand=()
  [[ -n "${NDK:-}" ]] && cand+=("$NDK")
  cand+=("$(ls -d "${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}"/ndk/27.* 2>/dev/null | sort -V | tail -n1 || true)")
  cand+=("${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_LATEST_HOME:-}" "${ANDROID_NDK_ROOT:-}")
  for c in "${cand[@]}"; do
    if [[ -n "$c" && -d "$c/toolchains/llvm/prebuilt/linux-x86_64" ]]; then NDK="$c"; export NDK; return 0; fi
  done
  say "NDK not found on this machine - downloading r27c"
  mkdir -p "$ROOT/ndk" "$DL"
  retry curl -fsSL -o "$DL/ndk.zip" "https://dl.google.com/android/repository/android-ndk-r27c-linux.zip"
  unzip -q -o "$DL/ndk.zip" -d "$ROOT/ndk"
  NDK="$(ls -d "$ROOT"/ndk/android-ndk-*)"; export NDK
  [[ -d "$NDK/toolchains/llvm/prebuilt/linux-x86_64" ]] || die "NDK download is broken"
}

setup_env() {
  mkdir -p "$SRC" "$PREFIX/lib/pkgconfig" "$OUT" "$LOGS" "$DL"
  find_ndk
  TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/linux-x86_64"; export TOOLCHAIN
  export PATH="$TOOLCHAIN/bin:$PATH"
  export CC="$TOOLCHAIN/bin/${TARGET}${API}-clang"
  export CXX="$TOOLCHAIN/bin/${TARGET}${API}-clang++"
  export AS="$CC"
  export AR="$TOOLCHAIN/bin/llvm-ar" RANLIB="$TOOLCHAIN/bin/llvm-ranlib" NM="$TOOLCHAIN/bin/llvm-nm" STRIP="$TOOLCHAIN/bin/llvm-strip"
  export CFLAGS="-O3 -fPIC -I$PREFIX/include" CXXFLAGS="-O3 -fPIC -I$PREFIX/include" CPPFLAGS="-I$PREFIX/include"
  export LDFLAGS="-L$PREFIX/lib -Wl,-z,max-page-size=16384"
  export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"; unset PKG_CONFIG_PATH || true
  [[ -x "$CC" ]] || die "Compiler not found: $CC (API $API not supported by this NDK?)"
}

# ------------------------------ download helpers -----------------------------
git_get() {  # name ref url...   -> prints directory
  local name=$1 ref=$2; shift 2
  local dir="$SRC/$name" u
  rm -rf "$dir"
  for u in "$@"; do
    if retry git clone --quiet --depth 1 --branch "$ref" "$u" "$dir" >&2; then echo "$dir"; return 0; fi
    rm -rf "$dir"
  done
  echo "cannot download $name ($ref)" >&2; return 1
}

tar_get() {  # name url...   -> prints directory
  local name=$1; shift
  local dir="$SRC/$name" u f="$DL/$name.tarball"
  rm -rf "$dir"; mkdir -p "$dir"
  for u in "$@"; do
    rm -f "$f"
    if retry curl -fsSL --connect-timeout 30 -o "$f" "$u" && tar -xf "$f" -C "$dir" --strip-components=1; then echo "$dir"; return 0; fi
    rm -rf "$dir"; mkdir -p "$dir"
  done
  echo "cannot download $name" >&2; return 1
}

refresh_config() {  # newer config.guess/config.sub so "aarch64-linux-android" is understood
  local f d
  for f in config.guess config.sub; do
    for d in /usr/share/automake-* /usr/share/misc /usr/share/libtool/build-aux; do
      if [[ -f "$d/$f" ]]; then
        find . -name "$f" -exec cp -f "$d/$f" {} \; 2>/dev/null || true
        break
      fi
    done
  done
}

fix_pc() {  # remove link flags that do not exist on Android (c++ is linked by FFmpeg itself)
  local p
  for p in "$PREFIX"/lib/pkgconfig/*.pc; do
    [[ -f "$p" ]] || continue
    sed -i -e 's/-lstdc++//g' -e 's/-lpthread//g' -e 's/-lrt//g' -e 's/-lgcc_s//g' -e 's/-lgcc//g' "$p"
  done
}

cmake_common() {
  CMAKE_ARGS=( -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake"
    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM="android-$API" -DANDROID_STL=c++_shared
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_POLICY_VERSION_MINIMUM=3.5
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_FIND_ROOT_PATH="$PREFIX" )
}

autotools_build() {  # dir configure-args...
  local dir=$1; shift
  cd "$dir" || return 1
  refresh_config
  ./configure --host="$TARGET" --prefix="$PREFIX" --disable-shared --enable-static --with-pic "$@" || return 1
  make -j"$JOBS" || return 1
  make install || return 1
}

# ------------------------------ libraries ------------------------------------
build_x264() {
  local d; d=$(git_get x264 "$X264_REF" https://code.videolan.org/videolan/x264.git https://github.com/mirror/x264.git)
  cd "$d"
  ./configure --prefix="$PREFIX" --host="$TARGET" --cross-prefix="$TOOLCHAIN/bin/llvm-" \
    --enable-static --disable-shared --enable-pic --disable-cli --disable-opencl \
    --disable-avs --disable-swscale --disable-lavf --disable-ffms --disable-gpac --disable-lsmash
  make -j"$JOBS"
  make install
  fix_pc
}

build_x265() {
  local d; d=$(tar_get x265 "https://bitbucket.org/multicoreware/x265_git/downloads/x265_${X265_VER}.tar.gz" \
                            "https://download.videolan.org/pub/videolan/x265/x265_${X265_VER}.tar.gz") \
    || d=$(git_get x265 "$X265_VER" https://bitbucket.org/multicoreware/x265_git.git)
  cmake_common
  cmake -S "$d/source" -B "$d/build-android" -G "Unix Makefiles" "${CMAKE_ARGS[@]}" \
    -DENABLE_SHARED=OFF -DENABLE_CLI=OFF -DENABLE_ASSEMBLY=ON -DENABLE_LIBNUMA=OFF \
    -DENABLE_SVE=OFF -DENABLE_SVE2=OFF -DENABLE_NEON_DOTPROD=OFF -DENABLE_NEON_I8MM=OFF
  cmake --build "$d/build-android" -j"$JOBS"
  cmake --install "$d/build-android"
  [[ -f "$PREFIX/lib/pkgconfig/x265.pc" ]] || die "x265.pc was not installed"
  fix_pc
}

build_fdkaac() {
  local d; d=$(git_get fdkaac "$FDKAAC_REF" https://github.com/mstorsjo/fdk-aac.git)
  cmake_common
  cmake -S "$d" -B "$d/build-android" -G "Unix Makefiles" "${CMAKE_ARGS[@]}" -DBUILD_PROGRAMS=OFF
  cmake --build "$d/build-android" -j"$JOBS"
  cmake --install "$d/build-android"
  if [[ ! -f "$PREFIX/lib/pkgconfig/fdk-aac.pc" ]]; then
    cat > "$PREFIX/lib/pkgconfig/fdk-aac.pc" <<EOF
prefix=$PREFIX
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: fdk-aac
Description: AAC codec
Version: 2.0.3
Libs: -L\${libdir} -lfdk-aac
Libs.private: -lm
Cflags: -I\${includedir}/fdk-aac
EOF
  fi
  fix_pc
}

build_lame() {
  local d; d=$(tar_get lame "https://downloads.sourceforge.net/project/lame/lame/${LAME_VER}/lame-${LAME_VER}.tar.gz" \
                            "https://deb.debian.org/debian/pool/main/l/lame/lame_${LAME_VER}.orig.tar.gz")
  ac_cv_func_malloc_0_nonnull=yes ac_cv_func_realloc_0_nonnull=yes \
    autotools_build "$d" --disable-frontend --disable-decoder --disable-gtktest --disable-analyzer-hooks
}

build_opus() {
  local d; d=$(tar_get opus "https://downloads.xiph.org/releases/opus/opus-${OPUS_VER}.tar.gz" \
                            "https://github.com/xiph/opus/releases/download/v${OPUS_VER}/opus-${OPUS_VER}.tar.gz")
  if ! ( autotools_build "$d" --disable-doc --disable-extra-programs ); then
    warn "opus: retrying without ARM intrinsics"
    ( cd "$d" && make distclean >/dev/null 2>&1 || true )
    autotools_build "$d" --disable-doc --disable-extra-programs --disable-intrinsics
  fi
  fix_pc
}

build_ogg() {
  local d; d=$(tar_get ogg "https://downloads.xiph.org/releases/ogg/libogg-${OGG_VER}.tar.gz" \
                           "https://github.com/xiph/ogg/releases/download/v${OGG_VER}/libogg-${OGG_VER}.tar.gz")
  autotools_build "$d"
  fix_pc
}

build_vorbis() {
  local d; d=$(tar_get vorbis "https://downloads.xiph.org/releases/vorbis/libvorbis-${VORBIS_VER}.tar.gz" \
                              "https://github.com/xiph/vorbis/releases/download/v${VORBIS_VER}/libvorbis-${VORBIS_VER}.tar.gz")
  autotools_build "$d" --with-ogg="$PREFIX" --disable-oggtest --disable-docs --disable-examples
  fix_pc
}

build_vpx() {
  local d; d=$(git_get vpx "$VPX_REF" https://github.com/webmproject/libvpx.git https://chromium.googlesource.com/webm/libvpx)
  cd "$d"
  export AS="$CC" LD="$CC"
  local common=( --prefix="$PREFIX" --target=arm64-android-gcc --disable-examples --disable-tools --disable-docs
                 --disable-unit-tests --enable-pic --disable-shared --enable-static --enable-vp8 --enable-vp9
                 --disable-runtime-cpu-detect )
  if ! ./configure "${common[@]}" --sdk-path="$NDK"; then
    warn "vpx: configure retry without --sdk-path"
    ./configure "${common[@]}"
  fi
  make -j"$JOBS"
  make install
  fix_pc
}

build_svtav1() {
  local d; d=$(git_get svtav1 "$SVTAV1_REF" https://gitlab.com/AOMediaCodec/SVT-AV1.git)
  cmake_common
  cmake -S "$d" -B "$d/build-android" -G "Unix Makefiles" "${CMAKE_ARGS[@]}" \
    -DBUILD_APPS=OFF -DBUILD_DEC=OFF -DBUILD_TESTING=OFF -DENABLE_AVX512=OFF
  cmake --build "$d/build-android" -j"$JOBS"
  cmake --install "$d/build-android"
  fix_pc
}

build_dav1d() {
  local d; d=$(git_get dav1d "$DAV1D_REF" https://code.videolan.org/videolan/dav1d.git)
  cat > "$ROOT/android-cross.txt" <<EOF
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$AR'
strip = '$STRIP'
pkg-config = 'pkg-config'

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8-a'
endian = 'little'
EOF
  rm -rf "$d/build-android"
  meson setup "$d/build-android" "$d" --cross-file "$ROOT/android-cross.txt" --prefix "$PREFIX" --libdir lib \
    --default-library static --buildtype release -Denable_tools=false -Denable_tests=false
  ninja -C "$d/build-android" -j"$JOBS"
  ninja -C "$d/build-android" install
  fix_pc
}

# ------------------------------ FFmpeg ---------------------------------------
step_ffmpeg() {  # lib names that succeeded ...
  local libs=("$@") l d fl=()
  if [[ -d "$SRC/ffmpeg/.git" ]]; then
    d="$SRC/ffmpeg"; ( cd "$d" && make distclean >/dev/null 2>&1 || true )
  else
    d=$(git_get ffmpeg "$FFMPEG_REF" https://github.com/FFmpeg/FFmpeg.git https://git.ffmpeg.org/ffmpeg.git)
  fi
  for l in "${libs[@]}"; do [[ -n "${FFFLAG[$l]:-}" ]] && fl+=("--enable-${FFFLAG[$l]}"); done
  cd "$d"
  rm -rf "$FFOUT"
  ./configure --prefix="$FFOUT" \
    --enable-cross-compile --target-os=android --arch=aarch64 --cpu=armv8-a \
    --cc="$CC" --cxx="$CXX" --ar="$AR" --nm="$NM" --ranlib="$RANLIB" --strip="$STRIP" \
    --pkg-config=pkg-config --pkg-config-flags=--static \
    --enable-gpl --enable-version3 --enable-nonfree \
    --enable-shared --disable-static --enable-pic \
    --enable-ffmpeg --enable-ffprobe --disable-ffplay \
    --disable-doc --disable-htmlpages --disable-manpages --disable-podpages --disable-txtpages --disable-debug \
    --disable-autodetect --enable-zlib --disable-symver \
    "${fl[@]}" \
    --extra-cflags="-O3 -fPIC -I$PREFIX/include" \
    --extra-cxxflags="-O3 -fPIC -I$PREFIX/include" \
    --extra-ldflags="-L$PREFIX/lib -Wl,-z,max-page-size=16384" \
    --extra-ldexeflags="-pie" \
    --extra-libs="-lc++_shared -lm" \
  || { echo "---- config.log (tail) ----"; tail -n 60 ffbuild/config.log; return 1; }
  make -j"$JOBS"
  make install
}

# ------------------------------ packaging ------------------------------------
package_all() {
  local PKG="$ROOT/package/arm64-v8a" n f needed new base src
  rm -rf "$ROOT/package"; mkdir -p "$PKG" "$OUT"
  for n in avcodec avdevice avfilter avformat avutil swresample swscale; do
    src=$(ls "$FFOUT/lib/lib${n}"-[0-9]*.so 2>/dev/null | head -n1 || true)
    [[ -z "$src" ]] && src="$FFOUT/lib/lib${n}.so"
    [[ -f "$src" ]] || die "missing library lib${n}"
    cp -L "$src" "$PKG/lib${n}.so"
  done
  cp "$FFOUT/bin/ffmpeg"  "$PKG/libffmpeg_bin.so"
  cp "$FFOUT/bin/ffprobe" "$PKG/libffprobe_bin.so"
  cp "$TOOLCHAIN/sysroot/usr/lib/$TARGET/libc++_shared.so" "$PKG/libc++_shared.so"

  # Android needs un-versioned names (libavcodec.so, not libavcodec-61.so)
  for f in "$PKG"/*.so; do
    base=$(basename "$f")
    case "$base" in libav*.so|libsw*.so) patchelf --page-size 16384 --set-soname "$base" "$f";; esac
    while read -r needed; do
      if [[ "$needed" =~ ^(lib(av|sw)[a-z]+)-[0-9]+\.so$ ]]; then
        new="${BASH_REMATCH[1]}.so"
        patchelf --page-size 16384 --replace-needed "$needed" "$new" "$f"
      fi
    done < <(readelf -d "$f" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
  done
  "$STRIP" --strip-unneeded "$PKG"/*.so

  # checks
  for f in "$PKG"/*.so; do
    if readelf -d "$f" | grep -Eq 'Shared library: \[lib(av|sw)[a-z]+-[0-9]+\.so\]'; then die "versioned library name left in $(basename "$f")"; fi
  done
  readelf -lW "$PKG/libavcodec.so" | grep -q "LOAD.*0x4000" || warn "libavcodec.so is not 16 KB aligned"

  {
    echo "Media Point FFmpeg build  -  $(date -u +%Y-%m-%d)"
    echo "FFmpeg ref: $FFMPEG_REF  commit: $(git -C "$SRC/ffmpeg" rev-parse --short HEAD 2>/dev/null || echo ?)"
    echo "NDK: $(grep -E 'Pkg.Revision' "$NDK/source.properties" 2>/dev/null || echo "$NDK")  API: $API"
    echo "Libraries OK: ${OK_LIBS[*]:-}"
    echo "Libraries skipped: ${SKIPPED_LIBS[*]:-none}"
    echo "Dropped for linking: ${DROPPED_LIBS[*]:-none}"
    echo
    echo "configuration:"
    strings -a "$PKG/libavutil.so" | grep -m1 -- '--enable-' || true
    echo
    echo "Encoder names found inside libavcodec.so:"
    for n in libx264 libx265 libfdk_aac libmp3lame libopus libvorbis libvpx libsvtav1 libdav1d; do
      printf '  %-12s %s\n' "$n" "$(strings -a "$PKG/libavcodec.so" | grep -c "^$n\$" || true)"
    done
    echo
    echo "License: GPL v3 + nonfree (fdk-aac). Personal use only - do not redistribute."
  } > "$ROOT/package/BUILD_INFO.txt"
  cat "$ROOT/package/BUILD_INFO.txt"
  ( cd "$ROOT/package" && zip -q -r "$OUT/ffmpeg-android-arm64-jniLibs.zip" arm64-v8a BUILD_INFO.txt )
  say "DONE: $OUT/ffmpeg-android-arm64-jniLibs.zip"
}

# ------------------------------ main -----------------------------------------
try_lib() {
  local n=$1
  say "library: $n"
  if bash "$SELF" --lib "$n" >"$LOGS/$n.log" 2>&1; then
    OK_LIBS+=("$n"); echo "OK"
  else
    SKIPPED_LIBS+=("$n"); warn "$n FAILED - last log lines:"; tail -n 40 "$LOGS/$n.log" >&2
  fi
}

in_list() { local x=$1; shift; local i; for i in "$@"; do [[ "$i" == "$x" ]] && return 0; done; return 1; }

main() {
  local t missing=()
  for t in git curl cmake make meson ninja pkg-config patchelf zip unzip tar readelf strings; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  [[ ${#missing[@]} -eq 0 ]] || die "missing tools: ${missing[*]}  (Ubuntu: sudo apt-get install build-essential git curl cmake ninja-build meson pkg-config autoconf automake libtool patchelf zip unzip binutils)"
  mkdir -p "$ROOT"
  setup_env
  echo "NDK: $NDK"; "$CC" --version | head -n1; echo "API $API, jobs $JOBS, FFmpeg $FFMPEG_REF"

  OK_LIBS=(); SKIPPED_LIBS=(); DROPPED_LIBS=()
  local l
  for l in "${LIBS[@]}"; do try_lib "$l"; done

  for l in "${REQUIRED_LIBS[@]}"; do
    in_list "$l" "${OK_LIBS[@]}" || die "required library '$l' failed to build - see $LOGS/$l.log"
  done

  local enabled=() attempt=0 drop
  for l in "${OK_LIBS[@]}"; do [[ -n "${FFFLAG[$l]:-}" ]] && enabled+=("$l"); done
  while true; do
    attempt=$((attempt+1))
    say "FFmpeg build, attempt $attempt, libraries: ${enabled[*]}"
    if bash "$SELF" --ffmpeg "${enabled[@]}" >"$LOGS/ffmpeg-$attempt.log" 2>&1; then echo "FFmpeg OK"; break; fi
    warn "FFmpeg attempt $attempt failed - last log lines:"; tail -n 40 "$LOGS/ffmpeg-$attempt.log" >&2
    drop=""
    for l in "${FF_DROP_ORDER[@]}"; do if in_list "$l" "${enabled[@]}"; then drop=$l; break; fi; done
    [[ -n "$drop" ]] || die "FFmpeg failed and nothing is left to drop - see $LOGS/ffmpeg-$attempt.log"
    warn "dropping '$drop' and trying again"
    DROPPED_LIBS+=("$drop")
    local keep=(); for l in "${enabled[@]}"; do [[ "$l" != "$drop" ]] && keep+=("$l"); done; enabled=("${keep[@]}")
  done

  package_all
}

case "${1:-}" in
  --lib)    set -Eeuo pipefail; setup_env; "build_$2" ;;
  --ffmpeg) shift; set -Eeuo pipefail; setup_env; step_ffmpeg "$@" ;;
  *)        main ;;
esac
