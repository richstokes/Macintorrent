#!/bin/bash
# Builds the native dependencies (OpenSSL, Boost headers, libtorrent) as static
# libraries. Sources are pinned by version and checksum. Everything lives outside
# the source tree so that Dropbox/iCloud/git never see it.
set -euo pipefail

PATCHES="$(cd "$(dirname "$0")" && pwd)/patches"
BUILD_ROOT="${MACINTORRENT_BUILD_ROOT:-$HOME/Library/Caches/Macintorrent-build}"
export MACOSX_DEPLOYMENT_TARGET=26.0

LT_VERSION=2.1.3
LT_SHA=de05681acc564651211b4351af7d633a7a225587f0604611d657729dec299ae6
BOOST_VERSION=1.92.0
BOOST_SHA=ea7b982002cc9dfbe59b0b217b206f470dc75f3de0bb2973d844118934d82411
SSL_VERSION=3.5.10
SSL_SHA=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03

ARCH="$(uname -m)"
DL="$BUILD_ROOT/dl"
SRC="$BUILD_ROOT/src"
PREFIX="$BUILD_ROOT/deps"
# Bump RECIPE when the build flags below change.
RECIPE=5
STAMP="$PREFIX/.stamp"
WANT="lt=$LT_VERSION boost=$BOOST_VERSION ssl=$SSL_VERSION arch=$ARCH target=$MACOSX_DEPLOYMENT_TARGET recipe=$RECIPE"

if [[ -f "$STAMP" && "$(cat "$STAMP")" == "$WANT" ]]; then
  exit 0
fi

command -v cmake >/dev/null || { echo "error: cmake is required (brew install cmake)" >&2; exit 1; }
GENERATOR="Unix Makefiles"
command -v ninja >/dev/null && GENERATOR="Ninja"
JOBS="$(sysctl -n hw.ncpu)"

fetch() { # url sha
  local file="$DL/${1##*/}"
  if [[ ! -f "$file" ]] || ! echo "$2  $file" | shasum -a 256 -c - >/dev/null 2>&1; then
    echo "    downloading ${1##*/}"
    curl -fL --retry 3 --progress-bar -o "$file.part" "$1"
    echo "$2  $file.part" | shasum -a 256 -c - >/dev/null || { echo "error: checksum mismatch for $1" >&2; exit 1; }
    mv "$file.part" "$file"
  fi
}

# Keeps the builder's home folder out of the binary (assertions record file names).
PATHMAP="-ffile-prefix-map=$BUILD_ROOT=."

LOG="$BUILD_ROOT/deps-build.log"
run() { "$@" >>"$LOG" 2>&1 || { echo "error: '$1' failed, last lines of $LOG:" >&2; tail -40 "$LOG" >&2; exit 1; }; }

echo "==> Building native dependencies (first run only, takes a few minutes)"
mkdir -p "$DL"
rm -rf "$SRC" "$PREFIX"
mkdir -p "$SRC" "$PREFIX/include" "$PREFIX/lib"
: >"$LOG"

fetch "https://github.com/openssl/openssl/releases/download/openssl-$SSL_VERSION/openssl-$SSL_VERSION.tar.gz" "$SSL_SHA"
fetch "https://github.com/boostorg/boost/releases/download/boost-$BOOST_VERSION/boost-$BOOST_VERSION-b2-nodocs.tar.xz" "$BOOST_SHA"
fetch "https://github.com/arvidn/libtorrent/releases/download/v$LT_VERSION/libtorrent-rasterbar-$LT_VERSION.tar.gz" "$LT_SHA"

echo "    OpenSSL $SSL_VERSION"
tar xf "$DL/openssl-$SSL_VERSION.tar.gz" -C "$SRC"
cd "$SRC/openssl-$SSL_VERSION"
# openssldir points at the CA bundle macOS ships, so HTTPS trackers validate.
# OpenSSL compiles its install folder in, so give it a neutral one and copy the result.
SSL_HOME=/opt/macintorrent-deps
run ./Configure "darwin64-$ARCH-cc" no-shared no-tests no-apps no-docs no-legacy no-module \
  --prefix="$SSL_HOME" --libdir=lib --openssldir=/private/etc/ssl
run make -j"$JOBS" build_libs
run make install_dev DESTDIR="$SRC/ssl-stage"
cp -R "$SRC/ssl-stage$SSL_HOME/include/openssl" "$PREFIX/include/"
cp "$SRC/ssl-stage$SSL_HOME"/lib/*.a "$PREFIX/lib/"

echo "    Boost $BOOST_VERSION (headers)"
tar xf "$DL/boost-$BOOST_VERSION-b2-nodocs.tar.xz" -C "$SRC" "boost-$BOOST_VERSION/boost"
mv "$SRC/boost-$BOOST_VERSION/boost" "$PREFIX/include/boost"
mkdir -p "$PREFIX/lib/cmake/Boost"
cat >"$PREFIX/lib/cmake/Boost/BoostConfig.cmake" <<CMAKE
set(Boost_FOUND TRUE)
set(Boost_VERSION $BOOST_VERSION)
set(Boost_MAJOR_VERSION ${BOOST_VERSION%%.*})
set(Boost_MINOR_VERSION $(echo "$BOOST_VERSION" | cut -d. -f2))
if(NOT TARGET Boost::headers)
  add_library(Boost::headers INTERFACE IMPORTED)
  set_target_properties(Boost::headers PROPERTIES INTERFACE_INCLUDE_DIRECTORIES "$PREFIX/include")
endif()
CMAKE

echo "    libtorrent $LT_VERSION (with WebTorrent)"
tar xf "$DL/libtorrent-rasterbar-$LT_VERSION.tar.gz" -C "$SRC"
# With encryption "enabled", libtorrent documents trying an encrypted connection first
# and falling back to plaintext. In practice new peers start with pe_support off, so it
# does the opposite. Start with it on to get the documented order.
PEER_SRC="$SRC/libtorrent-rasterbar-$LT_VERSION/src/torrent_peer.cpp"
sed -i '' 's/, pe_support(false)/, pe_support(true)/' "$PEER_SRC"
grep -q ', pe_support(true)' "$PEER_SRC" || { echo "error: the encryption patch no longer applies" >&2; exit 1; }
# libtorrent skips the default route of most VPNs on macOS, takes the VPN for a local network
# and tries to reach the internet around it. Nothing works then, magnet links least of all.
run patch -p1 -d "$SRC/libtorrent-rasterbar-$LT_VERSION" -i "$PATCHES/libtorrent-vpn-routes.patch"
run cmake -S "$SRC/libtorrent-rasterbar-$LT_VERSION" -B "$SRC/lt-build" -G "$GENERATOR" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_STANDARD=20 \
  -DCMAKE_C_FLAGS="$PATHMAP" -DCMAKE_CXX_FLAGS="$PATHMAP" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_PREFIX_PATH="$PREFIX" \
  -DBoost_DIR="$PREFIX/lib/cmake/Boost" \
  -DOPENSSL_ROOT_DIR="$PREFIX" -DOPENSSL_USE_STATIC_LIBS=TRUE \
  -DBUILD_SHARED_LIBS=OFF -Dwebtorrent=ON -Dencryption=ON -Ddht=ON
run cmake --build "$SRC/lt-build" -j "$JOBS"
run cmake --install "$SRC/lt-build"

# One archive to link against.
run libtool -static -no_warning_for_no_symbols -o "$BUILD_ROOT/libMacintorrentDeps.a" "$PREFIX"/lib/*.a
mv "$BUILD_ROOT/libMacintorrentDeps.a" "$PREFIX/lib/libMacintorrentDeps.a"

rm -rf "$SRC"
echo "$WANT" >"$STAMP"
echo "==> Dependencies ready in $PREFIX"
