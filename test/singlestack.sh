#!/bin/sh
# Single-stack hosts (fping 5.6, upstream 1d5795c): with one address family
# unavailable, fping still opens the other socket, resolves names only in
# that family, and fails with "can't create socket" only when nothing (or
# not the family -4/-6 asks for) could be opened.
#
# A host without IPv4 or IPv6 sockets is simulated with a seccomp filter
# (systemd's RestrictAddressFamilies= in a transient user unit, no root),
# and zfping's output is byte-diffed against a reference fping >= 5.6 after
# masking RTTs and the program name. The targets are loopback only.
#
# Usage: test/singlestack.sh <zfping> <fping>=5.6+>
# Skips (exit 0, one SKIP line) without a user systemd instance, without
# unprivileged ICMP sockets on the host, or with an older reference.

set -u

Z="$1"
F="$2"

ver=$("$F" -v 2>/dev/null | sed -n 's/.*Version \([0-9]*\)\.\([0-9]*\).*/\1 \2/p')
set -- $ver
if [ -z "$ver" ] || [ "$1" -lt 5 ] || { [ "$1" -eq 5 ] && [ "$2" -lt 6 ]; }; then
    echo "SKIP: single-stack tests need a reference fping >= 5.6 (have: ${ver:-unknown})"
    exit 0
fi
if ! systemd-run --user --pipe --quiet true 2>/dev/null; then
    echo "SKIP: single-stack tests need a user systemd instance (systemd-run --user)"
    exit 0
fi
if ! "$Z" -c1 -t 500 127.0.0.1 >/dev/null 2>&1; then
    echo "SKIP: single-stack tests need unprivileged ICMP sockets on the host"
    exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Run "$@" with only the families in $1 (plus AF_UNIX/AF_NETLINK, which the
# resolver needs), masking RTTs, the binary path and the exit code into
# the output.
only() {
    fams="$1"; bin="$2"; shift 2
    # Through a pipe: systemd-run --pipe reopens stdout and stderr, so two
    # redirections to one file would get separate offsets and overwrite
    # each other.
    { systemd-run --user --pipe --quiet \
        -p RestrictAddressFamilies="$fams AF_UNIX AF_NETLINK" \
        "$bin" "$@" 2>&1; echo $? >"$TMP/rc"; } | cat >"$TMP/out"
    rc=$(cat "$TMP/rc")
    sed -e "s#$bin#PROG#g" -e 's/[0-9][0-9]*\.[0-9][0-9]*/N/g' "$TMP/out"
    echo "rc=$rc"
}

fails=0
case_() {
    desc="$1"; fams="$2"; shift 2
    only "$fams" "$F" "$@" >"$TMP/ref"
    only "$fams" "$Z" "$@" >"$TMP/got"
    # zfping adds a hint below fping's "can't create socket" line when the
    # reason is a permission problem; the fping line itself must match.
    sed -i '/^hint: \|^  sudo \|^or grant the binary/d' "$TMP/got"
    if cmp -s "$TMP/ref" "$TMP/got"; then
        echo "ok: $desc"
    else
        echo "FAIL: $desc"
        diff "$TMP/ref" "$TMP/got" | sed 's/^/    /'
        fails=$((fails + 1))
    fi
}

case_ "IPv4-only: dual-stack name, IPv6 literal"  AF_INET   -r0 -t 500 localhost ::1
case_ "IPv6-only: dual-stack name, IPv4 literal"  AF_INET6  -r0 -t 500 localhost 127.0.0.1
case_ "IPv6-only: -4 cannot create a socket"      AF_INET6  -4 localhost
case_ "IPv4-only: -6 cannot create a socket"      AF_INET   -6 localhost
case_ "no ICMP family at all"                     AF_UNIX   localhost
case_ "IPv4-only: -g IPv6 CIDR"                   AF_INET   -g ::1/127
case_ "IPv6-only: -g IPv4 range"                  AF_INET6  -g 127.0.0.1 127.0.0.2
case_ "IPv6-only: --icmp-timestamp"               AF_INET6  --icmp-timestamp 127.0.0.1
case_ "IPv4-only: -S IPv6 source is ignored"      AF_INET   -c1 -S ::1 localhost
case_ "IPv4-only: count mode summary"             AF_INET   -c2 -p 100 -q localhost ::1

if [ "$fails" -ne 0 ]; then
    echo "single-stack: $fails failure(s)"
    exit 1
fi
echo "single-stack: all passed"
