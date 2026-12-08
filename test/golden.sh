#!/bin/sh
# Golden-diff tests: run zfping and a reference fping binary with identical
# arguments inside an isolated user+network namespace and require equal exit
# codes plus byte-identical stdout/stderr after masking run-to-run noise
# (RTT/elapsed decimals, epoch timestamps, argv[0] program names).
#
# Usage: test/golden.sh [path-to-zfping] [path-to-fping]
# Exits 0 with a SKIP message when no reference fping binary is available,
# so the pipeline stays usable on hosts without fping installed.
#
# The reference version is read from `fping -v`. Scenarios in the first
# block exist in fping 5.1 (the oldest reference we test against) and run
# against any reference; the "v5.5" block (options and messages added after
# 5.1) runs only when the reference is >= 5.5 and prints one SKIP line
# otherwise; the "v5.6" block likewise needs >= 5.6. scripts/fping-ref.sh
# builds the pinned release reference (5.6).

set -u

Z="${1:-./zig-out/bin/zfping}"
F="${2:-$(command -v fping || true)}"

if [ -z "$F" ] || [ ! -x "$F" ]; then
    echo "SKIP: no reference fping binary found" >&2
    exit 0
fi

if [ -z "${ZFPING_IN_NS:-}" ]; then
    # A mount namespace too, for the private /etc/hosts below.
    if unshare -Urnm true 2>/dev/null; then
        exec env ZFPING_IN_NS=1 unshare -Urnm "$0" "$Z" "$F"
    elif command -v sudo >/dev/null && sudo -n true 2>/dev/null; then
        exec sudo env ZFPING_IN_NS=1 unshare -nm "$0" "$Z" "$F"
    else
        echo "SKIP: cannot create a network namespace" >&2
        exit 0
    fi
fi

# Reference version as "major minor" ("fping: Version 5.5" -> "5 5"; a
# trailing "-dev"/"-rcN" is ignored). ref_ge <major> <minor> tests >=.
ref_ver=$("$F" -v 2>&1 | sed -n 's/.*Version \([0-9]*\)\.\([0-9]*\).*/\1 \2/p' | head -n 1)
ref_major=${ref_ver% *}; ref_minor=${ref_ver#* }
ref_ge() { [ -n "$ref_ver" ] && { [ "$ref_major" -gt "$1" ] || { [ "$ref_major" -eq "$1" ] && [ "$ref_minor" -ge "$2" ]; }; }; }
echo "reference: $("$F" -v 2>&1 | head -n 1)"

ip link set lo up
ip route add 192.0.2.0/24 dev lo   # silent (blackhole-like) test subnet

TMP=$(mktemp -d)
ROUTER_PID=
trap 'rm -rf "$TMP"; [ -z "$ROUTER_PID" ] || kill "$ROUTER_PID" 2>/dev/null' EXIT

# A "router" in a nested network namespace, behind a veth pair, whose
# unreachable/prohibit routes make the kernel answer our probes with real
# ICMP errors (the only way to see fping's "... from <router> for ICMP Echo
# sent to <host>" warnings; the kernel's ICMP error rate limits are off so
# repeated scenarios keep getting answers). Left unset (and the scenarios skipped) when the
# environment cannot create it.
have_router=0
unshare -n sleep 600 &
ROUTER_PID=$!
sleep 0.3
if ip link add vethA type veth peer name vethB 2>/dev/null &&
    ip link set vethB netns "$ROUTER_PID" 2>/dev/null &&
    ip addr add 10.77.0.1/24 dev vethA &&
    ip -6 addr add fd77::1/64 dev vethA nodad &&
    ip link set vethA up &&
    nsenter -t "$ROUTER_PID" -n sh -c '
        ip link set lo up &&
        ip addr add 10.77.0.2/24 dev vethB &&
        ip -6 addr add fd77::2/64 dev vethB nodad &&
        ip link set vethB up &&
        sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 net.ipv4.icmp_ratelimit=0 net.ipv6.icmp.ratelimit=0 &&
        ip route add unreachable 10.88.0.0/24 &&
        ip route add prohibit 10.89.0.0/24 &&
        ip -6 route add unreachable fd88::/64 &&
        ip route add 10.90.0.0/24 dev vethB &&
        ip -6 route add fd90::/64 dev vethB' 2>/dev/null &&
    ip route add 10.88.0.0/24 via 10.77.0.2 &&
    ip route add 10.89.0.0/24 via 10.77.0.2 &&
    ip -6 route add fd88::/64 via fd77::2 &&
    ip route add 10.90.0.0/24 via 10.77.0.2 &&
    ip -6 route add fd90::/64 via fd77::2; then
    have_router=1
fi

# Mask what legitimately differs between runs/binaries:
#  - both argv[0]s (and any literal "zfping") become PROG
#  - fping <= 5.1 netdata chart titles carry " for host X"; the pinned
#    upstream (and this port) dropped it — map the old form onto the new
#  - --timestamp-format values ([ISO]/[RFC3339]/[CTIME] keep the format shape)
#    and ICMP Timestamp reply fields (ms since midnight UTC) become fixed tokens
#  - standalone decimals (RTTs, averages, epoch timestamps) become <N>;
#    the guards keep dotted-quad IPv4 addresses intact, and the :a/ta loop
#    re-scans so adjacent values like "0.1/0.2/0.3" are all masked
normalize() {
    sed -e "s|$F|PROG|g" -e "s|$Z|PROG|g" -e 's/zfping/PROG/g' \
        -e "s/'FPing \(Packets\|Quality\|Latency\) for host [^']*'/'FPing \1'/" \
        -e 's/\[[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9:]\{8\}[-+][0-9]\{4\}\]/[ISO]/' \
        -e 's/\[[0-9]\{4\}-[0-9][0-9]-[0-9][0-9] [0-9:]\{8\}\]/[RFC3339]/' \
        -e 's/\[[A-Z][a-z]\{2\} [A-Z][a-z]\{2\} [ 0-9][0-9] [0-9:]\{8\} [0-9]\{4\}\]/[CTIME]/' \
        -e 's/\(Originate\|Receive\|Transmit\|Localreceive\)=[0-9]*/\1=<T>/g' \
        -e ':a' \
        -e 's/\(^\|[^0-9.]\)[0-9]\{1,\}\.[0-9]\{1,\}\([^0-9.]\|$\)/\1<N>\2/' \
        -e 'ta'
}

# Loop-mode runs are killed after a fixed window, so probe/report counters
# and wall-clock [HH:MM:SS] headers depend on run phase — mask all integers
# on top of normalize(); the diff then validates line structure and field
# formats rather than exact counts.
normalize_loop() {
    normalize | sed -e 's/\[[0-9:]\{8\}\]/[TS]/g' -e 's/[0-9]\{1,\}/<I>/g'
}

fails=0

# golden <desc> <mode> <args...>
#   mode "full": compare exit code + normalized stdout + stderr
#   mode "rc":   compare exit code only (output known to differ, e.g. the
#                usage dump of newer options not present in fping 5.1)
golden() {
    desc="$1"; mode="$2"; shift 2
    "$F" "$@" >"$TMP/f.out" 2>"$TMP/f.err"; frc=$?
    "$Z" "$@" >"$TMP/z.out" 2>"$TMP/z.err"; zrc=$?

    if [ "$frc" != "$zrc" ]; then
        echo "FAIL: $desc: exit $zrc != $frc"
        fails=$((fails+1))
        return
    fi
    if [ "$mode" = full ]; then
        for s in out err; do
            normalize <"$TMP/f.$s" >"$TMP/f.$s.n"
            normalize <"$TMP/z.$s" >"$TMP/z.$s.n"
            if ! diff -u --label "fping.std$s" --label "zfping.std$s" \
                    "$TMP/f.$s.n" "$TMP/z.$s.n" >"$TMP/diff"; then
                echo "FAIL: $desc: std$s differs"
                sed 's/^/    /' "$TMP/diff"
                fails=$((fails+1))
                return
            fi
        done
    fi
    echo "ok: $desc"
}

# golden_loop <desc> <window-seconds> <args...>
# Loop modes never exit on their own: run each binary for a fixed window,
# stop it with SIGINT (like an interactive ^C) and compare the masked
# output. Probe spacing (-p) leaves >=0.3 s between any probe/report and
# the kill moment, so both binaries emit the same number of lines.
golden_loop() {
    desc="$1"; window="$2"; shift 2
    timeout -s INT "$window" "$F" "$@" >"$TMP/f.out" 2>"$TMP/f.err"; frc=$?
    timeout -s INT "$window" "$Z" "$@" >"$TMP/z.out" 2>"$TMP/z.err"; zrc=$?

    if [ "$frc" != "$zrc" ]; then
        echo "FAIL: $desc: exit $zrc != $frc"
        fails=$((fails+1))
        return
    fi
    for s in out err; do
        normalize_loop <"$TMP/f.$s" >"$TMP/f.$s.n"
        normalize_loop <"$TMP/z.$s" >"$TMP/z.$s.n"
        if ! diff -u --label "fping.std$s" --label "zfping.std$s" \
                "$TMP/f.$s.n" "$TMP/z.$s.n" >"$TMP/diff"; then
            echo "FAIL: $desc: std$s differs"
            sed 's/^/    /' "$TMP/diff"
            fails=$((fails+1))
            return
        fi
    done
    echo "ok: $desc"
}

printf '127.0.0.1\n::1\n' >"$TMP/targets"

# The host's /etc/hosts plus fixed test names, bind-mounted over it in this
# mount namespace: glibc's files source (which fping reads first) has rules
# of its own for an IPv4-only lookup, an IPv6 line and alias spelling.
have_hosts=0
{ cat /etc/hosts 2>/dev/null; cat <<'HOSTS'
127.0.0.1 zf-both
::1 zf-both zf-v6only
::ffff:127.0.0.3 zf-mapped
127.0.0.4 zf_under Zf-Alias
HOSTS
} >"$TMP/hosts"
if mount --bind "$TMP/hosts" /etc/hosts 2>/dev/null; then have_hosts=1; fi

golden "alive v4+v6"            full -t 200 127.0.0.1 ::1
golden "unreachable"            full -r 0 -t 100 192.0.2.9
golden "mixed alive/unreach"    full -r 0 -t 100 127.0.0.1 192.0.2.9
golden "show alive only"        full -a -r 0 -t 100 127.0.0.1 192.0.2.9
golden "show unreach only"      full -u -r 0 -t 100 127.0.0.1 192.0.2.9
golden "elapsed"                full -e 127.0.0.1
golden "count mode"             full -c 2 -p 40 127.0.0.1
golden "count quiet"            full -q -c 2 -p 40 127.0.0.1
golden "vcount table"           full -C 2 -p 40 127.0.0.1
golden "outage"                 full -o -c 2 -p 40 127.0.0.1
golden "final stats"            full -s -c 1 127.0.0.1
golden "name lookup -n"         full -n -t 200 127.0.0.1
golden "forced rdns -d"         full -d -t 200 127.0.0.1
golden "addr+name -A -n"        full -A -n -t 200 127.0.0.1
golden "hostname by addr -A"    full -A -t 200 localhost
golden "all addrs -m"           full -m -t 200 localhost
golden "timestamp -D"           full -D -c 1 127.0.0.1
golden "payload size -b"        full -b 120 -c 1 127.0.0.1
golden "generate range"         full -g 192.0.2.1 192.0.2.3 -r 0 -t 100 -u
golden "generate CIDR"          full -g 192.0.2.0/30 -r 0 -t 100 -u
golden "IPv4-tail targets -A"   full -A -r 0 -t 100 -u ::192.0.2.1 2001:db8::1.2.3.4
golden "reachable met -x"       full -x 1 -r 0 -t 100 127.0.0.1 192.0.2.9
golden "reachable unmet -x"     full -x 2 -r 0 -t 100 127.0.0.1 192.0.2.9
golden "unknown host"           full -t 100 nonexistent.invalid.zzz
golden "unknown option"         full --bogus
golden "flag given a value"     full --quiet=1 127.0.0.1
golden "missing option value"   full -c
golden "-4 -6 conflict"         full -4 -6 127.0.0.1
golden "targets from file"      full -t 200 -f "$TMP/targets"
golden "ttl+tos"                full -H 64 -O 0 -t 200 127.0.0.1
golden "random payload"         full -R -t 200 127.0.0.1
golden "source address"         full -S 127.0.0.1 -t 200 127.0.0.1
golden "backoff too large"      full -B 6 127.0.0.1
golden "backoff too small"      full -B 0.5 127.0.0.1
golden "ttl out of range"       full -H 300 127.0.0.1
golden "only one of a, u"       full -a -u 127.0.0.1
# -g argument errors: fping's own message (CIDR form with its comma), not
# a usage dump.
golden "-g CIDR bad address"    full -g foo/24
golden "-g range bad address"   full -g foo bar
golden "-g v4 mask range"       full -g 127.0.0.0/40
golden "-g scope on IPv4"       full -g 127.0.0.1%lo/32
golden "-g unknown scope"       full -g fe80::1%no-such-if/127
golden "-g mask with +"         full -g 127.0.0.0/+31 -r 0 -t 100
golden "-4 IPv6 literal"        full -4 -t 100 ::1
golden "-6 IPv4 literal"        full -6 -t 100 127.0.0.1
# Numeric targets are parsed by getaddrinfo, which takes every inet_aton
# form (shorthand, hex, octal, one number); -g too; -S uses inet_pton.
golden "inet_aton forms -A"     full -A -t 200 127.1 0x7f.0.0.1 0177.0.0.1 2130706433
golden "inet_aton names kept"   full -t 200 127.1 0x7f.1
golden "octal is not decimal"   full -A -r 0 -t 100 -u 010.0.0.1
golden "-6 inet_aton form"      full -6 -t 100 127.1
golden "-g inet_aton CIDR"      full -A -g 0x7f.0.0.0/30 -t 200
golden "-g inet_aton range"     full -g 127.1 0177.0.0.3 -t 200
golden "-g bad octal"           full -g 08.0.0.0/30
golden "-S inet_aton refused"   full -S 127.1 -c 1 127.0.0.1
# Usage dumps list each port's own option set, so compare exit codes only.
golden "invalid option value"   rc   -c x
golden "-g mask not a number"   rc   -g 127.0.0.0/x
golden "generate without args"  rc   -g
golden "ttl zero"               rc   -H 0 127.0.0.1

# /etc/hosts as glibc reads it: an IPv4-only lookup maps ::1 (and
# v4-mapped) lines to IPv4, all matching lines count, names match
# case-insensitively and need not be valid DNS host names.
if [ "$have_hosts" = 1 ]; then
    golden "hosts -4 maps ::1"      full -4 -A -t 200 zf-v6only
    golden "hosts -4 -m both lines" full -4 -m -A -t 200 zf-both
    golden "hosts -m both families" full -m -A -t 200 zf-both
    golden "hosts -6 -m"            full -6 -m -A -t 200 zf-both
    golden "hosts -4 v4-mapped"     full -4 -A -t 200 zf-mapped
    golden "hosts alias spelling"   full -A -t 200 zf_under zf-alias ZF-BOTH
else
    echo "SKIP: /etc/hosts scenarios (cannot bind-mount a private /etc/hosts)"
fi

# Names through DNS, as glibc resolves them: a scripted nameserver
# (test/dnsstub.py) on 127.0.0.1 behind a private resolv.conf and
# nsswitch.conf ("files dns"). The messages for a name without an address
# depend on the answer, the search list and the family: -4 goes through
# gethostbyname2_r, -6 and AF_UNSPEC through gethostbyname3_r/4_r.
have_dns=0
if [ "$have_hosts" = 1 ] && command -v python3 >/dev/null; then
    cat >"$TMP/zone" <<'ZONE'
dual.zf.test A 127.0.0.5
dual.zf.test AAAA ::1
v4.zf.test A 127.0.0.6
v4.zf.test AAAA nodata
_srv.zf.test A 127.0.0.7
alias.zf.test ANY cname:127.0.0.8
short.lan A 127.0.0.9
short.lan AAAA nodata
nd.zf.test ANY nodata
cc.zf.test ANY cname
sf.zf.test ANY servfail
rf.zf.test ANY refused
si.zf.test ANY silent
nd6.zf.test A nodata
nd6.zf.test AAAA cname
cn4.zf.test A cname
cn4.zf.test AAAA nodata
sfx.zf.test ANY servfail
sfx.zf.test.lan ANY nodata
ndx.zf.test ANY nodata
ndx.zf.test.lan ANY servfail
sh1.lan ANY servfail
sh2.lan ANY silent
sh2 ANY nodata
sh3.lan ANY nodata
sh4.lan ANY cname
sh5.lan ANY refused
sh5 ANY nodata
sh6 ANY servfail
ZONE
    printf 'nameserver 127.0.0.1\nsearch lan\noptions timeout:1 attempts:1\n' >"$TMP/resolv.conf"
    printf 'passwd: files\ngroup: files\nhosts: files dns\n' >"$TMP/nsswitch.conf"
    python3 -I "$(dirname "$0")/dnsstub.py" 127.0.0.1 "$TMP/zone" >"$TMP/dnsstub.log" 2>&1 &
    DNS_PID=$!
    trap 'rm -rf "$TMP"; [ -z "$ROUTER_PID" ] || kill "$ROUTER_PID" 2>/dev/null; kill "$DNS_PID" 2>/dev/null' EXIT
    for _ in 1 2 3 4 5 6 7 8 9 10; do grep -q ready "$TMP/dnsstub.log" 2>/dev/null && break; sleep 0.2; done
    if grep -q ready "$TMP/dnsstub.log" &&
        mount --bind "$TMP/resolv.conf" /etc/resolv.conf 2>/dev/null &&
        mount --bind "$TMP/nsswitch.conf" /etc/nsswitch.conf 2>/dev/null; then
        have_dns=1
    fi
fi
if [ "$have_dns" = 1 ]; then
    golden "dns A+AAAA -m"          full -m -A -t 200 dual.zf.test
    golden "dns -6 A only"          full -6 -t 100 v4.zf.test
    golden "dns underscore name"    full -A -t 200 _srv.zf.test
    golden "dns CNAME followed"     full -A -t 200 alias.zf.test
    golden "dns search domain"      full -A -t 200 short
    for n in nd cc sf rf si nd6 cn4 sfx ndx nx; do
        for fam in "" -4 -6; do
            golden "dns $fam $n.zf.test" full -t 100 $fam "$n.zf.test"
        done
    done
    for n in sh1 sh2 sh3 sh4 sh5 sh6; do
        for fam in "" -4 -6; do
            golden "dns $fam $n (search)" full -t 100 $fam "$n"
        done
    done
else
    echo "SKIP: DNS scenarios (need python3 and a private resolv.conf)"
fi

# A send the kernel refuses: fping's warning in the default mode only.
golden "send error"             full -r 1 -t 100 2001:db8::1 192.0.2.250
golden "send error -s"          full -s -r 1 -t 100 2001:db8::1
golden "send error -c"          full -c 2 -p 50 -t 100 2001:db8::1

# ICMP errors from the router, printed to stderr by print_warning (so -q
# silences them). Router routes: host unreachable, administratively
# prohibited, ICMPv6 no route; -H 1 towards the forwarding routes makes the
# router answer time exceeded.
# The kernel rate-limits "unreachable"/"prohibit" route errors (ip_error(),
# 5 per second burst, not tunable from a namespace): only the first scenario
# uses the v4 routes (2 errors per binary), the rest stay at 1 or none.
if [ "$have_router" = 1 ]; then
    golden "icmp errors v4"         full -r 0 -t 300 10.88.0.5 10.89.0.5
    golden "icmp errors -q"         full -q -r 0 -t 300 10.88.0.5
    golden "icmp time exceeded v4"  full -H 1 -r 0 -t 300 10.90.0.5
    golden "icmp time exceeded -c"  full -H 1 -c 2 -p 100 -t 300 10.90.0.5
else
    echo "SKIP: icmp error scenarios (cannot create the router namespace)"
fi

golden_loop "loop per-recv -l"        2.5 -l -p 700 127.0.0.1
golden_loop "loop interval report -Q" 2.5 -l -p 700 -Q 1 127.0.0.1
golden_loop "netdata -N"              2.5 -N -l -p 700 -Q 1 127.0.0.1

# ---- v5.5 scenarios: options and messages newer than fping 5.1 -------------
if ref_ge 5 5; then
    # Option validation. The usage dump differs between ports (each lists its
    # own option set), so out-of-range values that end in usage(1) compare
    # exit codes only.
    golden "v5.5 -b above max"      full -b 65508 127.0.0.1
    golden "v5.5 -b at max"         full -b 65507 -c 1 127.0.0.1
    golden "v5.5 -O above 255"      rc   -O 256 127.0.0.1
    golden "v5.5 -O negative"       rc   -O -1 127.0.0.1
    golden "v5.5 -H above 255"      full -H 256 127.0.0.1
    golden "v5.5 -H zero"           rc   -H 0 127.0.0.1
    golden "v5.5 -B above max"      full -B 6 127.0.0.1
    # IPv6 -g arrived in fping 5.5; generated names are printed in glibc
    # inet_ntop form (NAT64 tail as hex words, not dotted).
    golden "v5.5 -g NAT64 CIDR"     full -g 64:ff9b::192.0.2.0/126 -r 0 -t 100 -u
    golden "v5.5 -a with -u"        full -a -u 127.0.0.1
    golden "v5.5 -k bad mark"       rc   -k abc 127.0.0.1
    golden "v5.5 -k fwmark"         full -k 5 -c 1 127.0.0.1
    # The userns maps us to uid 0, so fping's "non-root may not use -p/-i
    # below the minimum" check cannot trigger here (a nested non-root userns
    # cannot open ICMP sockets); this only checks that root may go lower.
    # (-p 0 as root was accepted up to 5.5; 5.6 rejects it — see the v5.6
    # block. zfping follows 5.6, so the 5.5 scenario is gone.)
    golden "v5.5 -i 0 as root"      full -i 0 -c 1 127.0.0.1
    # -g beyond MAX_GENERATE: "<prog>: -g parameter generates too many
    # addresses", exit 1 (not a usage dump).
    golden "v5.5 -g too many v4"    full -g 10.0.0.0/14
    golden "v5.5 -g too many range" full -g 10.0.0.1 10.9.0.1
    golden "v5.5 -g too many v6"    full -g 2001:db8:: 2001:db9::
    # ICMPv6 error warnings (fping >= 5.2).
    if [ "$have_router" = 1 ]; then
        golden "v5.5 icmp6 unreachable" full -r 0 -t 300 fd88::5
        golden "v5.5 icmp6 -q"          full -q -r 0 -t 300 fd88::5
        golden "v5.5 icmp6 -c"          full -c 2 -p 100 -t 300 fd88::5
        golden "v5.5 icmp6 time exceeded" full -H 1 -r 0 -t 300 fd90::5
    fi
    # -i/-t nan: fping accepts it (strtod, C undefined behaviour downstream),
    # zfping rejects it by design — deliberately not compared.

    # New output options.
    golden "v5.5 --print-ttl"       full --print-ttl -c 1 127.0.0.1
    golden "v5.5 --print-tos"       full --print-tos -c 1 127.0.0.1
    golden "v5.5 ttl+tos"           full --print-ttl --print-tos -c 2 -p 40 127.0.0.1
    golden "v5.5 --icmp-timestamp"  full --icmp-timestamp -c 1 127.0.0.1
    golden "v5.5 icmp-ts + -b"      rc   --icmp-timestamp -b 100 127.0.0.1
    golden "v5.5 --check-source"    full --check-source -c 1 127.0.0.1
    golden "v5.5 --seqmap-timeout"  full --seqmap-timeout=5000 -c 1 127.0.0.1
    golden "v5.5 ts iso"            full -D --timestamp-format=iso -c 1 127.0.0.1
    golden "v5.5 ts rfc3339"        full -D --timestamp-format=rfc3339 -c 1 127.0.0.1
    golden "v5.5 ts ctime"          full -D --timestamp-format=ctime -c 1 127.0.0.1
    golden "v5.5 ts format w/o -D"  full --timestamp-format=iso -c 1 127.0.0.1
    golden "v5.5 ts format bad"     rc   -D --timestamp-format=bad 127.0.0.1

    # -X / --fast-reachable.
    golden "v5.5 -X met"            full -X 1 -r 0 -t 100 127.0.0.1 192.0.2.9
    golden "v5.5 -X unmet"          full -X 2 -r 0 -t 100 127.0.0.1 192.0.2.9
    golden "v5.5 -X with -x"        full -X 1 -x 2 127.0.0.1
    golden "v5.5 -X zero"           rc   -X 0 127.0.0.1

    # JSON output.
    golden "v5.5 -J -c"             full -J -c 2 -p 40 127.0.0.1
    golden "v5.5 -J -C"             full -J -C 2 -p 40 127.0.0.1
    golden "v5.5 -J -q -c"          full -J -q -c 1 127.0.0.1
    golden "v5.5 -J -C -q"          full -J -C 1 -q 127.0.0.1
    golden "v5.5 -J -s"             full -J -s -c 1 127.0.0.1
    golden "v5.5 -J loss"           full -J -c 1 -r 0 -t 100 127.0.0.1 192.0.2.9
    golden "v5.5 -J -n"             full -J -c 1 -n 127.0.0.1
    golden "v5.5 -J -A -d"          full -J -c 1 -A -d 127.0.0.1
    golden "v5.5 -J ttl"            full -J -c 1 --print-ttl 127.0.0.1
    golden "v5.5 -J -D"             full -J -c 1 -D 127.0.0.1
    golden "v5.5 -J without count"  full -J 127.0.0.1
    golden_loop "v5.5 -J loop"             2.5 -J -l -p 700 127.0.0.1
    golden_loop "v5.5 -Q cumulative"       2.5 -l -p 700 -Q 1,cumulative 127.0.0.1
    # Unresolvable target under -J: also a {"warning": ...} line on stdout.
    golden "v5.5 -J unknown host"   full -J -c 1 -t 100 nonexistent.invalid.zzz 127.0.0.1
else
    echo "SKIP: v5.5 scenarios (reference is ${ref_ver:-unknown}, need >= 5 5)"
fi

# ---- v5.6 scenarios: behaviour changed or added in fping 5.6 ---------------
# Ported from 5.6-rc1 ahead of the release; the 5.6 release tarball is the
# reference since 2026-12-08.
if ref_ge 5 6; then
    # 3c88c13: -p below 0.001 ms is rejected for root too; strict numbers.
    golden "v5.6 -p 0 as root"      full -p 0 -c 1 127.0.0.1
    golden "v5.6 -p 0.0009"         full -p 0.0009 -c 1 127.0.0.1
    golden "v5.6 -p 0.001"          full -p 0.001 -t 200 -c 1 127.0.0.1
    golden "v5.6 -i minus zero"     rc   -i -0 -c 1 127.0.0.1
    golden "v5.6 -t nan"            rc   -t nan -c 1 127.0.0.1
    golden "v5.6 -B inf"            rc   -B inf 127.0.0.1
    golden "v5.6 -c above INT_MAX"  rc   -c 2147483648 127.0.0.1
    # ce9e1a9: -J cannot be combined with -N, -x or -X.
    golden "v5.6 -J with -N"        full -J -N -c 1 127.0.0.1
    golden "v5.6 -J with -x"        full -J -x 1 -c 1 127.0.0.1
    golden "v5.6 -J with -X"        full -J -X 1 -c 1 127.0.0.1
    # 8b2dafb: -g with end < start generates nothing (silent exit 1); small
    # IPv6 ranges may cross a 64-bit boundary.
    golden "v5.6 -g end < start"    full -g 10.0.0.5 10.0.0.1
    golden "v5.6 -g v6 end < start" full -g 2001:db8::5 2001:db8::1
    golden "v5.6 -g v6 cross 64"    full -g 2001:db8:0:0:ffff:ffff:ffff:fffe 2001:db8:0:1::1 -r 0 -t 100 -u
    # 344fcdc: the outage keeps the sub-ms part of -p (3 x 1.5 ms = 4 ms).
    golden "v5.6 -o fractional -p"  full -o -c 3 -p 1.5 -t 50 192.0.2.9
    # 40f852a/847bbe0: --frag (IP_PMTUDISC_DONT), exclusive with -M.
    golden "v5.6 --frag"            full --frag -c 1 127.0.0.1
    golden "v5.6 -M with --frag"    full -M --frag -c 1 127.0.0.1
    golden "v5.6 --frag with -M"    full --frag -M -c 1 127.0.0.1
    # --print-reply-dst (292d56f..8163e28): the reply's destination address.
    golden "v5.6 --print-reply-dst"  full --print-reply-dst -c 1 127.0.0.1 ::1
    golden "v5.6 reply-dst -J ttl"   full -J --print-reply-dst --print-ttl -c 1 127.0.0.1 ::1
    golden "v5.6 reply-dst -a"       full --print-reply-dst -a 127.0.0.1
    golden "v5.6 reply-dst timeout"  full --print-reply-dst -c 1 -t 100 192.0.2.9
    # -g messages that changed after 5.1 (IPv6 -g, scope checks, family
    # hints): range ends of two families, IPv6 mask range, scope position
    # and mismatch, -4/-6 with -g.
    golden "v5.6 -g mixed families" full -g ::1 127.0.0.1
    golden "v5.6 -g v6 mask range"  full -g ::/64
    golden "v5.6 -g scope after /"  full -g fe80::1/127%lo
    golden "v5.6 -g scope mismatch" full -g fe80::1%lo fe80::2
    golden "v5.6 -4 -g IPv6"        full -4 -g ::1/127
    golden "v5.6 -6 -g IPv4 range"  full -6 -g 127.0.0.1 127.0.0.2
    # c2b0542: JSON strings are escaped.
    golden "v5.6 -J escaped name"   full -J -c 1 -t 100 'bad"name.invalid' 127.0.0.1
else
    echo "SKIP: v5.6 scenarios (reference is ${ref_ver:-unknown}, need >= 5 6)"
fi

if [ "$fails" != 0 ]; then
    echo "$fails golden test(s) failed"
    exit 1
fi
echo "all golden tests passed"
