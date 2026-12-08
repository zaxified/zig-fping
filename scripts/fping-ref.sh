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
# While the develop pin is the release commit itself (right after a release
# review), `dev` returns the release reference instead of building the same
# sources a second time; scripts/test.sh then skips the duplicate run.
#
# Usage: scripts/fping-ref.sh [dev]   (prints <cache>/install/sbin/fping)
#   FPING_REF_MAKE="hw run --slots 1 --name fping-ref --" overrides how
#   make is wrapped (default: plain make).

set -eu

VERSION=5.6
SHA256=fb5a15e1ad5ce8f287383d985ba18818c83d2460c7a5df4f65b2362300035d93
# The upstream commit the v$VERSION tag points at.
RELEASE_COMMIT=5c36bb2641781c79052b63405e8f8e8ba9ed09ae
URL="https://fping.org/dist/fping-$VERSION.tar.gz"

# Keep in sync with "Ported-from commit" in CLAUDE.md.
DEV_COMMIT=5c36bb2641781c79052b63405e8f8e8ba9ed09ae
DEV_REPO=https://github.com/schweikert/fping

MODE=${1:-release}
case "$MODE" in
release) ;;
dev)
    if [ "$DEV_COMMIT" = "$RELEASE_COMMIT" ]; then
        echo "fping-ref: develop pin is the v$VERSION release commit" >&2
        MODE=release
    else
        VERSION=dev-$(printf %.12s "$DEV_COMMIT")
    fi
    ;;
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
