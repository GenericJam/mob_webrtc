#!/usr/bin/env bash
# Builds the mob_webrtc native prebuilt bundle (beads webrtc-a9t.7): libssl
# (OpenSSL 3.5.9), libsrtp2 (2.7.0) and libopus (1.5.2, beads
# webrtc-a9t.22.1) for every Mob target, plus one header tree that is correct
# for all of them.
#
#   scripts/build_prebuilt.sh [--clean]
#
# Output: _native/dist/mob_webrtc_native-$VERSION.tgz and its .sha256. Layout
# (no top-level directory):
#
#   VERSIONS                     toolchain and source versions
#   licenses/{openssl,libsrtp,opus}/  upstream license texts
#   include/openssl/*.h          OpenSSL headers, see "Headers" below
#   include/srtp2/*.h
#   include/opus/*.h
#   lib/<target>/libssl.a
#   lib/<target>/libsrtp2.a
#   lib/<target>/libopus.a       float build, NEON/SSE picked at run time
#
# Sources not fetched by the script: _native/src/libsrtp and _native/src/opus
# are git checkouts at their tags, e.g.
#   git clone --depth 1 --branch v1.5.2 https://github.com/xiph/opus.git _native/src/opus
#
# <target> is a MobDev.Plugin.CppArchive target id. libcrypto is not in the
# bundle: the app links the OTP runtime's libcrypto.a, so libssl is built from
# the same OpenSSL tag with the same Configure scripts
# (mob_dev/scripts/release/openssl/<target>.sh), and this script fails unless
# every libcrypto symbol libssl and libsrtp2 use is defined in that target's
# OTP libcrypto.a and the version strings agree.
#
# Headers: OpenSSL's generated openssl/configuration.h differs on every target
# (BN word size, OPENSSL_NO_ASM, OPENSSL_SYS_iOS, OPENSSL_NO_ASYNC, RC4_INT),
# and ios_sim differs from ios_device, so 32/64-bit macros can't select it.
# Any header that differs by target is kept per target under
# include/<lib>/targets/<target>/, and a header in its place includes the
# right copy by compiler macros (__ANDROID__/__APPLE__, the arch macro,
# TARGET_OS_SIMULATOR). Each target's probe proves the bundle's include/
# preprocesses to exactly the macros of that target's own install tree and
# gives the same sizeof(BN_ULONG).
#
# Re-runnable: a target whose installs exist under _native/ is not rebuilt;
# --clean rebuilds all of them. The tarball is deterministic (sorted ustar
# entries, fixed mtime/owner/mode, gzip -n), so the same libraries give the
# same sha256.
set -euo pipefail

VERSION=0.2.0
TARGETS=(android_arm64 android_arm32 android_x86_64 ios_sim ios_device)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NATIVE="$ROOT/_native"
LOGS="$NATIVE/logs"
WORK="$NATIVE/check"
DIST="$NATIVE/dist"
NAME="mob_webrtc_native-$VERSION"

OPENSSL_GIT="${OPENSSL_GIT:-$HOME/code/openssl}"
OPENSSL_TAG=openssl-3.5.9
OPENSSL_SCRIPTS="${OPENSSL_SCRIPTS:-$HOME/code/mob_dev/scripts/release/openssl}"
LIBSRTP_SRC="$NATIVE/src/libsrtp"
LIBSRTP_TAG=v2.7.0
OPUS_SRC="$NATIVE/src/opus"
OPUS_TAG=v1.5.2
OTP_HASH="${OTP_HASH:-d199a49a}"
NDK="${ANDROID_NDK_ROOT:-$HOME/Library/Android/sdk/ndk/27.2.12479018}"
TC="$NDK/toolchains/llvm/prebuilt/darwin-x86_64/bin"
ANDROID_API=24
IOS_MIN=17.0
JOBS="$(sysctl -n hw.ncpu)"

# The OpenSSL scripts and CMake take compilers from the environment.
unset CC CXX CFLAGS CXXFLAGS CPPFLAGS LDFLAGS AR RANLIB

die() { echo "build_prebuilt: $*" >&2; exit 1; }
log() { echo "==> $*"; }

CLEAN=0
for arg in "$@"; do
  case "$arg" in
    --clean) CLEAN=1 ;;
    -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) die "unknown argument $arg (usage: build_prebuilt.sh [--clean])" ;;
  esac
done

# ── Per-target settings ────────────────────────────────────────────────────
# Sets T, SSL, SRTP, OPUS, OTP_CRYPTO, CC (the compiler a Mob cpp_archive uses
# for this target), NM and SYM_PREFIX (its C symbol prefix), BN_BYTES
# (expected sizeof(BN_ULONG)), COND (wrapper selection), and ABI/SDK plus
# ARCH_ID (what check_arch expects).
select_target() {
  T=$1
  SSL="$NATIVE/openssl-$T"
  SRTP="$NATIVE/libsrtp-$T"
  OPUS="$NATIVE/opus-$T"
  local otp
  case "$T" in
    android_arm64)
      otp="otp-android"; ABI=arm64-v8a; BN_BYTES=8; ARCH_ID=AArch64
      CC=("$TC/aarch64-linux-android$ANDROID_API-clang")
      COND='defined(__ANDROID__) && defined(__aarch64__)' ;;
    android_arm32)
      otp="otp-android-arm32"; ABI=armeabi-v7a; BN_BYTES=4; ARCH_ID=ARM
      CC=("$TC/armv7a-linux-androideabi$ANDROID_API-clang" -march=armv7-a -mfloat-abi=softfp -mthumb)
      COND='defined(__ANDROID__) && defined(__arm__)' ;;
    android_x86_64)
      otp="otp-android-x86_64"; ABI=x86_64; BN_BYTES=8; ARCH_ID="Advanced Micro Devices X86-64"
      CC=("$TC/x86_64-linux-android$ANDROID_API-clang")
      COND='defined(__ANDROID__) && defined(__x86_64__)' ;;
    ios_sim)
      # mob_dev's ios_sim.sh configures the generic `iossimulator-xcrun`
      # (no-asm, THIRTY_TWO_BIT), not `iossimulator-arm64-xcrun`, so the OTP
      # libcrypto has 32-bit BN words on this 64-bit target.
      otp="otp-ios-sim"; SDK=iphonesimulator; BN_BYTES=4; ARCH_ID="7 $IOS_MIN"
      CC=(xcrun -sdk "$SDK" clang -arch arm64 "-mios-simulator-version-min=$IOS_MIN")
      COND='defined(__APPLE__) && defined(__aarch64__) && TARGET_OS_SIMULATOR' ;;
    ios_device)
      otp="otp-ios-device"; SDK=iphoneos; BN_BYTES=8; ARCH_ID="2 $IOS_MIN"
      CC=(xcrun -sdk "$SDK" clang -arch arm64 "-miphoneos-version-min=$IOS_MIN")
      COND='defined(__APPLE__) && defined(__aarch64__) && !TARGET_OS_SIMULATOR' ;;
    *) die "unknown target $T" ;;
  esac
  case "$T" in
    android_*) NM=("$TC/llvm-nm"); SYM_PREFIX="" ;;
    ios_*) NM=(xcrun -sdk "$SDK" nm); SYM_PREFIX="_" ;;
  esac
  local crypto=("$HOME/.mob/cache/$otp-$OTP_HASH"/erts-*/lib/libcrypto.a)
  [ -f "${crypto[0]}" ] || die "$T: no OTP libcrypto.a under ~/.mob/cache/$otp-$OTP_HASH"
  OTP_CRYPTO="${crypto[0]}"
}

# ── Sources ────────────────────────────────────────────────────────────────
check_sources() {
  [ "$(git -C "$OPENSSL_GIT" describe --tags --exact-match HEAD)" = "$OPENSSL_TAG" ] ||
    die "$OPENSSL_GIT is not at $OPENSSL_TAG"
  [ -z "$(git -C "$OPENSSL_GIT" status --porcelain --ignored)" ] ||
    die "$OPENSSL_GIT has local changes or build output; it is copied as the OpenSSL source"
  [ "$(git -C "$LIBSRTP_SRC" rev-parse HEAD)" = "$(git -C "$LIBSRTP_SRC" rev-parse "$LIBSRTP_TAG^{commit}")" ] ||
    die "$LIBSRTP_SRC is not at $LIBSRTP_TAG"
  [ -z "$(git -C "$LIBSRTP_SRC" status --porcelain)" ] || die "$LIBSRTP_SRC has local changes"
  [ "$(git -C "$OPUS_SRC" rev-parse HEAD)" = "$(git -C "$OPUS_SRC" rev-parse "$OPUS_TAG^{commit}")" ] ||
    die "$OPUS_SRC is not at $OPUS_TAG"
  [ -z "$(git -C "$OPUS_SRC" status --porcelain)" ] || die "$OPUS_SRC has local changes"
  [ -d "$TC" ] || die "NDK toolchain not at $TC"
}

# ── Builds ─────────────────────────────────────────────────────────────────
build_openssl() {
  local src="$NATIVE/src/openssl-$T" logf="$LOGS/openssl-$T.log"
  if [ -f "$SSL/lib/libssl.a" ] && [ -f "$SSL/lib/libcrypto.a" ] && [ -f "$SSL/include/openssl/ssl.h" ]; then
    log "$T: OpenSSL already installed at ${SSL#"$ROOT"/}"
    return
  fi
  log "$T: building OpenSSL (log: ${logf#"$ROOT"/})"
  rm -rf "$src" "$SSL"
  mkdir -p "$src"
  # The release scripts build in place (make distclean first), so each target
  # gets its own copy of the source.
  rsync -a --exclude=/.git "$OPENSSL_GIT/" "$src/"
  OPENSSL_SRC="$src" PREFIX="$SSL" ANDROID_NDK_ROOT="$NDK" \
    bash "$OPENSSL_SCRIPTS/$T.sh" >"$logf" 2>&1 ||
    { tail -30 "$logf" >&2; die "$T: OpenSSL build failed"; }
  [ -f "$SSL/lib/libssl.a" ] || die "$T: OpenSSL install has no libssl.a"
}

build_libsrtp() {
  local build="$NATIVE/build/libsrtp-$T" logf="$LOGS/libsrtp-$T.log"
  if [ -f "$SRTP/lib/libsrtp2.a" ] && [ -f "$SRTP/include/srtp2/srtp.h" ]; then
    log "$T: libsrtp already installed at ${SRTP#"$ROOT"/}"
    return
  fi
  log "$T: building libsrtp (log: ${logf#"$ROOT"/})"
  rm -rf "$build" "$SRTP"
  local args=(-S "$LIBSRTP_SRC" -B "$build"
    -DENABLE_OPENSSL=ON -DLIBSRTP_TEST_APPS=OFF -DBUILD_SHARED_LIBS=OFF
    -DENABLE_WARNINGS_AS_ERRORS=OFF -DCMAKE_BUILD_TYPE=MinSizeRel
    "-DCMAKE_C_FLAGS=-ffunction-sections -fdata-sections" "-DCMAKE_INSTALL_PREFIX=$SRTP"
    "-DOPENSSL_ROOT_DIR=$SSL" "-DOPENSSL_INCLUDE_DIR=$SSL/include"
    "-DOPENSSL_CRYPTO_LIBRARY=$SSL/lib/libcrypto.a" "-DOPENSSL_SSL_LIBRARY=$SSL/lib/libssl.a")
  case "$T" in
    android_*)
      args+=("-DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/android.toolchain.cmake"
        "-DANDROID_ABI=$ABI" "-DANDROID_PLATFORM=$ANDROID_API" "-DCMAKE_FIND_ROOT_PATH=$SSL") ;;
    ios_*)
      args+=(-DCMAKE_SYSTEM_NAME=iOS "-DCMAKE_OSX_SYSROOT=$SDK" -DCMAKE_OSX_ARCHITECTURES=arm64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_MIN") ;;
  esac
  { cmake "${args[@]}" && cmake --build "$build" -j "$JOBS" && cmake --install "$build"; } >"$logf" 2>&1 ||
    { tail -30 "$logf" >&2; die "$T: libsrtp build failed"; }
  [ "$(sed -n 's/^OPENSSL_INCLUDE_DIR:[A-Z]*=//p' "$build/CMakeCache.txt")" = "$SSL/include" ] ||
    die "$T: libsrtp configured against an OpenSSL other than $SSL"
}

# libopus: float, static, no DNN features (DRED/OSCE/deep PLC are off by
# default and would download model weights). The CPU-specific kernels (NEON,
# SSE4.1/AVX2) are compiled in and chosen at run time where the target
# doesn't guarantee them.
build_opus() {
  local build="$NATIVE/build/opus-$T" logf="$LOGS/opus-$T.log"
  if [ -f "$OPUS/lib/libopus.a" ] && [ -f "$OPUS/include/opus/opus.h" ]; then
    log "$T: libopus already installed at ${OPUS#"$ROOT"/}"
    return
  fi
  log "$T: building libopus (log: ${logf#"$ROOT"/})"
  rm -rf "$build" "$OPUS"
  local args=(-S "$OPUS_SRC" -B "$build"
    -DBUILD_SHARED_LIBS=OFF -DOPUS_BUILD_SHARED_LIBRARY=OFF -DOPUS_BUILD_TESTING=OFF
    -DOPUS_BUILD_PROGRAMS=OFF -DCMAKE_BUILD_TYPE=Release
    "-DCMAKE_C_FLAGS=-ffunction-sections -fdata-sections" "-DCMAKE_INSTALL_PREFIX=$OPUS")
  case "$T" in
    android_*)
      args+=("-DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/android.toolchain.cmake"
        "-DANDROID_ABI=$ABI" "-DANDROID_PLATFORM=$ANDROID_API") ;;
    ios_*)
      args+=(-DCMAKE_SYSTEM_NAME=iOS "-DCMAKE_OSX_SYSROOT=$SDK" -DCMAKE_OSX_ARCHITECTURES=arm64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_MIN") ;;
  esac
  { cmake "${args[@]}" && cmake --build "$build" -j "$JOBS" && cmake --install "$build"; } >"$logf" 2>&1 ||
    { tail -30 "$logf" >&2; die "$T: libopus build failed"; }
}

# ── Checks ─────────────────────────────────────────────────────────────────
# Every object in an archive is for this target: ELF machine on Android,
# LC_BUILD_VERSION platform (7 simulator, 2 device) and minos on iOS.
check_arch() {
  local lib=$1 found
  case "$T" in
    android_*)
      found=$("$TC/llvm-readelf" -h "$lib" | sed -n 's/^ *Machine: *//p' | sort -u) ;;
    ios_*)
      found=$(otool -l "$lib" | awk '/cmd LC_BUILD_VERSION/ {b=1} b && $1=="platform" {p=$2}
        b && $1=="minos" {print p, $2; b=0}' | sort -u) ;;
  esac
  [ "$found" = "$ARCH_ID" ] || die "$T: ${lib#"$ROOT"/} is built for '${found//$'\n'/, }', expected '$ARCH_ID'"
}

# Global defined / undefined symbol names of an archive, sorted for comm.
syms() {
  local mode=$1 lib=$2
  "${NM[@]}" -g "$mode" -P "$lib" 2>/dev/null | awk 'NF >= 2 && length($2) == 1 { print $1 }' | LC_ALL=C sort -u
}

# check_fits <archive> <label>: every libcrypto symbol the archive references
# (undefined in it, defined by the libcrypto.a built beside our libssl) is
# defined in the OTP runtime's libcrypto.a.
check_fits() {
  local lib=$1 label=$2 dir="$WORK/$T"
  syms --defined-only "$lib" >"$dir/$label.def"
  syms -u "$lib" | LC_ALL=C comm -23 - "$dir/$label.def" >"$dir/$label.ext"
  LC_ALL=C comm -12 "$dir/$label.ext" "$dir/crypto.def" >"$dir/$label.crypto"
  LC_ALL=C comm -23 "$dir/$label.crypto" "$dir/otp.def" >"$dir/$label.missing"
  local n_crypto n_other
  n_crypto=$(wc -l <"$dir/$label.crypto" | tr -d ' ')
  n_other=$(LC_ALL=C comm -23 "$dir/$label.ext" "$dir/crypto.def" | wc -l | tr -d ' ')
  [ "$n_crypto" -gt 0 ] || die "$T: $label references no libcrypto symbols; nm output is suspect"
  if [ -s "$dir/$label.missing" ]; then
    head -20 "$dir/$label.missing" >&2
    die "$T: $label uses $(wc -l <"$dir/$label.missing" | tr -d ' ') libcrypto symbols the OTP libcrypto.a lacks"
  fi
  echo "    $label: all $n_crypto libcrypto symbols defined in OTP libcrypto ($n_other other undefined, libc/compiler-rt)"
}

check_libcrypto_fit() {
  local dir="$WORK/$T" key own otp hdr
  rm -rf "$dir" && mkdir -p "$dir"
  log "$T: checking libssl/libsrtp2 against ${OTP_CRYPTO#"$HOME"/}"
  check_arch "$SSL/lib/libssl.a"
  check_arch "$SRTP/lib/libsrtp2.a"

  # libssl.a carries no version string of its own; the libcrypto.a built in
  # the same tree and Configure run does, and so do the installed headers.
  for key in 'OpenSSL [0-9]' 'platform: '; do
    own=$(strings -a "$SSL/lib/libcrypto.a" | { grep -E "^$key" || true; } | sort -u)
    otp=$(strings -a "$OTP_CRYPTO" | { grep -E "^$key" || true; } | sort -u)
    [ -n "$own" ] && [ "$own" = "$otp" ] ||
      die "$T: OTP libcrypto has '$otp' but the libssl build tree has '$own'"
    echo "    $own"
  done
  hdr=$(sed -n 's/^# *define OPENSSL_VERSION_TEXT *"\(.*\)"$/\1/p' "$SSL/include/openssl/opensslv.h")
  otp=$(strings -a "$OTP_CRYPTO" | { grep -E '^OpenSSL [0-9]' || true; } | sort -u)
  [ "$hdr" = "$otp" ] || die "$T: opensslv.h says '$hdr', OTP libcrypto says '$otp'"

  syms --defined-only "$SSL/lib/libcrypto.a" >"$dir/crypto.def"
  syms --defined-only "$OTP_CRYPTO" >"$dir/otp.def"
  if cmp -s "$dir/crypto.def" "$dir/otp.def"; then
    echo "    OTP libcrypto and the sibling libcrypto define the same $(wc -l <"$dir/otp.def" | tr -d ' ') global symbols"
  else
    echo "    note: OTP libcrypto and the sibling libcrypto define different global symbol sets"
  fi
  check_fits "$SSL/lib/libssl.a" libssl
  check_fits "$SRTP/lib/libsrtp2.a" libsrtp2
}

# libopus stands alone (libc and libm only); its archive must be for this
# target and define the encoder and decoder the audio NIF calls.
check_opus() {
  local dir="$WORK/$T" missing
  log "$T: checking libopus"
  check_arch "$OPUS/lib/libopus.a"
  syms --defined-only "$OPUS/lib/libopus.a" >"$dir/opus.def"
  missing=$(printf '%s\n' opus_encoder_create opus_encode_float opus_decoder_create opus_decode_float \
    opus_get_version_string | sed "s/^/${SYM_PREFIX}/" | LC_ALL=C sort | LC_ALL=C comm -23 - "$dir/opus.def")
  [ -z "$missing" ] || die "$T: libopus.a does not define ${missing//$'\n'/ }"
  echo "    libopus: $(wc -l <"$dir/opus.def" | tr -d ' ') global symbols, encoder and decoder present"
}

# ── Bundle ─────────────────────────────────────────────────────────────────
STAGE="$NATIVE/stage"
UNIFIED=()

# unify_headers <subdir> <install include of each target...>: copies files
# identical across targets; replaces the others with a selecting header.
unify_headers() {
  local sub=$1 t f first list i
  local -a dirs=()
  for t in "${TARGETS[@]}"; do
    case "$sub" in
      openssl) dirs+=("$NATIVE/openssl-$t/include/openssl") ;;
      srtp2) dirs+=("$NATIVE/libsrtp-$t/include/srtp2") ;;
      opus) dirs+=("$NATIVE/opus-$t/include/opus") ;;
    esac
  done
  first=$(cd "${dirs[0]}" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)
  for i in "${!dirs[@]}"; do
    list=$(cd "${dirs[$i]}" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)
    [ "$list" = "$first" ] || die "include/$sub file lists differ between ${TARGETS[0]} and ${TARGETS[$i]}"
  done
  mkdir -p "$STAGE/include/$sub"
  while IFS= read -r f; do
    local same=1
    for i in "${!dirs[@]}"; do
      cmp -s "${dirs[0]}/$f" "${dirs[$i]}/$f" || same=0
    done
    if [ "$same" = 1 ]; then
      mkdir -p "$(dirname "$STAGE/include/$sub/$f")"
      cp "${dirs[0]}/$f" "$STAGE/include/$sub/$f"
      continue
    fi
    [ "$f" = "${f##*/}" ] || die "include/$sub/$f differs by target but is not top-level"
    UNIFIED+=("$sub/$f")
    for i in "${!dirs[@]}"; do
      mkdir -p "$STAGE/include/$sub/targets/${TARGETS[$i]}"
      cp "${dirs[$i]}/$f" "$STAGE/include/$sub/targets/${TARGETS[$i]}/$f"
    done
    {
      echo "/* Generated by mob_webrtc scripts/build_prebuilt.sh. The installed"
      echo " * <$sub/$f> differs between the bundle's targets; each target's copy is in"
      echo " * targets/<target>/ and this header includes the one for the compiler's target. */"
      echo "#if defined(__APPLE__)"
      echo "# include <TargetConditionals.h>"
      echo "#endif"
      local kw="#if"
      for t in "${TARGETS[@]}"; do
        select_target "$t"
        echo "$kw $COND"
        echo "# include \"targets/$t/$f\""
        kw="#elif"
      done
      echo "#else"
      echo "# error \"mob_webrtc_native: no <$sub/$f> for this target\""
      echo "#endif"
    } >"$STAGE/include/$sub/$f"
  done <<<"$first"
}

# Each target's compiler sees the same macros and sizeof(BN_ULONG) through the
# bundle's include/ as through its own install tree.
check_headers() {
  local dir="$WORK/$T" probe="$WORK/$T/probe.c" n own_n=""
  log "$T: checking bundle headers against the target's install tree"
  {
    echo "#if defined(__APPLE__)"
    echo "#include <TargetConditionals.h>"
    echo "#endif"
    # asn1_mac.h is an #error stub; the __DECC_* pair is VMS-only.
    (cd "$STAGE/include/openssl" && ls -1 ./*.h) | sed 's|^\./||' | LC_ALL=C sort |
      grep -vE '^(asn1_mac\.h|__DECC_INCLUDE_(PRO|EPI)LOGUE\.h)$' | sed 's|.*|#include <openssl/&>|'
    echo "#include <srtp2/srtp.h>"
    (cd "$STAGE/include/srtp2" && ls -1 ./*.h) | sed 's|^\./||' | LC_ALL=C sort | sed 's|.*|#include <srtp2/&>|'
    (cd "$STAGE/include/opus" && ls -1 ./*.h) | sed 's|^\./||' | LC_ALL=C sort | sed 's|.*|#include <opus/&>|'
    echo "#ifdef EXPECT_BN_ULONG"
    echo "_Static_assert(sizeof(BN_ULONG) == EXPECT_BN_ULONG, \"sizeof(BN_ULONG)\");"
    echo "#endif"
  } >"$probe"
  local own=(-I "$SSL/include" -I "$SRTP/include" -I "$OPUS/include") bundle=(-I "$STAGE/include")

  "${CC[@]}" -E -dM "${own[@]}" "$probe" | LC_ALL=C sort >"$dir/own.macros"
  "${CC[@]}" -E -dM "${bundle[@]}" "$probe" | LC_ALL=C sort >"$dir/bundle.macros"
  diff "$dir/own.macros" "$dir/bundle.macros" >"$dir/macros.diff" ||
    { head -20 "$dir/macros.diff" >&2; die "$T: bundle headers define different macros than the target's install"; }

  for n in 4 8; do
    if "${CC[@]}" -fsyntax-only -DEXPECT_BN_ULONG=$n "${own[@]}" "$probe" 2>/dev/null; then
      [ -z "$own_n" ] || die "$T: sizeof(BN_ULONG) probe is not discriminating"
      own_n=$n
    fi
  done
  [ "$own_n" = "$BN_BYTES" ] || die "$T: install tree has sizeof(BN_ULONG) = ${own_n:-?}, expected $BN_BYTES"
  "${CC[@]}" -fsyntax-only -DEXPECT_BN_ULONG="$own_n" "${bundle[@]}" "$probe" ||
    die "$T: bundle headers give a different sizeof(BN_ULONG) than $own_n"
  echo "    $(wc -l <"$dir/own.macros" | tr -d ' ') macros identical; sizeof(BN_ULONG) = $own_n in both"
}

write_versions() {
  local mobdev_rev ssl_rev srtp_rev opus_rev
  mobdev_rev=$(git -C "$OPENSSL_SCRIPTS" log -1 --format=%h -- .)
  [ -z "$(git -C "$OPENSSL_SCRIPTS" status --porcelain -- .)" ] || mobdev_rev="$mobdev_rev+dirty"
  ssl_rev=$(git -C "$OPENSSL_GIT" rev-parse HEAD)
  srtp_rev=$(git -C "$LIBSRTP_SRC" rev-parse HEAD)
  opus_rev=$(git -C "$OPUS_SRC" rev-parse HEAD)
  cat <<EOF
bundle: $NAME
targets: ${TARGETS[*]}
openssl: $OPENSSL_TAG ($ssl_rev), libssl only; libcrypto is the OTP runtime's
openssl_configure: mob_dev scripts/release/openssl/<target>.sh at $mobdev_rev
otp_runtime: $OTP_HASH
libsrtp: $LIBSRTP_TAG ($srtp_rev), ENABLE_OPENSSL=ON MinSizeRel -ffunction-sections -fdata-sections
opus: $OPUS_TAG ($opus_rev), float, Release -ffunction-sections -fdata-sections, run-time CPU detection
android_ndk: $(sed -n 's/^Pkg.Revision = //p' "$NDK/source.properties") ($(sed -n 's/^Pkg.ReleaseName = //p' "$NDK/source.properties"))
android_api: $ANDROID_API
xcode: $(xcodebuild -version | paste -sd ' ' -)
ios_sdk: iphoneos $(xcrun --sdk iphoneos --show-sdk-version), iphonesimulator $(xcrun --sdk iphonesimulator --show-sdk-version)
ios_deployment_target: $IOS_MIN
headers_per_target: ${UNIFIED[*]:-none}
EOF
}

package() {
  local t tgz="$DIST/$NAME.tgz"
  rm -rf "$STAGE" && mkdir -p "$STAGE"
  unify_headers openssl
  unify_headers srtp2
  unify_headers opus
  for t in "${TARGETS[@]}"; do
    select_target "$t"
    mkdir -p "$STAGE/lib/$t"
    cp "$SSL/lib/libssl.a" "$SRTP/lib/libsrtp2.a" "$OPUS/lib/libopus.a" "$STAGE/lib/$t/"
  done
  mkdir -p "$STAGE/licenses/openssl" "$STAGE/licenses/libsrtp" "$STAGE/licenses/opus"
  cp "$OPENSSL_GIT/LICENSE.txt" "$STAGE/licenses/openssl/"
  cp "$LIBSRTP_SRC/LICENSE" "$STAGE/licenses/libsrtp/"
  cp "$OPUS_SRC/COPYING" "$STAGE/licenses/opus/"
  write_versions >"$STAGE/VERSIONS"

  for t in "${TARGETS[@]}"; do
    select_target "$t"
    check_headers
  done

  log "packaging ${tgz#"$ROOT"/}"
  find "$STAGE" -type d -exec chmod 755 {} +
  find "$STAGE" -type f -exec chmod 644 {} +
  find "$STAGE" -exec env TZ=UTC touch -h -t 200001010000.00 {} +
  (cd "$STAGE" && find . -mindepth 1 | sed 's|^\./||' | LC_ALL=C sort) >"$DIST/$NAME.files"
  (cd "$STAGE" && COPYFILE_DISABLE=1 /usr/bin/tar -c -f - -n -T "$DIST/$NAME.files" \
    --format ustar --uid 0 --gid 0 --uname root --gname root \
    --no-xattrs --no-acls --no-fflags --no-mac-metadata) | gzip -n -9 >"$tgz.partial"
  mv "$tgz.partial" "$tgz"
  shasum -a 256 "$tgz" | cut -d ' ' -f 1 >"$tgz.sha256"
  rm "$DIST/$NAME.files"
}

summary() {
  local t tgz="$DIST/$NAME.tgz"
  echo
  echo "bundle  ${tgz#"$ROOT"/}  $(stat -f %z "$tgz") bytes"
  echo "sha256  $(cat "$tgz.sha256")"
  for t in "${TARGETS[@]}"; do
    printf '  %-15s libssl.a %9s  libsrtp2.a %8s  libopus.a %8s\n' "$t" \
      "$(stat -f %z "$STAGE/lib/$t/libssl.a")" "$(stat -f %z "$STAGE/lib/$t/libsrtp2.a")" \
      "$(stat -f %z "$STAGE/lib/$t/libopus.a")"
  done
  echo "  per-target headers: ${UNIFIED[*]:-none}"
}

# ── Main ───────────────────────────────────────────────────────────────────
check_sources
mkdir -p "$LOGS" "$DIST"
for t in "${TARGETS[@]}"; do
  select_target "$t"
  if [ "$CLEAN" = 1 ]; then
    rm -rf "$SSL" "$SRTP" "$OPUS" "$NATIVE/src/openssl-$T" "$NATIVE/build/libsrtp-$T" "$NATIVE/build/opus-$T"
  fi
  build_openssl
  build_libsrtp
  build_opus
  check_libcrypto_fit
  check_opus
done
package
summary
