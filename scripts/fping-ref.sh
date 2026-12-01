#!/bin/sh
# Build (once) the reference C fping used by test/golden.sh and print the
# path of the binary on stdout. Everything else goes to stderr.
#
#   scripts/fping-ref.sh          the pinned release (the "Compatible-with
#                                 release"), from the official tarball
#   scripts/fping-ref.sh dev      the pinned upstream develop commit (the
#                                 "Ported-from commit"), from git
#
# The release tarball ships a generated configure, so the release build
# needs only a C compiler and make, and no root. The dev build runs
# upstream's autogen.sh and therefore also needs autoconf and automake (CI
# installs them; locally the caller treats a failure as "no dev reference").
# Results are cached under .zig-cache/fping-ref-<version>/ (idempotent).
#
# fping.org publishes only a detached PGP signature, no checksum, so the
# SHA256 below was pinned from a download of the official tarball; the dev
# build is pinned by its commit hash.
#
# Usage: scripts/fping-ref.sh [dev]   (prints <cache>/install/sbin/fping)
#   FPING_REF_MAKE="hw run --slots 1 --name fping-ref --" overrides how
#   make is wrapped (default: plain make).

set -eu

VERSION=5.5
SHA256=15c4e32b6c55ff105bafe03e8c91c7ca1b2eda31bf9a7127326bb87887ee18fe
URL="https://fping.org/dist/fping-$VERSION.tar.gz"

# Keep in sync with "Ported-from commit" in CLAUDE.md.
DEV_COMMIT=6e3220e304655c9b826d104d4ed2e08f303ef716
DEV_REPO=https://github.com/schweikert/fping

MODE=${1:-release}
case "$MODE" in
release) ;;
dev) VERSION=dev-$(printf %.12s "$DEV_COMMIT") ;;
*)
    echo "usage: scripts/fping-ref.sh [dev]" >&2
    exit 2
    ;;
esac

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DIR="$REPO_ROOT/.zig-cache/fping-ref-$VERSION"
BIN="$DIR/install/sbin/fping"

if [ -x "$BIN" ]; then
    echo "$BIN"
    exit 0
fi

mkdir -p "$DIR"

if [ "$MODE" = dev ]; then
    for tool in git autoreconf automake; do
        command -v "$tool" >/dev/null || {
            echo "fping-ref: dev reference needs $tool (not installed)" >&2
            exit 1
        }
    done
    rm -rf "$DIR/src"
    echo "==> fetching fping $DEV_COMMIT" >&2
    git init -q "$DIR/src" &&
        git -C "$DIR/src" fetch -q --depth 1 "$DEV_REPO" "$DEV_COMMIT" &&
        git -C "$DIR/src" checkout -q FETCH_HEAD || {
        echo "fping-ref: cannot fetch $DEV_COMMIT" >&2
        exit 1
    }
    echo "==> autogen + configure + make fping $VERSION" >&2
    (
        cd "$DIR/src"
        ./autogen.sh >"$DIR/autogen.log" 2>&1
        ./configure --prefix="$DIR/install" >"$DIR/configure.log" 2>&1
        # shellcheck disable=SC2086
        ${FPING_REF_MAKE:-} make >"$DIR/make.log" 2>&1
        make install >"$DIR/install.log" 2>&1
    ) || {
        echo "fping-ref: build failed, see logs in $DIR" >&2
        exit 1
    }
    echo "$BIN"
    exit 0
fi
TARBALL="$DIR/fping-$VERSION.tar.gz"
if [ ! -f "$TARBALL" ]; then
    echo "==> downloading $URL" >&2
    if command -v curl >/dev/null; then
        curl -fsSL -o "$TARBALL.part" "$URL" >&2
    else
        wget -q -O "$TARBALL.part" "$URL" >&2
    fi
    mv "$TARBALL.part" "$TARBALL"
fi

echo "$SHA256  $TARBALL" | sha256sum -c - >&2 || {
    echo "fping-ref: SHA256 mismatch for $TARBALL" >&2
    rm -f "$TARBALL"
    exit 1
}

rm -rf "$DIR/src"
mkdir -p "$DIR/src"
tar xzf "$TARBALL" -C "$DIR/src" --strip-components=1

echo "==> configure + make fping $VERSION" >&2
(
    cd "$DIR/src"
    ./configure --prefix="$DIR/install" >"$DIR/configure.log" 2>&1
    # shellcheck disable=SC2086
    ${FPING_REF_MAKE:-} make >"$DIR/make.log" 2>&1
    make install >"$DIR/install.log" 2>&1
) || {
    echo "fping-ref: build failed, see logs in $DIR" >&2
    exit 1
}

echo "$BIN"
