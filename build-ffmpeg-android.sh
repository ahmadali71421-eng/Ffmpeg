#!/usr/bin/env bash
# =============================================================================
#  FFmpeg for Android (arm64-v8a) - full quality build for Media Point  (v2)
#
#  Output: ffbuild/out/ffmpeg-android-arm64-jniLibs.zip  (folder arm64-v8a/ with
#  libffmpeg_bin.so, libffprobe_bin.so, libavcodec.so ... libc++_shared.so)
#
#  Video : x264 (8+10 bit), x265 / HEVC (8+10+12 bit), SVT-AV1, libaom, dav1d,
#          libvpx (VP8/VP9), OpenH264, Theora, OpenJPEG, WebP
#  Audio : fdk-aac (best AAC, HE-AAC too), mp3lame, twolame, opus, vorbis (+ogg)
#  Other : libass + freetype + harfbuzz + fribidi (subtitles / drawtext),
#          soxr (best resampler), zimg (zscale), libxml2 (DASH)
#  HW    : MediaCodec (h264_mediacodec / hevc_mediacodec, uses the phone's
#          hardware encoder/decoder - JNI + NDK media)
#
#  FIXES compared to v1 (see the logs of the first run):
#   * x265 : its ARM64 assembly step called the *host* compiler ("unknown target
#            CPU 'armv8-a'"). The compiler is now forced to the Android target
#            (3 fallback variants: multilib 8/10/12-bit -> 8-bit -> no-asm).
#   * fdk-aac : v2.0.3 includes <log/log.h> (Android platform header that is not
#            in the NDK). A tiny stub header is provided (plus a source-patch
#            fallback variant).
#
#  Design: every library is built on its own. A library may have several
#  "variants" that are tried one after the other. Optional libraries that fail
#  are skipped (warning) and the rest continues. If FFmpeg fails to configure /
#  link, the script reads the error, drops the culprit library and retries.
#  REQUIRED (the build stops with a clear message if they cannot be built):
#  x264, x265, fdk-aac, mp3lame.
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
THEORA_VER="${THEORA_VER:-1.1.1}"
VPX_REF="${VPX_REF:-v1.14.1}"
SVTAV1_REF="${SVTAV1_REF:-v2.3.0}"        # same version that linked fine in the first run
DAV1D_REF="${DAV1D_REF:-1.5.1}"
AOM_VER="${AOM_VER:-3.11.0}"
OPENH264_REF="${OPENH264_REF:-v2.4.1}"
TWOLAME_VER="${TWOLAME_VER:-0.4.0}"
OPENJPEG_REF="${OPENJPEG_REF:-v2.5.3}"
WEBP_REF="${WEBP_REF:-v1.5.0}"
SOXR_VER="${SOXR_VER:-0.1.3}"
ZIMG_REF="${ZIMG_REF:-release-3.0.5}"
FREETYPE_VER="${FREETYPE_VER:-2.13.3}"
FRIBIDI_VER="${FRIBIDI_VER:-1.0.16}"
HARFBUZZ_VER="${HARFBUZZ_VER:-10.1.0}"
LIBASS_VER="${LIBASS_VER:-0.17.3}"
LIBXML2_VER="${LIBXML2_VER:-2.13.5}"
API="${API:-24}"                           # Android API level of the build (>= 24 for MediaCodec NDK)

# ------------------------------ paths ----------------------------------------
ROOT="${ROOT:-$(pwd)/ffbuild}"; export ROOT
SRC="$ROOT/src"; PREFIX="$ROOT/prefix"; OUT="$ROOT/out"; LOGS="$ROOT/logs"; DL="$ROOT/dl"; FFOUT="$ROOT/ffmpeg-install"
STUBS="$ROOT/stubs"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
TARGET=aarch64-linux-android

# build order matters (dependencies first)
LIBS=(x264 x265 fdkaac lame opus ogg vorbis theora vpx svtav1 dav1d aom openh264 twolame openjpeg webp soxr zimg
      freetype fribidi harfbuzz libass xml2)
REQUIRED_LIBS=(x264 x265 fdkaac lame)
# optional things that may be dropped when FFmpeg cannot link (first = dropped first)
FF_DROP_ORDER=(libass harfbuzz fribidi freetype aom zimg openh264 webp theora twolame openjpeg soxr xml2 svtav1 vpx dav1d mediacodec)

declare -A FFFLAG=( [x264]=libx264 [x265]=libx265 [fdkaac]=libfdk-aac [lame]=libmp3lame [opus]=libopus
                    [vorbis]=libvorbis [theora]=libtheora [vpx]=libvpx [svtav1]=libsvtav1 [dav1d]=libdav1d
                    [aom]=libaom [openh264]=libopenh264 [twolame]=libtwolame [openjpeg]=libopenjpeg
                    [webp]=libwebp [soxr]=libsoxr [zimg]=libzimg [freetype]=libfreetype [fribidi]=libfribidi
                    [harfbuzz]=libharfbuzz [libass]=libass [xml2]=libxml2 [mediacodec]="jni mediacodec" )

# variants tried one after the other for libraries that have more than one
declare -A TIERS=( [x264]="all 8bit" [x265]="multilib single noasm" [fdkaac]="android-log-compat patched"
                   [opus]="default nointrinsics" [harfbuzz]="full minimal" [fribidi]="full minimal"
                   [openh264]="full minimal" )

# words that identify a library inside an FFmpeg configure / link error
declare -A KEYS=( [libass]='libass|ass_[a-z]' [harfbuzz]='harfbuzz|hb_[a-z]' [fribidi]='fribidi' [freetype]='freetype|FT_[A-Z]'
                  [aom]='libaom|aom_codec|aom_image' [zimg]='zimg' [openh264]='openh264|Wels[A-Z]' [webp]='webp' [theora]='theora'
                  [twolame]='twolame' [openjpeg]='openjp|opj_' [soxr]='soxr' [xml2]='libxml|xml2|xmlCheck'
                  [svtav1]='svtav1|svt-av1|svt_|EbSvt' [vpx]='vpx' [dav1d]='dav1d'
                  [mediacodec]='mediacodec|mediandk|AMediaCodec|jni\.h|ndk_codec' )

say()  { echo -e "\n=== $* ==="; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

retry() { local n=0; until "$@"; do n=$((n+1)); [[ $n -ge 4 ]] && return 1; echo "retry $n: $*" >&2; sleep $((n*5)); done; }

in_list() { local x=$1; shift; local i; for i in "$@"; do [[ "$i" == "$x" ]] && return 0; done; return 1; }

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
  mkdir -p "$SRC" "$PREFIX/lib/pkgconfig" "$OUT" "$LOGS" "$DL" "$STUBS/log"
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
  # Android log compatibility header only; it does NOT stub or replace the FDK-AAC codec.
  cat > "$STUBS/log/log.h" <<'EOF'
#ifndef MP_ANDROID_LOG_COMPAT_H
#define MP_ANDROID_LOG_COMPAT_H
#define android_errorWriteLog(...) ((void)0)
#define android_errorWriteWithInfoLog(...) ((void)0)
#endif
EOF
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
    # CMake copies the NDK's implicit link libraries into the .pc files ("-l-l:libunwind.a", "-lc++" ...).
    # They do not exist as written / clash with libc++_shared, which FFmpeg links itself.
    sed -i -E -e 's/-l-l:libunwind\.a//g' -e 's/-l:libunwind\.a//g' -e 's/-lunwind//g' \
           -e 's/-lc\+\+([[:space:]]|$)/\1/g' -e 's/-lc\+\+_static//g' \
           -e 's/-lstdc\+\+//g' -e 's/-lpthread//g' -e 's/-lrt//g' -e 's/-lgcc_s//g' -e 's/-lgcc//g' \
           -e 's/-lx265_main1[02]//g' -e 's/x265_main1[02]\.a//g' "$p"
  done
}

cmake_common() {
  CMAKE_ARGS=( -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake"
    -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM="android-$API" -DANDROID_STL=c++_shared
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_POLICY_VERSION_MINIMUM=3.5
    -DBUILD_SHARED_LIBS=OFF -DCMAKE_FIND_ROOT_PATH="$PREFIX" )
}

# configure + build + install a CMake project:  cmake_build <source-dir> <build-dir> [extra cmake args...]
cmake_build() {
  local s=$1 b=$2; shift 2
  cmake_common
  rm -rf "$b"
  cmake -S "$s" -B "$b" -G "Unix Makefiles" "${CMAKE_ARGS[@]}" "$@" || return 1
  cmake --build "$b" -j"$JOBS" || return 1
  cmake --install "$b" || return 1
}

autotools_build() {  # dir configure-args...
  local dir=$1; shift
  cd "$dir" || return 1
  refresh_config
  ./configure --host="$TARGET" --prefix="$PREFIX" --disable-shared --enable-static --with-pic "$@" || return 1
  make -j"$JOBS" || return 1
  make install || return 1
}

write_cross() {  # Meson cross file (used by the new meson based libraries)
  cat > "$ROOT/android-cross-full.txt" <<EOF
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

[properties]
needs_exe_wrapper = true

[built-in options]
c_args = ['-O3', '-fPIC', '-I$PREFIX/include']
cpp_args = ['-O3', '-fPIC', '-I$PREFIX/include']
c_link_args = ['-L$PREFIX/lib']
cpp_link_args = ['-L$PREFIX/lib']
EOF
}

meson_build() {  # source-dir meson-args...
  local d=$1; shift
  write_cross
  rm -rf "$d/build-android"
  meson setup "$d/build-android" "$d" --cross-file "$ROOT/android-cross-full.txt" --prefix "$PREFIX" --libdir lib \
    --default-library static --buildtype release --wrap-mode=nodownload "$@" || return 1
  ninja -C "$d/build-android" -j"$JOBS" || return 1
  ninja -C "$d/build-android" install || return 1
}

# merge several static archives into one (llvm-ar MRI script, manual fallback)
merge_archives() {  # out.a in1.a in2.a ...
  local out=$1; shift
  local script="CREATE $out"$'\n' a tmp i=0 o
  for a in "$@"; do script+="ADDLIB $a"$'\n'; done
  script+="SAVE"$'\n'"END"$'\n'
  rm -f "$out"
  if printf '%s' "$script" | "$AR" -M 2>/dev/null && [[ -s "$out" ]]; then return 0; fi
  warn "ar -M failed, merging archives by hand"
  rm -f "$out"; tmp=$(mktemp -d)
  for a in "$@"; do
    i=$((i+1)); mkdir -p "$tmp/$i"
    ( cd "$tmp/$i" && "$AR" x "$(readlink -f "$a")" ) || return 1
    for o in "$tmp/$i"/*.o; do [[ -f "$o" ]] && mv "$o" "$tmp/$i/m${i}_$(basename "$o")"; done
  done
  "$AR" rcs "$out" "$tmp"/*/m*.o || return 1
  rm -rf "$tmp"
}

mark_variant() { echo "$2" > "$ROOT/variant-$1.txt"; }

# ------------------------------ libraries ------------------------------------
build_x264() {  # variants: all (8+10 bit) | 8bit
  local v=${1:-all} d bd=(--bit-depth=all)
  [[ "$v" == 8bit ]] && bd=(--bit-depth=8)
  d=$(git_get x264 "$X264_REF" https://code.videolan.org/videolan/x264.git https://github.com/mirror/x264.git)
  cd "$d"
  ./configure --prefix="$PREFIX" --host="$TARGET" --cross-prefix="$TOOLCHAIN/bin/llvm-" \
    --enable-static --disable-shared --enable-pic --disable-cli --disable-opencl \
    --disable-avs --disable-swscale --disable-lavf --disable-ffms --disable-gpac --disable-lsmash "${bd[@]}"
  make -j"$JOBS"
  make install
  fix_pc
  mark_variant x264 "$v"
}

# x265: the ARM64 assembly files are compiled by a CMake custom command that calls
# ${CMAKE_CXX_COMPILER} WITHOUT the Android target -> host (x86) clang -> "unknown target CPU 'armv8-a'".
patch_x265() {
  local d=$1 f
  [[ -f "$d/.patched-target" ]] && return 0
  while IFS= read -r f; do
    sed -i -E 's#(COMMAND[[:space:]]+)\$\{CMAKE_(CXX|C)_COMPILER\}#\1${CMAKE_\2_COMPILER} --target='"${TARGET}${API}"'#' "$f"
  done < <(grep -rlE 'COMMAND[[:space:]]+\$\{CMAKE_(CXX|C)_COMPILER\}' "$d/source" --include=CMakeLists.txt --include='*.cmake' || true)
  touch "$d/.patched-target"
}

build_x265() {  # variants: multilib (8+10+12 bit) | single (8 bit) | noasm (8 bit, no assembly = slow)
  local v=${1:-multilib} d s b bits
  d="$SRC/x265"
  if [[ ! -f "$d/source/CMakeLists.txt" ]]; then
    d=$(tar_get x265 "https://bitbucket.org/multicoreware/x265_git/downloads/x265_${X265_VER}.tar.gz" \
                     "https://download.videolan.org/pub/videolan/x265/x265_${X265_VER}.tar.gz") \
      || d=$(git_get x265 "$X265_VER" https://bitbucket.org/multicoreware/x265_git.git)
  fi
  s="$d/source"; b="$d/build-$v"
  patch_x265 "$d"
  local common=( -DENABLE_SHARED=OFF -DENABLE_CLI=OFF -DENABLE_LIBNUMA=OFF
                 -DENABLE_SVE=OFF -DENABLE_SVE2=OFF -DENABLE_NEON_DOTPROD=OFF -DENABLE_NEON_I8MM=OFF )
  local asm=( -DENABLE_ASSEMBLY=ON ) comp=()
  [[ "$v" == noasm ]] && asm=( -DENABLE_ASSEMBLY=OFF )
  [[ "$v" == multilib ]] && comp=( -DCMAKE_C_COMPILER="$CC" -DCMAKE_CXX_COMPILER="$CXX" )
  rm -rf "$b"; mkdir -p "$b"

  if [[ "$v" == multilib ]]; then
    for bits in 12 10; do
      local hb=( -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF )
      [[ "$bits" == 12 ]] && hb+=( -DMAIN12=ON )
      cmake_common
      cmake -S "$s" -B "$b/$bits" -G "Unix Makefiles" "${CMAKE_ARGS[@]}" "${common[@]}" "${asm[@]}" "${comp[@]}" "${hb[@]}"
      cmake --build "$b/$bits" -j"$JOBS"
    done
    mkdir -p "$b/8"
    ln -sf "$b/10/libx265.a" "$b/8/libx265_main10.a"
    ln -sf "$b/12/libx265.a" "$b/8/libx265_main12.a"
    cmake_common
    cmake -S "$s" -B "$b/8" -G "Unix Makefiles" "${CMAKE_ARGS[@]}" "${common[@]}" "${asm[@]}" "${comp[@]}" \
      -DEXTRA_LIB="x265_main10.a;x265_main12.a" -DEXTRA_LINK_FLAGS="-L." -DLINKED_10BIT=ON -DLINKED_12BIT=ON
    cmake --build "$b/8" -j"$JOBS"
    cmake --install "$b/8"
    mv "$b/8/libx265.a" "$b/8/libx265_main.a"
    merge_archives "$b/8/libx265.a" "$b/8/libx265_main.a" "$b/10/libx265.a" "$b/12/libx265.a"
    "$NM" "$b/8/libx265.a" > "$b/syms.txt" 2>/dev/null || true
    grep -q 'x265_10bit' "$b/syms.txt" || { echo "merged libx265.a has no 10-bit code" >&2; return 1; }
    grep -q 'x265_12bit' "$b/syms.txt" || { echo "merged libx265.a has no 12-bit code" >&2; return 1; }
    cp -f "$b/8/libx265.a" "$PREFIX/lib/libx265.a"
  else
    cmake_common
    cmake -S "$s" -B "$b" -G "Unix Makefiles" "${CMAKE_ARGS[@]}" "${common[@]}" "${asm[@]}" "${comp[@]}"
    cmake --build "$b" -j"$JOBS"
    cmake --install "$b"
  fi
  [[ -f "$PREFIX/lib/pkgconfig/x265.pc" ]] || { echo "x265.pc was not installed" >&2; return 1; }
  fix_pc
  [[ "$v" == noasm ]] && warn "x265 was built WITHOUT ARM assembly: HEVC encoding will be very slow"
  mark_variant x265 "$v"
}

build_fdkaac() {  # variants: android-log-compat (real FDK AAC + Android log shim) | patched
  local v=${1:-android-log-compat} d f
  d=$(git_get fdkaac "$FDKAAC_REF" https://github.com/mstorsjo/fdk-aac.git)
  if [[ "$v" == patched ]]; then
    while IFS= read -r f; do
      sed -i -E -e '/#[[:space:]]*include[[:space:]]+[<"]log\/log\.h[>"]/d' \
                -e 's/android_errorWrite[A-Za-z]*Log\([^;]*\);//g' "$f"
    done < <(grep -rlE 'log/log\.h|android_errorWrite' "$d" --include='*.cpp' --include='*.h' --include='*.c' || true)
  fi
  cmake_build "$d" "$d/build-android" -DBUILD_PROGRAMS=OFF \
    -DCMAKE_C_FLAGS="$CFLAGS -I$STUBS" -DCMAKE_CXX_FLAGS="$CXXFLAGS -I$STUBS"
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
  mark_variant fdkaac "$v"
}

build_lame() {
  local d; d=$(tar_get lame "https://downloads.sourceforge.net/project/lame/lame/${LAME_VER}/lame-${LAME_VER}.tar.gz" \
                            "https://deb.debian.org/debian/pool/main/l/lame/lame_${LAME_VER}.orig.tar.gz")
  ac_cv_func_malloc_0_nonnull=yes ac_cv_func_realloc_0_nonnull=yes \
    autotools_build "$d" --disable-frontend --disable-decoder --disable-gtktest --disable-analyzer-hooks
}

build_opus() {  # variants: default | nointrinsics
  local v=${1:-default} d extra=()
  [[ "$v" == nointrinsics ]] && extra=(--disable-intrinsics)
  d=$(tar_get opus "https://downloads.xiph.org/releases/opus/opus-${OPUS_VER}.tar.gz" \
                   "https://github.com/xiph/opus/releases/download/v${OPUS_VER}/opus-${OPUS_VER}.tar.gz")
  autotools_build "$d" --disable-doc --disable-extra-programs "${extra[@]}"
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

build_theora() {
  local d; d=$(tar_get theora "https://downloads.xiph.org/releases/theora/libtheora-${THEORA_VER}.tar.gz" \
                              "https://github.com/xiph/theora/archive/refs/tags/v${THEORA_VER}.tar.gz")
  autotools_build "$d" --with-ogg="$PREFIX" --disable-oggtest --disable-vorbistest --disable-sdltest \
    --disable-examples --disable-spec --disable-doc --disable-asm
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
  cmake_build "$d" "$d/build-android" -DBUILD_APPS=OFF -DBUILD_DEC=OFF -DBUILD_TESTING=OFF -DENABLE_AVX512=OFF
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

build_aom() {
  local d; d=$(git_get aom "v${AOM_VER}" https://aomedia.googlesource.com/aom) \
    || d=$(tar_get aom "https://storage.googleapis.com/aom-releases/libaom-${AOM_VER}.tar.gz")
  cmake_build "$d" "$d/build-android" -DENABLE_DOCS=OFF -DENABLE_EXAMPLES=OFF -DENABLE_TESTDATA=OFF \
    -DENABLE_TESTS=OFF -DENABLE_TOOLS=OFF
  fix_pc
}

build_openh264() {  # variants: full | minimal
  local v=${1:-full} d opts=()
  [[ "$v" == full ]] && opts=(-Dtests=disabled)
  d=$(git_get openh264 "$OPENH264_REF" https://github.com/cisco/openh264.git)
  meson_build "$d" "${opts[@]}"
  fix_pc
}

build_twolame() {
  local d; d=$(tar_get twolame "https://github.com/njh/twolame/releases/download/${TWOLAME_VER}/twolame-${TWOLAME_VER}.tar.gz" \
                               "https://downloads.sourceforge.net/project/twolame/twolame/${TWOLAME_VER}/twolame-${TWOLAME_VER}.tar.gz")
  cd "$d"
  refresh_config
  ./configure --host="$TARGET" --prefix="$PREFIX" --disable-shared --enable-static --with-pic --disable-sndfile
  make -C libtwolame -j"$JOBS"
  make -C libtwolame install
  make install-pkgconfigDATA || true
  if [[ ! -f "$PREFIX/lib/pkgconfig/twolame.pc" ]]; then
    cat > "$PREFIX/lib/pkgconfig/twolame.pc" <<EOF
prefix=$PREFIX
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: twolame
Description: MPEG Audio Layer 2 encoder
Version: $TWOLAME_VER
Libs: -L\${libdir} -ltwolame
Libs.private: -lm
Cflags: -I\${includedir} -DLIBTWOLAME_STATIC
EOF
  fi
  fix_pc
}

build_openjpeg() {
  local d; d=$(git_get openjpeg "$OPENJPEG_REF" https://github.com/uclouvain/openjpeg.git)
  cmake_build "$d" "$d/build-android" -DBUILD_CODEC=OFF -DBUILD_TESTING=OFF -DBUILD_DOC=OFF \
    -DBUILD_STATIC_LIBS=ON -DBUILD_PKGCONFIG_FILES=ON -DBUILD_THIRDPARTY=OFF
  fix_pc
}

build_webp() {
  local d; d=$(git_get webp "$WEBP_REF" https://github.com/webmproject/libwebp.git https://chromium.googlesource.com/webm/libwebp)
  cmake_build "$d" "$d/build-android" -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF \
    -DWEBP_BUILD_GIF2WEBP=OFF -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF -DWEBP_BUILD_WEBPINFO=OFF \
    -DWEBP_BUILD_WEBPMUX=OFF -DWEBP_BUILD_EXTRAS=OFF -DWEBP_BUILD_LIBWEBPMUX=ON
  fix_pc
}

build_soxr() {
  local d; d=$(tar_get soxr "https://downloads.sourceforge.net/project/soxr/soxr-${SOXR_VER}-Source.tar.xz") \
    || d=$(git_get soxr "$SOXR_VER" https://github.com/chirlu/soxr.git)
  cmake_build "$d" "$d/build-android" -DBUILD_TESTS=OFF -DBUILD_EXAMPLES=OFF -DWITH_OPENMP=OFF \
    -DWITH_LSR_BINDINGS=OFF -DHAVE_WORDS_BIGENDIAN=0 -DWORDS_BIGENDIAN=0
  fix_pc
}

build_zimg() {
  local d; d=$(git_get zimg "$ZIMG_REF" https://github.com/sekrit-twc/zimg.git)
  retry git -C "$d" submodule update --init --depth 1 --recursive >&2
  ( cd "$d" && ./autogen.sh )
  autotools_build "$d" --disable-testapp --disable-example --disable-unit-test
  fix_pc
}

build_freetype() {
  local d; d=$(tar_get freetype "https://download.savannah.gnu.org/releases/freetype/freetype-${FREETYPE_VER}.tar.xz" \
                                "https://downloads.sourceforge.net/project/freetype/freetype2/${FREETYPE_VER}/freetype-${FREETYPE_VER}.tar.xz")
  cmake_build "$d" "$d/build-android" -DFT_DISABLE_ZLIB=TRUE -DFT_DISABLE_BZIP2=TRUE -DFT_DISABLE_PNG=TRUE \
    -DFT_DISABLE_HARFBUZZ=TRUE -DFT_DISABLE_BROTLI=TRUE
  [[ -f "$PREFIX/lib/pkgconfig/freetype2.pc" ]] || { echo "freetype2.pc was not installed" >&2; return 1; }
  fix_pc
}

build_fribidi() {  # variants: full | minimal
  local v=${1:-full} d opts=()
  [[ "$v" == full ]] && opts=(-Ddocs=false -Dbin=false -Dtests=false)
  d=$(tar_get fribidi "https://github.com/fribidi/fribidi/releases/download/v${FRIBIDI_VER}/fribidi-${FRIBIDI_VER}.tar.xz")
  meson_build "$d" "${opts[@]}"
  fix_pc
}

build_harfbuzz() {  # variants: full | minimal
  local v=${1:-full} d opts
  if [[ "$v" == full ]]; then
    opts=(-Dfreetype=enabled -Dglib=disabled -Dgobject=disabled -Dicu=disabled -Dcairo=disabled -Dchafa=disabled
          -Dtests=disabled -Ddocs=disabled -Dintrospection=disabled -Dutilities=disabled -Dbenchmark=disabled)
  else
    opts=(-Dfreetype=enabled -Dtests=disabled)
  fi
  d=$(tar_get harfbuzz "https://github.com/harfbuzz/harfbuzz/releases/download/${HARFBUZZ_VER}/harfbuzz-${HARFBUZZ_VER}.tar.xz")
  meson_build "$d" "${opts[@]}"
  fix_pc
}

build_libass() {
  local d; d=$(tar_get libass "https://github.com/libass/libass/releases/download/${LIBASS_VER}/libass-${LIBASS_VER}.tar.xz")
  PKG_CONFIG="pkg-config --static" LIBS="-lc++_shared -lm" \
    autotools_build "$d" --disable-fontconfig --disable-directwrite --disable-coretext \
      --disable-require-system-font-provider --disable-asm --disable-libunibreak --disable-test --disable-profile
  fix_pc
}

build_xml2() {
  local d; d=$(tar_get xml2 "https://download.gnome.org/sources/libxml2/${LIBXML2_VER%.*}/libxml2-${LIBXML2_VER}.tar.xz" \
                            "https://ftp.gnome.org/pub/GNOME/sources/libxml2/${LIBXML2_VER%.*}/libxml2-${LIBXML2_VER}.tar.xz")
  autotools_build "$d" --without-python --without-lzma --without-iconv --without-icu --without-readline \
    --without-modules --without-docbook --without-debug --without-ftp --without-http --without-zlib --without-legacy
  fix_pc
}

# ------------------------------ FFmpeg ---------------------------------------
step_ffmpeg() {  # names of the libraries / features to enable ...
  local libs=("$@") l f d fl=()
  if [[ -d "$SRC/ffmpeg/.git" ]]; then
    d="$SRC/ffmpeg"; ( cd "$d" && make distclean >/dev/null 2>&1 || true )
  else
    d=$(git_get ffmpeg "$FFMPEG_REF" https://github.com/FFmpeg/FFmpeg.git https://git.ffmpeg.org/ffmpeg.git)
  fi
  for l in "${libs[@]}"; do
    for f in ${FFFLAG[$l]:-}; do fl+=("--enable-$f"); done
  done
  fix_pc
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
  || { echo "---- config.log (tail) ----"; tail -n 80 ffbuild/config.log; return 1; }
  make -j"$JOBS"
  make install
}

declare -A PKEYS=( [x264]='x264' [x265]='x265' [fdkaac]='fdk[-_]?aac|fdk_|aacenc' [lame]='mp3lame|lame_' )
# which REQUIRED library is to blame?  prints its name (or nothing)
find_protected() {  # logfile
  local log=$1 errs l
  errs=$(grep -iE 'ERROR:|error:|undefined reference|undefined symbol|not found|unable to find|cannot find' "$log" | tail -n 80 || true)
  for l in "${REQUIRED_LIBS[@]}"; do
    if grep -qiE "${PKEYS[$l]}" <<<"$errs"; then echo "$l"; return 0; fi
  done
  return 0
}

# which optional library is to blame for a failed FFmpeg log?   prints its name (or nothing)
find_culprit() {  # logfile enabled-libs...
  local log=$1; shift
  local errs l
  errs=$(grep -iE 'ERROR:|error:|undefined reference|undefined symbol|not found|unable to find|cannot find' "$log" | tail -n 80 || true)
  for l in "${FF_DROP_ORDER[@]}"; do
    in_list "$l" "$@" || continue
    [[ -n "${KEYS[$l]:-}" ]] || continue
    if grep -qiE "${KEYS[$l]}" <<<"$errs"; then echo "$l"; return 0; fi
  done
  return 0
}

# ------------------------------ packaging ------------------------------------
check_str() {  # strings-file needle   -> prints count
  local n; n=$(grep -cx -- "$2" "$1" || true); echo "${n:-0}"
}

package_all() {
  local PKG="$ROOT/package/arm64-v8a" n f new base src c
  local SYS_RE='^(libc|libm|libdl|libz|liblog|libandroid|libmediandk|libnativewindow|libEGL|libGLESv2|libvulkan|libOpenSLES|libstdc\+\+|libcamera2ndk)\.so$'
  local REQ_MISSING=() BAD_DEPS=() LINES=()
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
    while read -r c; do
      if [[ "$c" =~ ^(lib(av|sw)[a-z]+)-[0-9]+\.so$ ]]; then
        new="${BASH_REMATCH[1]}.so"
        patchelf --page-size 16384 --replace-needed "$c" "$new" "$f"
      fi
    done < <(readelf -d "$f" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
  done
  "$STRIP" --strip-unneeded "$PKG"/*.so

  # checks
  for f in "$PKG"/*.so; do
    if readelf -d "$f" | grep -Eq 'Shared library: \[lib(av|sw)[a-z]+-[0-9]+\.so\]'; then die "versioned library name left in $(basename "$f")"; fi
    while read -r c; do
      [[ -f "$PKG/$c" ]] && continue
      [[ "$c" =~ $SYS_RE ]] && continue
      BAD_DEPS+=("$(basename "$f") needs $c")
    done < <(readelf -d "$f" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
  done
  readelf -lW "$PKG/libavcodec.so" | grep -q "LOAD.*0x4000" || warn "libavcodec.so is not 16 KB aligned"
  [[ ${#BAD_DEPS[@]} -eq 0 ]] || warn "unexpected dependencies: ${BAD_DEPS[*]}"

  # is everything we asked for really inside?
  local SC="$ROOT/strings-avcodec.txt" SF="$ROOT/strings-avfilter.txt"
  strings -a "$PKG/libavcodec.so" > "$SC"; strings -a "$PKG/libavfilter.so" > "$SF"
  local item lib needle file label cnt
  for item in x264:libx264 x265:libx265 fdkaac:libfdk_aac lame:libmp3lame opus:libopus vorbis:libvorbis theora:libtheora \
              vpx:libvpx svtav1:libsvtav1 dav1d:libdav1d aom:libaom-av1 openh264:libopenh264 twolame:libtwolame \
              openjpeg:libopenjpeg webp:libwebp mediacodec:h264_mediacodec mediacodec:hevc_mediacodec; do
    lib=${item%%:*}; needle=${item#*:}
    in_list "$lib" "${FF_ENABLED[@]}" || continue
    cnt=$(check_str "$SC" "$needle")
    LINES+=("$(printf '  %-18s %s' "$needle" "$cnt")")
    if [[ "$cnt" == 0 ]]; then
      in_list "$lib" "${REQUIRED_LIBS[@]}" && REQ_MISSING+=("$needle")
      LINES+=("    ^^^ MISSING - was enabled but not found in libavcodec.so")
    fi
  done
  for item in libass:subtitles zimg:zscale freetype:drawtext; do
    lib=${item%%:*}; needle=${item#*:}
    in_list "$lib" "${FF_ENABLED[@]}" || continue
    cnt=$(check_str "$SF" "$needle")
    LINES+=("$(printf '  %-18s %s   (filter)' "$needle" "$cnt")")
    [[ "$cnt" == 0 ]] && LINES+=("    ^^^ MISSING - was enabled but not found in libavfilter.so")
  done

  {
    echo "Media Point FFmpeg build  -  $(date -u +%Y-%m-%d)"
    echo "FFmpeg ref: $FFMPEG_REF  commit: $(git -C "$SRC/ffmpeg" rev-parse --short HEAD 2>/dev/null || echo ?)"
    echo "NDK: $(grep -E 'Pkg.Revision' "$NDK/source.properties" 2>/dev/null || echo "$NDK")  API: $API"
    echo "Libraries OK: ${OK_LIBS[*]:-}"
    echo "Libraries skipped: ${SKIPPED_LIBS[*]:-none}"
    echo "Dropped for linking: ${DROPPED_LIBS[*]:-none}"
    echo "Enabled in FFmpeg: ${FF_ENABLED[*]}"
    echo "Build variants used:"
    for f in "$ROOT"/variant-*.txt; do [[ -f "$f" ]] && echo "  $(basename "$f" .txt | sed 's/^variant-//'): $(cat "$f")"; done
    echo
    echo "configuration:"
    strings -a "$PKG/libavutil.so" | grep -m1 -- '--enable-' || true
    echo
    echo "Encoder / filter names found inside the .so files (count, 0 = absent):"
    printf '%s\n' "${LINES[@]}"
    echo
    [[ ${#BAD_DEPS[@]} -eq 0 ]] || { echo "WARNING unexpected dependencies:"; printf '  %s\n' "${BAD_DEPS[@]}"; echo; }
    echo "License: GPL v3 + nonfree (fdk-aac). Personal use only - do not redistribute."
  } > "$ROOT/package/BUILD_INFO.txt"
  cat "$ROOT/package/BUILD_INFO.txt"
  ( cd "$ROOT/package" && zip -q -r "$OUT/ffmpeg-android-arm64-jniLibs.zip" arm64-v8a BUILD_INFO.txt )
  say "DONE: $OUT/ffmpeg-android-arm64-jniLibs.zip"
  [[ ${#REQ_MISSING[@]} -eq 0 ]] || die "required encoders missing from the result: ${REQ_MISSING[*]} - see BUILD_INFO.txt"
}

# ------------------------------ main -----------------------------------------
run_lib() {  # runs one library, trying its variants one after the other (each variant = its own bash process)
  local n=$1 t
  for t in ${TIERS[$n]:-default}; do
    say "$n: variant '$t'"
    if bash "$SELF" --variant "$n" "$t"; then return 0; fi
    warn "$n: variant '$t' failed"
  done
  return 1
}

try_lib() {
  local n=$1
  say "library: $n"
  if bash "$SELF" --lib "$n" >"$LOGS/$n.log" 2>&1; then
    OK_LIBS+=("$n"); echo "OK"
  else
    SKIPPED_LIBS+=("$n"); warn "$n FAILED - last log lines:"; tail -n 40 "$LOGS/$n.log" >&2
  fi
}

main() {
  local t missing=()
  for t in git curl cmake make meson ninja pkg-config patchelf zip unzip tar readelf strings autoconf automake libtoolize perl; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  [[ ${#missing[@]} -eq 0 ]] || die "missing tools: ${missing[*]}  (Ubuntu: sudo apt-get install build-essential git curl cmake ninja-build meson pkg-config autoconf automake libtool patchelf zip unzip binutils xz-utils perl python3)"
  mkdir -p "$ROOT"; rm -f "$ROOT"/variant-*.txt
  setup_env
  echo "NDK: $NDK"; "$CC" --version | head -n1; echo "API $API, jobs $JOBS, FFmpeg $FFMPEG_REF"

  OK_LIBS=(); SKIPPED_LIBS=(); DROPPED_LIBS=(); FF_ENABLED=()
  local l
  for l in "${LIBS[@]}"; do try_lib "$l"; done

  for l in "${REQUIRED_LIBS[@]}"; do
    in_list "$l" "${OK_LIBS[@]}" || die "required library '$l' failed to build - see $LOGS/$l.log (artifact build-logs)"
  done

  local enabled=() attempt=0 drop keep
  for l in "${OK_LIBS[@]}"; do [[ -n "${FFFLAG[$l]:-}" ]] && enabled+=("$l"); done
  enabled+=(mediacodec)                       # hardware encoder / decoder through the phone's MediaCodec
  while true; do
    attempt=$((attempt+1))
    say "FFmpeg build, attempt $attempt, enabled: ${enabled[*]}"
    if bash "$SELF" --ffmpeg "${enabled[@]}" >"$LOGS/ffmpeg-$attempt.log" 2>&1; then echo "FFmpeg OK"; break; fi
    warn "FFmpeg attempt $attempt failed - last log lines:"; tail -n 40 "$LOGS/ffmpeg-$attempt.log" >&2
    drop=$(find_culprit "$LOGS/ffmpeg-$attempt.log" "${enabled[@]}")
    if [[ -z "$drop" ]]; then
      l=$(find_protected "$LOGS/ffmpeg-$attempt.log")
      [[ -z "$l" ]] || die "FFmpeg cannot use the required library '$l' - see $LOGS/ffmpeg-$attempt.log (and $LOGS/$l.log). Not dropping other libraries for this."
      for l in "${FF_DROP_ORDER[@]}"; do if in_list "$l" "${enabled[@]}"; then drop=$l; break; fi; done
    fi
    [[ -n "$drop" ]] || die "FFmpeg failed and nothing optional is left to drop - see $LOGS/ffmpeg-$attempt.log"
    warn "dropping '$drop' and trying again"
    DROPPED_LIBS+=("$drop")
    keep=(); for l in "${enabled[@]}"; do [[ "$l" != "$drop" ]] && keep+=("$l"); done; enabled=("${keep[@]}")
  done
  FF_ENABLED=("${enabled[@]}")

  package_all
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  case "${1:-}" in
    --lib)     set -Eeuo pipefail; run_lib "$2" ;;
    --variant) set -Eeuo pipefail; setup_env; "build_$2" "${3:-default}" ;;
    --ffmpeg)  shift; set -Eeuo pipefail; setup_env; step_ffmpeg "$@" ;;
    *)         main ;;
  esac
fi
