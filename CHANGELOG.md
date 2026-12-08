# Changelog

## 0.3.0 — fping 5.6 (2026-12-08)

### fping 5.6

zfping is compatible with fping 5.6 (released 2026-12-08; the
"Compatible-with release" moves from v5.5). Its CLI/output changes were
ported from 5.6-rc1 ahead of the release, as the rc froze their names; the
release changes no source since the reviewed `6e3220e`, and `--frag`,
`--print-reply-dst`, `--oiface` and the JSON `replyDst` key reached it
unrenamed. The golden reference is now the 5.6 release tarball
(`scripts/fping-ref.sh`, SHA256 equal to the GitHub release asset, PGP
signature checked), and the golden suite gains a v5.6 block.

Behaviour fixes ported from upstream:

- The global interval (`-i`) no longer holds back the very first packet
  (`dd892bc`): the engine used to treat "nothing sent yet" as "sent at
  monotonic time 0", which delays the start when the clock is below `-i`.
- In `-c`/`-l` mode a target's second probe is scheduled `-p` after its
  first one was actually sent, not after its nominal start (`fa5f052`); with
  many targets and `-i` the first two probes of late targets were closer
  together than `-p`. Later probes keep the nominal cadence.
- Loss percentages are computed in 64 bits (no overflow beyond ~42.9M
  probes per target), and `-o` outage keeps the sub-millisecond part of
  `-p` (`-p 1.5`, 3 lost: 4 ms, was 3 ms) (`344fcdc`).
- `-q`/`-Q` no longer print `duplicate for [N]` lines (`3f73653`).
- ICMP errors quoting a non-ICMP datagram are ignored (`8320a6e`).
- Numeric options are parsed strictly (`3c88c13`): `-t`, `-i`, `-p`, `-B`
  and `--seqmap-timeout` reject `-0`, NaN, Inf and values above their cap
  with the usage text; `-c`/`-C` above 2147483647 are usage errors; `-p`
  below 0.001 ms is rejected for root too (`-p 0` as root used to be
  accepted).
- `-g` with an end below its start, and any other empty target list (an
  empty or comment-only `-f` file or stdin), exits 1 silently instead of
  printing the usage text; small IPv6 `-g` ranges may cross a 64-bit
  boundary (`8b2dafb`).
- JSON string values are escaped (`c2b0542`), and under `-J` an
  unresolvable target also prints fping's `{"warning": {...}}` line on
  stdout. The latter has existed since fping 5.5 and was missing; so was
  the flush of its stderr counterpart under `-J`.

- Single-stack hosts (`1d5795c`): the CLI opens the IPv4 and IPv6 sockets
  before it reads any target, as fping does, and when only one family can
  be opened it resolves names in that family alone. A dual-stack name such
  as `localhost` on a host without IPv6 sockets used to resolve to `::1`
  and abort the whole run (`run failed: AddressFamilyUnsupported`); it now
  pings `127.0.0.1`, and an address of the missing family gets fping's
  per-target `Address family for hostname not supported`. With no socket
  at all, or none of the family `-4`/`-6`/`--icmp-timestamp` ask for, zfping
  exits 4 with fping's `can't create socket (must run as root?)` (followed
  by the `ping_group_range`/`setcap` hint when the cause is a permission
  problem). A `-S` bind failure is still reported after the targets are
  resolved, where fping binds. `test/singlestack.sh` diffs these cases
  against the reference fping with one family blocked by seccomp
  (`systemd-run --user -p RestrictAddressFamilies=`). Library:
  `Pinger.openSocket(family)` opens a socket ahead of `prepare()`, which
  closes it again if no target needs that family (`6e7c2a0`).

- Duplicate replies are reported for fping's whole sequence-map window,
  `--seqmap-timeout` (default 10 s from the send), which zfping accepted
  but ignored (listed as a known divergence since 0.1.0, on the wrong
  assumption that it had no visible effect): it forgot an answered probe at the next timeout check, so
  later copies of its reply went unreported (on a link duplicating every
  packet, fping printed three `duplicate for [0]` lines per target, zfping
  usually none). Within the window an ICMP error is also attributed after
  its probe timed out, a late reply to a timed-out probe is discarded, and
  in the default mode a late reply to an earlier retry of an answered
  target marks that retry, so its own copies are duplicates — all as in
  fping. A reply later than `--seqmap-timeout` is not matched at all.
  Where fping exits with `not enough sequence numbers available` (more
  than 65535 probes within one window), zfping reuses the oldest resolved
  sequence numbers instead. Library: `Config.seqmap_timeout_ns`;
  `SeqMap` keeps resolved slots (`timed_out`, `lookup`). The functional
  suite checks the duplicate count under netem `duplicate`, and CI loads
  `sch_netem` so its netem scenarios run there too.
- `-g` no longer leaks the name it just formatted when the list cannot
  grow (out of memory).

- A SIGQUIT snapshot appears as soon as the signal arrives, not with the
  next probe outcome (up to `-p`/`-t` later), and under `-Q` it no longer
  resets the interval counters (`24bf78f`). `-Q` reports are now printed
  on schedule even while no probe resolves: the CLI drives the engine with
  its own fping-style loop (`Pinger.prepare`/`step`/`pollFds`) instead of
  `Pinger.run()`.

New in fping 5.6:

- `--frag`: allow fragmentation (`IP_PMTUDISC_DONT`/`IPV6_PMTUDISC_DONT`),
  the opposite of `-M`; both together are an error (`40f852a`, `847bbe0`).
  Library (breaking): `socket.Options.dont_fragment` and
  `Config.dont_fragment` become `pmtu: Socket.Pmtu` (`.default`,
  `.dont_fragment`, `.fragment`).
- `-J` cannot be combined with `-N`, `-x` or `-X` (`ce9e1a9`).
- `--print-reply-dst`: the destination address a reply arrived with,
  printed as ` (Reply-DST <addr>)` before TOS/TTL, or `"replyDst"` in JSON
  (`292d56f`, `acb6579`, `8163e28`). zfping reads it from `IP_PKTINFO` /
  `IPV6_RECVPKTINFO`, so it is known on unprivileged IPv4 ping sockets too,
  where fping prints `unknown` (fping takes it from the IP header, which
  only a raw socket sees). Library: `Config.recv_dst`, `ReplyInfo.dst`,
  `socket.Options.recv_dst`, `RecvInfo.dst`.

Also fixed, found while porting `1d5795c` (fping behaves the same since
before 5.1, unless noted):

- `-g` argument errors print fping's message and exit 1 instead of the
  usage text: `can't parse address <a>: Name or service not known` (also
  for a scope on an IPv4 address or a scope naming no interface — fping
  resolves it while parsing), `netmask must be between 1 and 32 (is: N)` /
  `65 and 128`, `address scope must precede prefix length`, `different
  scopes for start and end addresses`, and for a range end of the other
  family, or an address outside `-4`/`-6`, `Address family for hostname
  not supported`. The CIDR form keeps upstream's `<prog>, can't parse
  address` (comma). The prefix length is parsed like fping's
  `strtoul_strict` (`/+24` and leading blanks accepted, anything else is
  the usage text). `-g` now honours `-4`/`-6`.
- A numeric target of the family `-4`/`-6` excludes prints `Address family
  for hostname not supported`, not `Name or service not known`.

Two former divergences closed, both glibc behaviour that fping shows
(found while comparing single-stack hosts):

- Numeric targets and `-g` addresses take every form glibc's getaddrinfo
  does (`inet_aton`): `127.1`, `0x7f.0.0.1`, octal `0177.0.0.1` (so
  `010.0.0.1` is 8.0.0.1, as in fping), one 32-bit number `2130706433`.
  zfping refused them as unknown names. `-S` stays a strict dotted quad
  (`inet_pton`), as in fping. Checked against glibc on 168 000 generated
  strings. Library: `Addr.parseNumericHost`, `netutil.inetAtonExact`,
  `netutil.inetPton4`.
- `/etc/hosts` is read the way glibc's files source reads it: an
  IPv4-only lookup (`-4`, or a host without IPv6 sockets) maps a `::1`
  line to 127.0.0.1 and a `::ffff:a.b.c.d` line to a.b.c.d, so
  `-4 ip6-localhost` is alive and `-4 -m localhost` pings 127.0.0.1 twice,
  as in fping (zfping said `Name or service not known` / pinged once).
  Every matching line counts, names match case-insensitively and need not
  be valid DNS names (`zf_under`), and lines whose address glibc cannot
  parse (`127.1`, a scoped IPv6) are ignored. The golden suite runs with a
  private `/etc/hosts` (mount namespace) to cover this.

Name resolution now gives fping's answers, because it follows glibc's
getaddrinfo rather than Zig std's resolver (`std.Io.net.HostName.lookup`,
which gave the same error for most failures and rejected some valid names):

- Its own forward resolver (`fping.rdns.lookupHost`) runs after
  `/etc/hosts`. Like glibc's resolver it reads from resolv.conf the
  `nameserver` lines (127.0.0.1 when there are none), `search`/`domain`
  (the last one wins; default: the host name's domain), and the options
  `ndots`, `timeout`, `attempts`, `edns0`, `trust-ad` and `no-aaaa`. It
  walks the search list as `res_search` does: the name as given first
  when it has `ndots` dots, a SERVFAIL, NXDOMAIN or empty answer moving
  on, a timeout or REFUSED stopping the walk. A and AAAA are asked in
  parallel, CNAME chains are followed, and a server answering SERVFAIL,
  NOTIMP, REFUSED or a truncated reply hands over to the next one.
- A name without an address gets the message glibc gives for its family
  and cause. `No address associated with hostname` (EAI_NODATA), `Name or
  service not known` (EAI_NONAME) and `Temporary failure in name
  resolution` (EAI_AGAIN) depend on the answer and on `-4`/`-6`: under
  `-4` glibc goes through gethostbyname2_r, so a CNAME without an A
  record, a SERVFAIL or a timeout is "No address associated with
  hostname", while the same answer under `-6` or with no family flag is
  "Name or service not known". Measured: 24 names times three family
  settings against fping 5.6 (glibc 2.43) behind a scripted nameserver,
  no difference.
- Names are checked as glibc checks them (`res_hnok`): underscores are
  allowed (`_dmarc.example.org` resolves when it has an address).
- The golden suite runs a scripted nameserver (`test/dnsstub.py`) behind
  a private resolv.conf and nsswitch.conf, with 59 scenarios over these
  rules: the binary before this change fails 39 of them.
- Library (breaking): `rdns.lookupHost(name, family, out, opts)`,
  `rdns.Family`, `rdns.LookupError`; resolv.conf parsing gains the fields
  above.

Send errors and output, found while comparing the resolver results:

- A send the kernel refuses (`Network is unreachable` for an address
  without a route) prints fping's `<target>: error while sending ping:
  <strerror>` warning in the default mode, which zfping did not; `-q`
  keeps it silent as in fping. EHOSTDOWN counts as sent, as in fping.
  Library (breaking): `Outcome.send_error` is a `Pinger.SendFailure`
  (`err` and the raw `errno`); `socket.sendToErrno` and
  `socket.sendErrorOf` are new.
- With stdout and stderr redirected to the same file (`> log 2>&1`), the
  two streams overwrote each other: the CLI wrote at its own file offsets
  (a positional writer) instead of appending. It now writes as a stream,
  so the lines land in order, as with fping.

Also fixed: a long option that takes no value, given one (`--quiet=1`),
is rejected like fping does (`option takes no arguments -- 'quiet'`, exit
1); zfping used to ignore the value.

Also: the per-target `attempts`, `sent`, `recv` and `duplicates` counters
saturate instead of overflowing (a `u32` wraps after ~72 minutes of
`-l -p 0.001`; ReleaseSafe would panic). Library: `Pinger.last_send_ns` is
now `?i64` (`null` until the first packet).

### Pending upstream (deferred)

Nothing: `--print-reply-dst` (deferred since 0.1.3) shipped in fping
5.6-rc1 and is implemented above.

### Known divergences from fping (as of 0.3.0)

This list replaces the one in 0.1.0. Each item is marked with a comment
at the relevant place in the code.

- **Linux only, by design**: the engine uses raw `std.os.linux` syscalls
  to stay libc-free.
- Timestamps use /etc/localtime (including its POSIX TZ footer); the TZ
  environment variable is not consulted (`src/tzlocal.zig`).
- DNS queries without resolv.conf `options timeout:` wait 2 s instead of
  glibc's 5 s (`src/rdns.zig`, `default_timeout_ms`): with three
  nameservers and two attempts glibc can block 30 s on one unresponsive
  name, which a 10k-host monitoring run cannot afford.
- The resolver reads `/etc/hosts` and DNS in that order: nsswitch.conf is
  not consulted, so NSS modules such as mdns, myhostname or resolve are
  not used. With systemd-resolved, resolv.conf points at its stub, which
  answers the same names.
- A truncated reply moves to the next nameserver instead of being retried
  over TCP. The environment variables `LOCALDOMAIN`, `RES_OPTIONS` and
  `HOSTALIASES` are ignored, as are the resolv.conf options other than
  those listed above (`rotate`, `use-vc`, `single-request`…).
- With no family flag, when the A and AAAA questions fail differently,
  zfping reports the first failure that is not an empty answer; glibc
  combines the two inside its NSS plumbing. The measured cases match.
- With more than 65535 probes within one `--seqmap-timeout` window, fping
  exits with `not enough sequence numbers available`, while zfping reuses
  the oldest resolved sequence numbers.

### Upstream commits reviewed

Reviewed `develop` up to `5c36bb2` (the v5.6 tag, 2026-12-08); the
previous pin was `8163e28`. 60 commits touch `src/`/`doc/`; the last two
(`664c98a` GitHub Actions bump, `5c36bb2` "Prepare 5.6 release") touch
neither and are n/a.

| upstream | change | disposition |
| --- | --- | --- |
| `dd892bc` | `-i` does not delay the first ping | ported |
| `fa5f052` | second ping scheduled from the first actual send | ported |
| `344fcdc` | 64-bit loss percentage and outage | ported |
| `3f73653` | duplicate handling; no duplicate line under `-q` | ported (the rest was already equivalent: per-seq `answered`) |
| `b9eaf1a` | replies to other retries are not duplicates | already equivalent (every retry has its own seq) |
| `24bf78f` | EINTR in select(), `-Q` counters kept on SIGQUIT | ported |
| `8320a6e` | received length to the decoders, quoted protocol check | ported (quoted protocol; lengths were already checked) |
| `3c88c13` | strict numeric options, `-p >= 0.001` for root | ported |
| `8b2dafb` | `-g` range limits and wraparound | ported |
| `c2b0542` | JSON string escaping | ported |
| `ce9e1a9` | `-J` with `-N`/`-x`/`-X` rejected | ported |
| `40f852a`, `847bbe0` | `--frag` | ported |
| `4f2b926` | `--print-reply-dst` IPV6_PKTINFO fallback (RFC 2292) | n/a (Linux); the option itself is ported, via `IP_PKTINFO`/`IPV6_RECVPKTINFO` |
| `178133a`, `6a46dbf` | avg RTT overflow, negative RTT clamp | already equivalent (`u64` ns, clamped) |
| `749dbae` | unallocated seqmap slots | already equivalent (`?Entry`) |
| `4814b97`, `4b0f88f` | loop-mode event ring sizing | n/a (no per-host ring) |
| `b87f2b3`, `4bcc11d` | realtime clock for wall-clock output, timestamp formatting guards | already equivalent |
| `6e7c2a0` | close the unused socket before main_loop | ported with `1d5795c` (`prepare()` closes a socket opened ahead whose family has no target) |
| `c24d69c`, `c1797a5`, `e3ca540`, `985083a` | checksum over-read, 1-byte cmsg, cmsg alignment, IP_PKTINFO guard | already equivalent |
| `d959726`, `39bbfd2`, `9ce4242`, `ce5ccde`, `50f0856` | `--oiface` setup order, usage defaults, dead output code | already equivalent |
| `1d5795c` | `-4` socket check, single-stack resolver narrowing | ported |
| `cfae41e`, `03c2376`, `9d35194`, `9a1d693`, `afb3d99`, `87c026a`, `173222c` | getnameinfo guard, per-platform `--oiface`, F_GETFL, setuid, macOS/BSD TOS | n/a (Linux-only, no libc, no setuid) |
| `6a39cfa`, `b983a73`, `6e574ac`, `f100da3`, `ba86888`, `64c3af8`, `22c739c`, `bef5820`, `0ef2226`, `a22d8b9`, `0ed997e`, `aad078a`, `8c70c18`, `0e8eca4`, `80da2aa`, `d10ba25` | refactors, compiler warnings, build | skipped (upstream-internal) |
| `b092635`, `89e5e17`, `e7179c7`, `ef80b29`, `bc500a2`, `75822e2` | coverage markers, defensive guards, C unit tests | n/a |

## 0.2.2 — Zig 0.17.1, IPv6 with an IPv4 tail (2026-11-07)

### Zig 0.17.1

The package now requires **Zig 0.17.1** (`.zigversion`,
`minimum_zig_version`, CI and release workflows, pinned tarball SHA256 in
`scripts/zig-env.sh`). Zig 0.17.0 lowers a signed-to-narrower-unsigned
`@intCast` to LLVM `trunc nsw` (ziglang/zig#37131), which lets optimized
builds fold away range checks on values in the upper half of the destination
type. Zig does not enforce `minimum_zig_version`, so `src/root.zig` refuses
to compile with anything older than 0.17.1. The vendored `zig-0.17` skill
moves to zig-skills `v0.17.1-r1`.

What changes for zfping and the library:

- **IPv6 targets with an IPv4 tail are accepted.** Zig 0.17.0's
  `IpAddress.parse` rejected every embedded IPv4 form except `::ffff:a.b.c.d`,
  so 0.2.0/0.2.1 answered "Name or service not known" for NAT64 targets
  (`64:ff9b::192.0.2.1`), `::192.0.2.1` or `2001:db8::1.2.3.4`, and `-g`
  rejected them with a usage error; fping accepts all of them. Fixed by Zig
  0.17.1; covered by unit tests and golden scenarios.
- **IPv6 addresses are printed like glibc `inet_ntop`.** zfping used std's
  IPv6 formatter, which prints IPv4-compatible addresses in hex (`::c000:201`
  where fping prints `::192.0.2.1`) and, since Zig 0.17.1, the NAT64 prefix
  dotted (`64:ff9b::192.0.2.1` where fping prints `64:ff9b::c000:201`).
  `netutil.formatIp6` reimplements glibc's rules; `Addr.format` and `-g` use
  it (checked against glibc on 50 000 generated addresses).
- The ICMP identifier in the default `.pid` mode (`pid & 0xffff`) was one of
  the casts #37131 turns into poison for values ≥ 0x8000 on 0.17.0 (found by
  diffing the LLVM IR of both compilers); requiring 0.17.1 removes it. The
  other affected casts in zig-fping only carry values far below the poisoned
  range.

### fping-watch moved out

The example application `example-apps/fping-watch` has left this repository,
with its history, and continues as **zpinger** in its own repository,
depending on zig-fping as a pinned package. Its unreleased changes (jitter,
`--demo`, tags, filters, in-place editing) went with it. Releases no longer
carry `fping-watch_*.deb`; `scripts/test.sh` and `scripts/release.sh` no
longer build it. No library or CLI change.

## 0.2.1 — fping-watch as a Debian package, deployment hardening (2026-10-28)

No library or CLI changes: zfping behaves exactly as in 0.2.0.

### fping-watch 1.0.0: a finished application, shipped as a Debian package

The example application is no longer a proof of concept: it is finished for
its purpose (the library's example, a ping monitor to run for yourself, and
a public read-only demo) and stays deliberately small. Authentication, more
targets and a real time-series store are out of its scope.

- **Debian packages**: releases now carry `fping-watch_<version>_amd64.deb` and
  `_arm64.deb`, built by `example-apps/fping-watch/package.sh` (called by
  `scripts/release.sh`, which smoke-tests the packaged binary). They install a
  sandboxed systemd service on `127.0.0.1:8080`, **writable by default**: the
  target list lives in the state directory
  (`/var/lib/fping-watch/targets.json`) and starts empty. A public demo
  sets `FPING_WATCH_OPTS=--read-only` and `FPING_WATCH_TARGETS` in
  `/etc/fping-watch/env`; `/healthz` reports `read_only`, so a deployment can
  check it. The service has no capabilities at all (ping sockets only; a
  drop-in for `CAP_NET_RAW` is documented), runs as a `DynamicUser` in a
  private user namespace with seccomp `@system-service` and IP sockets only
  (`systemd-analyze security` 1.3). The maintainer scripts are what
  `dh_installsystemd` generates: a failed start does not fail the
  installation, an admin's `disable` survives upgrades, `policy-rc.d` is
  honoured. Tested in a Debian 13 container under systemd: install, add a
  target and ping it, switch to read-only, corrupt history, upgrade, disable,
  remove, reinstall, purge.
- **DNS rebinding guard**: a writable instance answers only when `Host` is an
  IP address, `localhost` or a `--allow-host` name (`421` otherwise). Being on
  loopback did not keep web pages out: a page could point its own name at
  127.0.0.1 and add targets as its own origin, past the JSON content type
  check, then read which internal addresses answer.
- **Robust files**: the target list and the history are written through a
  temporary file synced to disk before the rename. An unreadable history is
  moved to `history.json.bad` with a warning instead of keeping the daemon
  from starting (under systemd: a restart every 5 s, forever). History
  samples with more replies than probes are skipped instead of making every
  `/api/state` panic.
- **About page for a demo hub**: `zig build about` (a host tool,
  `tools/about.zig`) turns `deploy/about.json` into `about-card.html` (an
  unstyled `<article>` fragment with stable class names and schema.org
  microdata), a standalone `about.html` and `about.json`; the package ships
  them with the screenshot in `/usr/share/fping-watch/about/`.
- `GET /healthz`: `503` when cycles stop finishing or the ICMP socket cannot
  be opened.
- `--version`; startup errors (no target list, unreadable history, port in
  use) are one line on stderr instead of an error trace; a favicon.

- Many viewers cost one serialization per change: `/api/state` is built once
  per state version (a recorded cycle, a target change, a new cycle start)
  and served from a cache, with an ETag; a poll that finds nothing new is
  answered `304 Not Modified` without a body. The page revalidates instead
  of refetching, skips redrawing on an unchanged ETag and stops polling in a
  background tab. Viewers never trigger probing (that was already so).
- Bounded connections: at most 256 at once (more are closed unanswered), and
  each is shut down 10 s after it was accepted. Before, a client that never
  finished its request held a thread forever, the thread count was
  unbounded, and when no thread could be started the accept loop served the
  connection itself, so one idle client stopped the server.

### Build, release and documentation

- **Actions pinned to commit SHAs** in every workflow (the release job runs
  with `contents: write` and builds the packages servers install as root; a
  moved tag could change what runs). Dependabot proposes the updates
  monthly. `upstream-check.yml` moves from `actions/checkout` v4 to v5.
- `scripts/zig-env.sh` checks a downloaded Zig tarball against a SHA256
  pinned in the script (from ziglang.org's `index.json`) and refuses a
  version without a pinned hash; before, the download was used unchecked.
- `scripts/test.sh` fails when no reference fping is available (5.5 could
  not be built and none is installed); `test/golden.sh` skips with exit 0
  then, which let the gate pass without a golden diff.
- `scripts/release.sh` refuses to build when `src/main.zig`, `doc/zfping.8`
  or the release tag disagree with the `build.zig.zon` version.
- `scripts/bench.sh` times into a `mktemp` file instead of `/tmp/bench.time`.
- README: the download example pointed at v0.1.3 (the Zig 0.16 line) and
  now verifies `SHA256SUMS`; binary sizes re-measured (ReleaseSafe ~530 KB,
  ReleaseSmall ~270 KB); a persistent `ping_group_range` instead of
  `sysctl -w`; the CI cross targets as they are; the fping-watch packages.

## 0.2.0 — first release for Zig 0.17 (2026-10-18)

zig-fping now requires **Zig 0.17.0**; stay on Zig 0.16 with `v0.1.3`.
Besides the migration, this release collects a post-migration audit
(32-bit and big-endian Linux fixes, fping v5.5 option checks), golden diffs
against fping 5.5, a deterministic fuzz driver, library API hardening
(assertions became errors; breaking for library users), new opt-in library
options (`Config.raw_ident`, `Config.icmp_errors_dgram`) and an example
application, `example-apps/fping-watch`.

### Example application: fping-watch

`example-apps/fping-watch` (proof of concept): a ping monitor daemon on top
of the library. It probes a JSON list of targets once a minute in one paced
`Pinger` round and serves a web page (std `http.Server`, embedded HTML/JS,
no dependencies) with 24 hours of status, latency and loss per target. Targets
can be added, removed and paused; a DOWN target can be acknowledged, Nagios
style, until 5 cycles in a row are not DOWN. `--read-only` refuses every
change for a public demo. A separate package depending on this checkout by
path; `scripts/test.sh` runs its unit tests and an end-to-end smoke test in a
network namespace.

### Zig 0.17

zig-fping now requires **Zig 0.17.0** (`minimum_zig_version`, `.zigversion`,
CI). Stay on Zig 0.16 with `v0.1.3`. No behaviour change: the unit,
functional and golden-diff suites pass unchanged.

- `[_]u8{0} ** 15` → `@splat` (array repetition is gone in 0.17).
- `@bitCast` of received bytes into `sockaddr.in`/`in6` (now a compile error
  for extern structs) → `std.mem.bytesToValue`. The `[4]u8` ↔ `u32` in_addr
  casts also moved to `bytesToValue`/`toBytes`: 0.17 bit-casts arrays as
  little-endian on every target, so the old casts would have byte-swapped
  addresses on a big-endian Linux target.
- `std.mem.indexOfScalar`/`lastIndexOfScalar` → `findScalar`/`findScalarLast`,
  `std.fmt.allocPrint` → `Allocator.print` (deprecated in 0.17).
- `build.zig`: `b.args` → `run.addPassthruArgs()`.
- The vendored skill is now `zig-0.17` (zig-skills `v0.17.0-r1`).
- Migration audit of scripts, CI and docs: `.gitignore` covers 0.17's
  `zig-pkg/` and `.claude/worktrees/`; CI/`fuzz.sh` comments no longer claim
  the 0.16 self-hosted fuzz-runner crash still needs dodging.
### Audit fixes

A post-migration audit found the defects below; most predate 0.17.

- 32-bit Linux (x86, arm, riscv32) now compiles; unit tests pass on x86 and
  arm. Two casts that assumed a 64-bit `usize`/`isize` got explicit
  `@intCast`, and the `SO_TIMESTAMPNS_OLD` cmsg is parsed as the legacy
  two-`long` timespec instead of `linux.timespec` (64-bit on riscv32, so the
  kernel timestamp was never read there).
- Fix (big-endian Linux, predates 0.17): the received `sa_family` and the
  `IP_TTL`/`IPV6_HOPLIMIT`/`IPV6_TCLASS` control messages are host-order ints
  but were read as little-endian. On s390x/ppc64, `--check-source` therefore
  never saw a source address (every reply was accepted) and `--print-ttl` /
  IPv6 `--print-tos` printed 0. Regression tests verified under qemu-s390x.
- Fix: reverse DNS (`-n`/`-d`) no longer fails on legal DNS names that are not
  RFC 1123 host names, e.g. RFC 2317 classless-delegation owners
  (`5.0/26.2.0.192.in-addr.arpa`) or PTR targets with `_`. These names used
  to go through `std.Io.net.HostName.expand`, which validates the name.
- Fix: `-i`/`-p`/`-t`/`-Q`/`--seqmap-timeout` with `nan` caused a panic
  (`@intFromFloat`). They are now usage errors (fping hits C undefined
  behaviour here). The engine's backoff saturates instead of panicking on
  NaN, negative or huge `backoff_factor` values or after many retries.
- fping compatibility: the post-parse checks from fping v5.5 `main()` are
  implemented with fping's messages (stderr, exit 1):
  `ttl N out of range` (`-H` > 255; `-H 0` is a usage error),
  `specify only one of a, u`, `-p must be >= 0.001` (non-root),
  `data size N not valid, must not be larger than 65507` (previously
  65508..65535 were accepted and larger values were a usage error),
  `backoff factor X not valid, must be between 1.0 and 5.0` (previously
  any factor was accepted, and `-B 1e30` panicked on the first retry),
  `cannot change ICMP Timestamp size`, and, from fping develop together
  with `--oiface`, `specify only --oiface or -I, --iface`.
- Fix: resolving a name with more than 32 results (A+AAAA, long `/etc/hosts`
  entries) hung forever: `HostName.lookup` blocks on a full result queue that
  was only drained after it returned. The queue is now drained concurrently.
- Fix: library users setting `Config` durations (`timeout_ns` etc.) above
  `maxInt(i64)` hit an overflow panic in the run loop; `Pinger.init` now
  clamps them to 2^62 ns. CLI behaviour is unchanged.
- Tests: the rdns hosts-file test now asserts real lookups against a fixture
  file; the `::1` vs `127.0.0.1` ordering test reports a skip instead of
  passing silently on hosts without IPv6.
- Fix: local times (`-D`, `-Q`) now honour the POSIX TZ footer of TZif v2+
  files (e.g. `CET-1CEST,M3.5.0,M10.5.0/3`) for instants after the last
  listed transition, as glibc does. Before, "slim" zoneinfo files (few or no
  explicit transitions) lost DST after the last transition. A malformed
  footer falls back to the last transition's offset.

### Golden-diff against fping 5.5

- `scripts/fping-ref.sh` builds the pinned reference fping 5.5 (release
  tarball with generated configure, SHA256-checked, no root, cached under
  `.zig-cache/fping-ref-5.5/`) and prints the binary path.
- `test/golden.sh` reads the reference version from `fping -v`: the existing
  scenarios run against any reference, a new v5.5 block (`-b` limits, `-O`/`-H`
  range checks, `-J`, `-X`, `--print-ttl`/`--print-tos`, `--icmp-timestamp`,
  `--check-source`, `--timestamp-format`, `-Q N,cumulative`, `-k`, ...)
  runs only against >= 5.5 and prints one SKIP line otherwise.
- `scripts/test.sh` diffs against fping 5.5 and, when installed, the distro
  fping as well (`FPING_REF=<path>` pins a single reference); CI and the
  release workflow build 5.5 via the script and keep the apt 5.1 as well.

### Fixes from the zig-libs survey

- Reverse DNS (`-n`/`-d`, `src/rdns.zig`) now fails over like glibc: up to
  three `nameserver` lines (MAXNS) instead of only the first; attempts
  outside, servers inside; the next server on timeout, SERVFAIL, NOTIMP,
  REFUSED, any other error rcode or TC=1 (no TCP fallback). NXDOMAIN and an
  empty NOERROR end the lookup at once (they used to be retried, doubling the
  resolver load for unnamed hosts).
- `rdns.Options.timeout_ms`/`attempts` are now optional: when null,
  resolv.conf `options timeout:N attempts:N` apply (capped at 30 s / 5 like
  glibc), else the previous 2 s / 2 attempts. A caller value still wins; the
  CLI passes none. `options rotate` is not implemented.
- Reverse DNS responses are validated (RFC 5452): the UDP socket is
  `connect`ed to the server, the question section must echo our name, type
  and class, and only PTR records owned by the query name are taken, after
  following CNAMEs (RFC 2317 delegations keep working). The query id comes
  from `getrandom`.
- `/etc/hosts` and resolv.conf larger than their read buffers are cut at the
  last whole line instead of a partial line being parsed.
- Engine: `-r 65535` no longer panics (the retry comparison added in `u16`;
  the attempt counter is now `u32` so 65536 sends neither wrap nor retry a
  dead host forever, and the retry's probe index wraps like everywhere else).
- Engine: one reply drain handles at most 64 `recvmmsg` batches (1024
  packets) per socket and step, so an ICMP flood on a RAW socket cannot starve
  timeouts and the stop flag; the kernel keeps the rest and `ppoll` reports
  the socket readable again.
- Engine: a RTT of exactly 0 ns is a sample, not an "unset" marker, in the
  engine statistics and in the CLI's `-Q`/`-s` min tracking.
- `icmp.checksum` accumulates in `u64` (a `u32` overflowed past ~131 kB).
- ICMP error warnings like fping: unreachable, source quench, redirect, time
  exceeded and parameter problem (ICMPv6: destination unreachable, packet too
  big, time exceeded, parameter problem) for a live probe are printed on
  stderr as `<reason> from <router> for ICMP Echo sent to <host>` with
  fping's wording, and suppressed by `-q`/`-Q` like `print_warning`. They
  need a RAW socket (DGRAM ping sockets never receive them, same as fping).
  Library API: new `Outcome.icmp_error: IcmpError` (`family`, `icmp_type`,
  `code`, `from: ?Addr`), also exported as `zig_fping.IcmpError`;
  `icmp.Reply.icmp_error` gained `icmp_type`. The probe still resolves via its
  timeout.
- `-g` beyond 131072 targets prints `<prog>: -g parameter generates too many
  addresses` and exits 1 like fping (it printed the usage dump); an IPv6 range
  whose upper 64 bits differ gets the same message.
- Engine: timeouts due right after a send are served before the socket is
  read, so `-p 0 -c 1` (fping autotunes `-t` to the period, 0 ms) reports a
  timeout like fping instead of taking the loopback reply.
- Socket-free engine tests (retry/backoff sequence, duplicate and late
  replies, stale slot ownership, `--check-source`, RAW/DGRAM ident handling,
  `max_inflight`, ICMP error correlation, bounded drain); golden scenarios for
  `-g` overflow, `-p 0 -c 1` and real ICMP errors (a nested "router" network
  namespace behind a veth pair, skipped when it cannot be created). The
  live-socket tests skip instead of passing when no ICMP socket can be opened.

- `--check-source` now rejects a reply when no source address is available
  (fail closed; unreachable on Linux, where recvmsg always reports it).
- Pacing buckets: IPv4 /24 keys no longer collide with the IPv6 /64s
  `0:1:xxxx:xxxx::/64` (keys widened to u128).

### Library options
- `Config.icmp_errors_dgram` (default off, library only; the CLI and its
  output are unchanged): report ICMP errors on unprivileged DGRAM ("ping")
  sockets, which the kernel never delivers through the receive path.
  Sets `IP_RECVERR` / `IPV6_RECVERR` (`Socket.Options.recv_errors`) and
  drains the socket error queue (`Socket.recvErr`, `MSG_ERRQUEUE`) on every
  reply drain, bounded like the reply drain, so the permanently raised
  POLLERR cannot make the loop spin. Entries are correlated exactly like the
  RAW ICMP-error path (echo ident against the socket's, seq via the seqmap)
  and reported as `Outcome.icmp_error` with `from` = the offender address
  (`SO_EE_OFFENDER`, the router). Counting is unchanged: the probe still
  resolves by its timeout. Non-ICMP origins (EMSGSIZE ...) and malformed
  entries are dropped. Modelled on zig-libs `icmp`. Tests: crafted
  cmsg/datagram parsing (v4, v6, offender present/absent, other origin,
  truncated), engine correlation tests, and a live scenario in
  `test/functional.sh` (driver `src/testing/recverr_driver.zig` against the
  nested router namespace).

### Deterministic fuzz driver

Fuzzing no longer relies on `zig build --fuzz` (no progress, exit 0 on a
crash, hangs invisible).

- `src/testing/fuzz_driver.zig` (test-only, trimmed from zig-libs testkit, MIT
  header kept) drives each harness from PRNG seeds in the ordinary ReleaseSafe
  test binary: seed range via `ZFPING_FUZZ=<runs>[,<first>]`, a watchdog per
  input (`HANG <target> seed=N`, exit 124), `FAIL <target> seed=N`, a seed file
  for panics, replay of one seed or of a saved `--fuzz` input, reach counters.
- The four harnesses (ICMP parsers, DNS `classify`/`expandName`, option parser,
  `-g` generation) were degenerate: `smith.bytes` followed by a ranged length
  draw gives length 0 in Smith's `.in` mode. They are now generic over their
  choice source (`Rng` for the driver, a `Script` over one `Smith.slice` for
  the optional `--fuzz` mode), draw one `slice`, start from seed corpora of real
  inputs (v4/v6 echo replies and errors, PTR with a compression pointer,
  RFC 2317 CNAME to PTR, option argv vectors, `-g` ranges and CIDRs) and check
  oracles (strip path equals plain path, option spellings agree, generated
  counts and boundary addresses, exact errors).
- Reach counters per harness, and a test in every `zig build test` that runs 500
  fixed seeds and fails if a labelled branch is never reached.
- `scripts/fuzz.sh [secs]` builds the `fuzz-bins` step once (LLVM, ReleaseSafe),
  runs all targets in parallel under `setsid -w timeout -s KILL`, prints a
  verdict per job, seeds/s per target and reach; the manual CI `fuzz` job runs
  it. Planted bugs in a copy of the tree (parse bound off by one, removed
  pointer-loop guard, accepted zero count, /31 treated as /30) are found in
  about two seconds each.

### Library API hardening (breaking)

Size and count preconditions on the public API were `std.debug.assert`s,
which compile out in ReleaseFast (undefined behaviour for a library caller).
They are now returned errors; internal invariants stay asserts. The CLI is
unchanged: every call it makes is within the limits.

- `icmp.writeEchoRequest` / `icmp.writeTimestampRequest` now return
  `error{BufferTooSmall}!void` (buffer shorter than the 8-byte header /
  `timestamp_msg_len`).
- `Socket.sendMany` returns `error{ TooManyPackets, LengthMismatch }!usize`
  (more than `batch_max` packets; `addrs` and `packets` of different length).
- `Socket.recvBatch` returns `error{BufferTooSmall}![]const RecvInfo`
  (slab shorter than `batch_max * slot_size`).
- `Pinger.init` returns `error.MaxInflightTooLarge` when `max_inflight` does
  not fit the 16-bit sequence space (`>= SeqMap.capacity`).
- `netutil.sortByDestinationPolicy` returns `error.TooManyAddresses` for more
  than `netutil.max_sort_addrs` (64) addresses and leaves the slice untouched;
  `netutil.sortWithReachability` is the same sort with the route lookup
  injected (a pure seam for tests).
- `rdns.lookupPtr` returns `error{BufferTooSmall}!?[]const u8` (`out` shorter
  than 256 bytes); `null` still means "no name found".
- Fix: `netutil` gave `3ffe::/16` (6bone) precedence 40 instead of the RFC 6724
  section 2.1 value 1, so it sorted ahead of `::/96`, `fec0::/10` and ULA
  addresses. Found by the oracle replay below.

- New `Config.raw_ident` / `Socket.Options.raw_ident` (`.pid`, `.unique`,
  `.fixed`): the echo identifier of RAW sockets. `.pid` (default, used by the
  CLI) is fping's `pid & 0xffff`; `.unique` gives every socket of the process
  its own identifier (random per-process base plus a counter), so several
  Pinger instances in one embedding process cannot take each other's
  replies. DGRAM sockets keep the kernel-assigned identifier.

### Tests

- tcpdump-oracle ICMP error fixtures (`src/testing/tcpdump_fixtures.zig`, data
  from zig-libs, MIT): kind, type, code and the quoted request's ident/seq of
  11 IPv4/IPv6 errors, read from tcpdump's decoding, are compared with
  `icmp.parseV4`/`parseV6` (bare and behind the IPv4 header). No mismatch.
  The quoted source/destination addresses in the fixtures are not exposed by
  `icmp.Reply` and are not compared.
- RFC 6724 oracle replay (`src/testing/rfc6724_vectors.zig`, glibc 2.43
  orderings from zig-libs, MIT) against `netutil.sortWithReachability` with a
  stub that reports "usable" for entries glibc gave a source. Only pairs that
  rules 1 and 6 decide are checked (1848 reachability pairs, 842 precedence
  pairs where scope and label rules tie); the rest involve source selection
  or rules 8/9, which are not implemented.
- `std.testing.checkAllAllocationFailures` over `Pinger.init`, `addTarget` /
  `addTargetAddr`, `prepare` and `options.parse`; no leak found.
- A test per new error above (`src/testing/api_errors_test.zig`).
- `scripts/netns-run` (adapted from zig-libs, MIT): a double user namespace
  (outer `unshare -rn` brings up `lo` and opens `ping_group_range`, the inner
  one maps the caller's uid back, so no `CAP_NET_RAW`). `scripts/test.sh`
  runs `zig build test` through it with a private cache directory, so the
  live-socket tests run instead of skipping on hosts without
  `ping_group_range`.
- Skip guard in `scripts/test.sh`: the gate fails unless exactly the four
  intended skips occur (the fuzz-driver tests, which skip without
  `ZFPING_FUZZ`).
- Mutation pass over `icmp.zig` (parse bounds, type dispatch, id/seq/offset
  reads, checksum), `seqmap.zig`, `pinger.zig` (reply correlation, stale-slot
  ownership, retries, pacing gates, drain cap, stats, prepare resets) and the
  `socket.zig` parsers, using one schemata build (118 mutants behind a runtime
  switch, run under a 20 s cap): **64 of 118 killed before** (54%), **116 of
  118 after**; the two survivors are equivalent (a `buf.len <= ihl` bound
  whose remainder is empty either way, and an `init` clear that safe builds
  mask with allocator poison). 33 tests added next to the code they pin
  (redundant ownership guards in `fireTimeouts`/`handleTimeout`, the
  `dispatchDue` gates, `failProbe`, `prepare()` resets, kernel receive
  timestamps, ICMP timestamp/IHL-option layouts, cmsg bounds).

## 0.1.3 — last release for Zig 0.16 (2026-10-18)

**This is the last zig-fping release that builds with Zig 0.16.** `main`
moves to Zig 0.17 next (0.2.0). Projects that stay on Zig 0.16 should pin
this tag:

```sh
zig fetch --save git+https://github.com/zaxified/zig-fping#v0.1.3
```

No fixes are planned for the 0.16 line.

### Upstream tracking policy

The rule for *when* an upstream change is ported is now written down in
CLAUDE.md instead of being decided ad hoc: bugfixes and correctness changes
are ported as they land on `develop`, while **new CLI options and
output-format changes wait until they appear in an upstream release tag**.
The golden-diff suite can only diff against an installed (i.e. released)
fping, distro packages are what "fping-compatible" is measured against, and
an unreleased flag can still be renamed — as `--print-srcaddr` was, below.

Two pins are now tracked: **Ported-from commit** (how far `develop` has been
reviewed) and **Compatible-with release** (currently `v5.5`). The monthly
`upstream-check` workflow closes its tracking issue once the review pin has
caught up, and opens a separate `upstream-release` issue when upstream tags a
new release — that is what triggers the deferred backlog.

### Build: LLVM backend by default

Every compile step in `build.zig` now sets `use_llvm`, so a plain Debug
`zig build` / `zig build test` uses LLVM instead of Zig 0.16's self-hosted
x86_64 backend. `-Dselfhosted=true` brings the self-hosted backend back for a
fast edit loop. Release modes, CI and the scripts were already LLVM
(ReleaseSafe) and are unchanged. The vendored `zig` skill moves to
zig-skills `v0.16.0-r4`.

### Upstream commits reviewed

Reviewed `develop` up to `bde54df` (2026-08-08); the previous pin was
`780ec46` (2026-04-25). Everything between fping v5.5 and `780ec46` — the
`--oiface` series, `20df7c6` (`ipi_spec_dst` from `-S`), `3f754df`
(`ipi6_addr` in `IPV6_PKTINFO`), `977d47f` (crash with `-0`) and the upstream
file-split refactors — was already covered by the 0.1.0 port, which was made
from the `780ec46` tree.

| upstream | change | disposition |
| --- | --- | --- |
| `292d56f` | new `--print-srcaddr`, plus a `src` field in JSON output | deferred |
| `e269abd` | document the JSON `src` field | deferred |
| `acb6579` | rename `--print-srcaddr` to `--print-reply-dst` | deferred |
| `6731abf` | asymmetric IPv6 routing test for `--oiface` | n/a (upstream CI) |
| `bde54df` | test tuning for `--print-reply-dst` | n/a (upstream CI) |

Second round (2026-10-18): reviewed `develop` up to `8163e28` (committed
2026-08-09, the develop head); fping v5.5 is still the newest release.

| upstream | change | disposition |
| --- | --- | --- |
| `48cb332` | open ICMP sockets with `IPPROTO_ICMP`/`IPPROTO_ICMPV6` instead of `getprotobyname()` (missing on Android) | n/a — `socket.zig` has always used the `linux.IPPROTO` constants (no libc) |
| `8163e28` | IPv6 support for `--print-reply-dst` | deferred |

## 0.1.2 — fuzzing unblocked, CI hardening & src/cli split (2026-06-18)

### Fuzzing unblocked on Zig 0.16.0

Instrumented fuzzing works on the pinned toolchain after all. The blocker
reported in 0.1.1 (`zig build test --fuzz` crashing in the fuzz runner) is
ziglang/zig#30655: Zig 0.16.0's default self-hosted x86_64 backend mishandles
the runner in debug mode (`*builtin.StackTrace` vs `*debug.StackTrace`).
Forcing the LLVM backend with `--release=safe` sidesteps it — no patched
toolchain needed.

- `scripts/fuzz.sh` now runs `zig build test --fuzz --release=safe` and
  treats a genuine `error:` (not the previously-expected build failure) as
  a hard failure.
- CI gained an on-demand `fuzz` job (`workflow_dispatch` only — no corpus is
  persisted between runs, so a schedule would just re-explore the same shallow
  space) running `scripts/fuzz.sh 60`.

### Build & CI

- The test pipeline (`scripts/test.sh`) now builds and runs everything
  ReleaseSafe, the same optimize mode we ship, instead of Debug; the golden
  and functional suites exercise the shipped optimize mode.
- `scripts/release.sh` builds the native shipping binary once and runs the
  pipeline against that exact stripped ReleaseSafe artifact, rather than
  rebuilding it in the test step.
- CI actions bumped to `actions/checkout@v5` (Node 24; v4's Node 20 is
  deprecated). Workflows gained least-privilege `permissions: contents: read`
  and `concurrency` cancel-in-progress. (`mlugg/setup-zig@v2` still declares
  Node 20 but GitHub already force-runs it on Node 24, so it is left as is.)
- The cross-compile check moved into the test job (one coherent Zig cache)
  instead of a separate matrix that shared a single cache key, so all targets
  cache and recompile consistently.
- CI opens `net.ipv4.ping_group_range` before the tests so the embed-API
  loopback unit test runs instead of self-skipping — the only place the
  library's `prepare`/`step`/`pollFds` loop is exercised against a live socket.
- The man page is installed by `build.zig` (`share/man/man8/zfping.8`), like
  fping's `man_MANS`, so `zig build --prefix …` places it for `man zfping`.

### Refactor

- `src/main.zig` (the CLI, ~1080 lines) split into `src/cli/`: `context.zig`
  (shared `Ctx`/`TargetState` and formatting helpers), `output.zig` (per-probe
  and interval/netdata/JSON renderers), `stats.zig` (final per-system and
  global reports) and `signals.zig`; `main.zig` keeps argument handling and
  target resolution. Pure reorganization — output is byte-identical (the
  golden suite passes unchanged).

## 0.1.1 — golden-diff, syscall batching & compat fixes (2026-06-11)

### Golden-diff test suite

New `test/golden.sh` (wired into `scripts/test.sh` and CI): runs zfping and
a reference fping binary (5.1) with identical arguments in an isolated
namespace and requires equal exit codes plus byte-identical stdout/stderr
after masking volatile values (RTTs, timestamps, argv[0]). 35 scenarios.

### Tooling & docs

- `scripts/bench.sh`: reproducible generation of the README performance
  table (ReleaseSafe build, 2000 loopback + 250 silent targets in an
  isolated namespace, timed via time(1)).
- `doc/zfping.8` man page, shipped inside the release tarballs
  (`scripts/release.sh`).
- Golden suite covers loop modes: `-l`, `-l -Q` and `-N -l -Q` run for a
  fixed window, get SIGINTed and are compared with run-phase-dependent
  counters and wall-clock timestamps masked.

### More compatibility fixes (loop/netdata golden tests)

- `-N` netdata chart ids sanitize non-alphanumeric characters to `_`
  (`fping.127_0_0_1_packets`, like fping's `add_addr()`); the chart
  family keeps the display name. Chart titles intentionally match the
  pinned upstream (`'FPing Packets'`) — fping <= 5.1 still printed
  `'FPing Packets for host X'`, which upstream later dropped.
- The netdata chart interval renders like printf `%.0f` (round half to
  even) instead of truncating (`-Q 1.5` now prints `2`).

### Engine: sendmmsg/recvmmsg syscall batching

- Replies are drained with `recvmmsg`, up to 16 packets per syscall, in
  every mode (`Socket.recvBatch`).
- Consecutive due sends are transmitted as one `sendmmsg` batch
  (`Socket.sendMany`). Batches only form when the global send gap is zero
  (`-i 0`); with pacing enabled the send path stays one packet per gap by
  design — net-storm protection is unaffected. Packets the kernel did not
  accept from a batch are retried via `sendto` for accurate per-packet
  errno handling.
- Measured in a netns: 14 targets with `-i 0` now take 1 `sendmmsg` +
  2 `recvmmsg` syscalls (previously 14 `sendto` + 15 `recvmsg`).

### Fuzzing

- New fuzz targets for the CLI option parser and `-g` target generation,
  joining the existing ICMP/DNS-response parser fuzz tests; all of them
  run as smoke tests in every `zig build test`.
- `scripts/fuzz.sh`: time-boxed `zig build test --fuzz` entry point.
  Instrumented fuzzing is currently blocked by the pinned toolchain —
  Zig 0.16.0 fails to compile its own fuzz test runner
  (`lib/compiler/test_runner.zig`: `*builtin.StackTrace` vs
  `*debug.StackTrace`). Revisit at the next toolchain bump, then wire a
  scheduled CI fuzz job.

### Compatibility fixes found by the golden suite

All verified byte-for-byte against fping 5.1 and the pinned upstream source
(`780ec46`):

- **Usage errors now exit 1, not 3.** fping's man page documents exit 3
  for invalid arguments, but the binary calls `usage(1)`/`exit(1)` on every
  usage error; we now match the binary. Unknown options and missing values
  print fping's optparse-style message (`<argv0>: invalid option -- 'x'` +
  `see 'fping -h' for usage information`); invalid option values and
  target-source conflicts dump the usage text to stderr like `usage(1)`.
- **`-A` combined with `-n`/`-d` prints `name (addr)`** like fping's
  `add_name()`; `-m` alone no longer forces numeric-address display (it
  keeps the printname for every resolved address).
- **Hostname targets pick the same address as fping.** glibc's getaddrinfo
  sorts results per RFC 6724 (e.g. `::1` before `127.0.0.1` for
  `localhost`); std's lookup returns file/DNS order, so resolved addresses
  are now ordered by `fping.netutil.sortByDestinationPolicy` (destination
  precedence + a UDP-connect route-lookup reachability probe).
- **`-x`/`-X` suppress per-target alive/unreachable lines** (fping clears
  `opt_verbose_on` when `opt_min_reachable` is set).
- **`-c` and `-C` are no longer mutually exclusive** — like fping, both set
  the probe count (last one wins) and `-C` switches on the verbose RTT
  table.
- **`-N` without `-l`/`-Q` is accepted** (fping never validates netdata
  prerequisites) and no longer suppresses normal output on its own.
- **Resolver failures print the gai_strerror text** (`Temporary failure in
  name resolution` vs `Name or service not known`) and are suppressed by
  `-q`, matching `print_warning()`.
- **Validation messages mirror fping** (`can't specify both -4 and -6`,
  `specify only one of c, l`, `option -J, --json requires -c, -C, or -l`,
  `ICMP Timestamp is IPv4 only`, `can't parse source address: X`,
  `unknown interface 'X'`), prefixed with argv[0] like upstream's `prog`.
- `-c`/`-C`/`-x`/`-X` now reject a zero value (upstream `usage(1)`).

## 0.1.0 — fping-complete-zig-port

First release: fping reimplemented in Zig 0.16 as a reusable library
(`zig_fping` module) plus the `zfping` CLI.

### Library

- ICMP Echo (v4/v6) and ICMP Timestamp (v4) probing over unprivileged
  DGRAM ping sockets with RAW fallback.
- fping-equivalent scheduling: global send pacing (`-i`), per-host period
  (`-p`), per-probe timeout (`-t`) with exponential backoff retries
  (`-r`/`-B`), seqmap sequence-space multiplexing.
- Monitoring-scale additions over fping: in-flight probe cap, per-subnet
  send spacing (/24 v4, /64 v6), random first-probe jitter,
  priority-queue scheduling (O(log n) at 10k+ targets).
- Kernel receive timestamps (SO_TIMESTAMPNS) for RTT accuracy under load;
  TTL/TOS capture; duplicate-reply detection; source-address checking.
- Modes: alive (fping default), count (`-c`), loop (`-l`, `stop()`-able).
- Embedding API for external event loops: `prepare()` / `step()` /
  `pollFds()` — `run()` is implemented on top of it.
- Performance parity with fping 5.1 (see README); resolved probes purge
  their timeout events lazily so batch rounds end with the last reply
  instead of waiting out the timeout window.

### CLI (zfping)

fping-compatible options, output formats and exit codes (0/1/2/3/4),
including: `-4 -6 -a -A -b -B -c -C -d -D -e -f -g -h -H -i -I -J -k -l
-m -M -n -N -o -O -p -q -Q -r -R -s -S -t -u -v -x -X`, `--check-source`,
`--icmp-timestamp`, `--oiface`, `--print-tos`, `--print-ttl`,
`--timestamp-format` (localtime via /etc/localtime), `--seqmap-timeout`,
IPv6 scope ids (`fe80::1%eth0`), SIGQUIT status snapshots and
stdin/file/CIDR/range target sources.

### Standalone helper modules (also usable outside of pinging)

- `fping.rdns` — reverse DNS (PTR) client in pure Zig: /etc/hosts first,
  then a minimal RFC 1035 UDP query against /etc/resolv.conf nameservers
  (std.Io.net only implements forward lookups). Powers `-n`/`-d`.
- `fping.LocalTz` — local timezone offsets from /etc/localtime via
  std.tz. Powers localtime rendering of `-D` timestamps and `-Q` headers.
- `fping.netutil` — interface name→index (SIOCGIFINDEX) and raw file
  reads without a std.Io instance.

### Known divergences from fping

Each is marked with a comment at the relevant place in the code.

- **Linux only, by design**: the engine uses raw `std.os.linux` syscalls
  to stay libc-free; macOS/BSD would require routing through libc.
- `--seqmap-timeout`: accepted, no observable effect. This port frees
  sequence slots when the probe timeout fires; fping keeps them for the
  seqmap window but discards late replies anyway (fping issue #32), so
  behaviour matches (`src/pinger.zig` module docs).
- Timestamp rendering uses /etc/localtime (including its POSIX TZ footer);
  the TZ environment variable is not consulted (`src/tzlocal.zig`).
- Reverse DNS without resolv.conf `options timeout:` waits 2 s per query
  instead of glibc's 5 s: with three nameservers and two attempts glibc
  can block 30 s on one unresponsive address, which a 10k-host monitoring
  run cannot afford (`src/rdns.zig`, `default_timeout_ms`).
