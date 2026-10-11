# Native Rack network transport

The owned-object backend now has a bounded localhost HTTP adapter. The executable
contains the compiled application, owned runtime, and socket server; no Ruby VM,
JSON bridge, or Ruby response reconstruction runs in the native request path.
This is a transport experiment with a Ruby application fixture, not a Rails server
or a production HTTP implementation.

## Scope and ownership

`runtime/owned_http.c` accepts origin-form HTTP/1.1 requests on an ephemeral IPv4
loopback port. It uses one blocking worker and closes every connection. A cached UTC Date field is added when the application does not supply one. Headers
are capped at 8192 bytes and 64 fields; fixed-length request bodies at 1 MiB.
Read/write socket timeouts are two seconds. Request methods and field names are
ASCII tokens. Host is required and checked as a bounded ASCII host/optional port
or bracketed IPv6 authority. Invalid framing is rejected before calling the app.
Duplicate fields and field names containing underscores are rejected, including
identical duplicate Content-Length values; this is a conservative prototype
restriction, not the full set of valid HTTP requests.

CONNECT and Transfer-Encoding requests return 501; simultaneous Content-Length and
Transfer-Encoding return 400. Expect returns 417, oversized bodies 413, oversized
headers 431, and other protocol versions 505. It does not decode chunked requests,
serve absolute-form targets, support TLS, upgrades, hijacking, early hints, trailers,
keep-alive, pipelining, concurrent scheduling, sendfile, or response-finished hooks.
The framing reference is [RFC 9112](https://www.rfc-editor.org/rfc/rfc9112.html),
with status and Date semantics from [RFC 9110](https://www.rfc-editor.org/rfc/rfc9110.html).

The app receives an unfrozen Hash with CGI keys, binary request bytes, scheme,
input and error streams. Input supports `read`, `gets`, `each`, `rewind`, and
`close`; explicit read buffers preserve their identity. Closing input makes later
reads raise IOError. Error streams implement String `write`, single-argument
`puts` via live `to_s`, and `flush`, storing their text in a per-request buffer.
This is a buffered adapter, not a general IO/File implementation or log sink.
Encoding/transcoding and generalized coercions remain outside the owned backend's
existing byte-String scope.

The IO object owns GC-traced data, position, and close state. An application can
retain an input after the request without retaining a C stack pointer. A new host
callback factory provides inline heap-owned context storage. The response consumer
uses it for fd, framing and progress state, then marks itself inactive before
body close. Retaining that callback and calling it in another request raises
IOError before touching the old fd, even if the OS has reused that number.

## Responses and failure boundaries

The app returns an unfrozen three-element Array `[status, headers, body]`. This
adapter accepts final status codes 200–599, lowercase String header keys, and
String or Array-of-String values. It validates headers before committing any wire
bytes. It rejects response framing controlled by the application (`connection`
and `transfer-encoding`) and strips internal `rack.` fields. Content-Length must
be one decimal String; delivered bytes must match it exactly. Unknown-length
bodies use chunked encoding. Empty yielded Strings do not terminate a chunked
response. Multiple values such as Set-Cookie remain separate fields.

Bodies are enumerable Arrays or compiled instances with public `each`; streaming `call` bodies are not supported.
Each is invoked once, unless HEAD/204/205/304 suppress the body, and optional public
close is called exactly once after success, discard, invalid headers, producer
failure, invalid chunk, socket failure, or cancellation. Close lookup uses live
method dispatch rather than suppressing NoMethodError from inside close.

Before headers, invalid application responses become an empty 500. After headers,
errors close the connection: no completed effects are repeated and no successful
chunk terminator is written. Chunked completion is sent only after close succeeds.
A close failure replaces an earlier runtime failure, matching ensure precedence;
cleanup has its own bounded work allowance after exhaustion, and this prototype
does not serialize exceptions/backtraces on the wire. A fixed-length
body can already have reached its declared size when close fails, so that late
failure is only visible in server diagnostics. No retry can undo those bytes.

## Reproduction

Use the pinned Docker image from `docs/owned-object-forward.md`, CPU 4, with no
host Ruby/compiler installation:

```sh
python3 tools/owned_http.py build
python3 tools/owned_http.py verify
python3 tools/owned_http.py benchmark --repeat 6 --requests 12000
```

The build produces optimized static and ASan/UBSan server binaries and IO probes.
The client and server run inside one container's isolated loopback, with a read-only
repository mount, 1 GiB limit, and affinity to the same CPU. `heap`, `borrow`, and
`borrow-fast` use one identical executable and transport; Ruby without JIT and
Ruby with YJIT run the unchanged application through a matching single-worker TCP
adapter. This is not a Puma comparison. Ruby parsing and allocation machinery
differ from C, so whole-server gains cannot be attributed to borrowing alone.

Verification compares valid response bytes (normalizing only the wall-clock Date
value), body prefixes on failures,
completion/truncation, and application counters after every request. It also tests
fragmented requests, binary uploads, explicit input buffers, late retained consumer
invocation, client reset, stalled-reader timeout, malformed framing, forced GC,
work-budget exhaustion with body close, root/depth restoration, and sanitizer
shutdown. Valid application responses are
independently checked with pinned Rack::Lint; the extra input rewind/close test
uses the direct StringIO control because Rack 3's lint wrapper omits those optional
methods. Native malformed-request policy is
checked separately from the simpler Ruby control parser.

Measurements use fresh rotated processes, 1000 warmup requests, concurrency one,
and one new connection per response, with the same 1 ms p99 budget in every control.
CPU is the server process's own CPU clock; client work is excluded from that counter. Wall throughput includes Ruby client
validation and scheduling on the shared CPU. Latencies cover connect/send/receive;
all requests are checked for expected bytes. Peak RSS uses Linux
`/proc/self/status` VmHWM after exec and includes startup/warmup,
while allocation/GC deltas exclude warmup. Tumbler allocations count managed
objects, Ruby allocations count Ruby objects; these are useful within-runtime
controls, not equivalent accounting units. Record full samples and source hashes
before interpreting results. Build speed is not a target.

## Measured results, 2026-10-11

Six rotated repetitions cover **720,000 timed requests** (plus 60,000 warmup
requests), with every response checked. The two workloads deliver five bytes with
Content-Length, or two 4096-byte chunks with chunked framing. Median server CPU
and post-exec peak RSS:

| Control | Small CPU, µs/request | Small RSS, KiB | 8 KiB CPU, µs/request | 8 KiB RSS, KiB |
| --- | ---: | ---: | ---: | ---: |
| Native, heap blocks | 55.39 | 544 | 94.03 | 544 |
| Native, borrowing | 52.63 | 548 | 94.26 | 544 |
| Native, borrowing + primitive specialization | 53.70 | 548 | 93.65 | 544 |
| Ruby, JIT off | 85.38 | 15,992 | 128.93 | 16,406 |
| Ruby, YJIT | 77.38 | 16,544 | 120.48 | 16,852 |

The combined native control uses **30.6% / 22.3% less server CPU** than YJIT and
**96.7% / 96.8% less peak RSS** in these two workloads. Their CPU sample ranges do
not overlap with YJIT's. Most of the memory difference is avoiding an entire Ruby
VM and its loaded libraries in this tiny application; it does not predict Rails
memory savings. The executable's request buffer is bounded but body storage is
still allocated: the 1 MiB upload verification reaches about 3.4 MiB resident peak
and 2.1 MiB accounted managed heap. There is no TLS, database, native gem, or
framework resident set in the native benchmark.

Borrowing by itself removes **one forwarding closure per ordinary request**. Total
managed allocation counts fall from **31.15 to 30.00/request** on the small path,
and **31.29 to 30.14/request** on the larger path. Fractional counts include existing
String-key canonicalization and GC cadence; they are not additional eliminated
closures. There are 12,000 guarded borrowed calls and zero promotions in each
borrowed batch. Small-path CPU falls **5.0%**, with nonoverlapping sample ranges
(0.655–0.677 seconds heap versus 0.629–0.647 borrowed per 12,000 requests). The
larger path's **0.2% slowdown** has overlapping ranges. Primitive specialization
adds no established improvement over borrowing here. Borrowing increases small
median peak RSS by 4 KiB and leaves the larger median unchanged; it does not
establish a process-memory improvement.

Median observed p99 latency is **0.353 / 0.414 ms** for the combined native control,
versus **0.429 / 0.550 ms** for YJIT. Native median throughput is **3765 / 3150
requests/second**, versus **3409 / 2872** for YJIT. These are closed-loop,
concurrency-one client-plus-server figures on a shared CPU, not capacity at a fixed
arrival rate. Every batch meets the common, predefined **1 ms p99 budget**; the
maximum observed p99 is 0.652 ms. This is a fixture constraint, not a production SLO. Transport, parser, representation, and host adapter costs differ across
native/Ruby; only paired native controls isolate the borrowing change.

Selected [verification](results/owned-http-2026-10-11-verify.json) and
[performance samples](results/owned-http-2026-10-11-benchmark.json) preserve the
image digest, runtime versions, CPU affinity, binary hash, source hashes, and all
individual batches. Verification covers 636 application/protocol requests across
ten configurations, nine independent Rack::Lint cases, optimized/sanitized IO
and exhausted-budget probes, and four cancellation processes. Expected failing
responses are checked as failures, not counted as successful throughput.

## Request construction and scatter/gather controls

The next experiment implements two independent controls in the same executable:

- `borrow-keys` caches thirteen immutable CGI/Rack key Strings per server. A
  temporary ordinary Hash establishes canonical String identity, then a server
  root frame keeps those keys alive. Each request still gets a fresh mutable
  environment, fresh mutable value Strings, and separate input/error state.
  Unknown `HTTP_*` names take the ordinary insertion path; attacker-selected
  names cannot grow the cache. No mutable environment or value is pooled.
- `borrow-vectors` sends a nonempty chunk's size, payload, and trailing CRLF with
  `sendmsg` and three vectors. The payload is not copied. Positive partial writes
  advance the vectors; interrupted writes retry unless cancelled. Errors expose
  a prefix and follow the existing cleanup path. All bytes for one yield are
  consumed before the producer resumes; nothing is buffered across yields.
- `borrow-keys-vectors` combines them. `borrow` remains the paired baseline;
  primitive specialization is disabled in all four controls. Existing `heap`
  and `borrow-fast` modes remain available for regression checks.

Headers still commit before body enumeration, and the terminal zero chunk still
follows successful close. Content-Length bodies use the unchanged byte-send path.
Socket-attempt, accepted-byte, and positive-partial-write counters are reset with
warmup and recorded for every native batch. The client independently checks the
accepted-byte total against actual received wire bytes. Counter overhead applies
to all native controls. These are application socket calls, not TCP packet counts.

The C probes retain and mutate one request across another request and forced GC,
check canonical key identity and fresh value/stream identity, and exercise cleanup
with an exhausted work budget through the combined path. A bounded syscall shim
sends real socket bytes while limiting each positive result; all offsets through
chunk framing and binary payload are checked, including EINTR and injected failure.
A real nonblocking socket also verifies a positive partial write followed by
EAGAIN produces exactly a prefix. Network reset, timeout, cancellation, malformed
requests and retained consumers run through optimized and sanitizer configurations.

## Follow-up measurements, 2026-10-11

Six balanced rotations compare the four native controls above and both Ruby
controls, covering **864,000 timed requests plus 72,000 warmup requests**. These
are fresh measurements of the same unchanged application fixture; comparisons
below use the new native borrowing baseline, rather than subtracting historical
runs. The image, CPU 4, concurrency one, connection-close policy and 1 ms p99
budget remain the same.

| Control | Small CPU, µs/request | Small RSS, KiB | 8 KiB CPU, µs/request | 8 KiB RSS, KiB |
| --- | ---: | ---: | ---: | ---: |
| Native borrowing baseline | 54.40 | 548 | 93.58 | 518 |
| + cached keys | 45.90 | 582 | 83.12 | 586 |
| + scatter/gather | 53.54 | 550 | 73.19 | 518 |
| + both | 45.98 | 580 | 62.52 | 586 |
| Ruby, JIT off | 86.80 | 15,974 | 129.99 | 16,466 |
| Ruby, YJIT | 77.21 | 16,544 | 120.89 | 17,000 |

Key caching independently saves **15.6% / 11.2% server CPU** on small/streamed
responses. Scatter/gather independently saves **21.8% streamed CPU**, reducing
socket-send attempts from **eight to four per response** with identical 8322 wire
bytes. Small fixed-length responses still use two sends and do not execute the
vector path; their apparent 1.6% CPU difference has overlapping ranges and is not
an established gain. Combining both saves **15.5% / 33.2% CPU**. The ranges for
these active optimizations do not overlap with their paired baseline. On the
streamed workload, all four native CPU ranges are separated: 93.08–96.56,
82.99–83.54, 72.10–74.09, and 61.55–63.70 µs/request, respectively.

Managed allocations fall from **30.0006 / 30.14 to exactly 19 per request** with
cached keys, about **37% fewer**. Eleven transient key Strings disappear on each
ordinary request; the fractional remainder comes from weak canonical-key
reconstruction under the original GC cadence. Collections per 12,000 requests
fall from **571 / 558 to 374**. Scatter/gather changes neither managed allocation
counts nor collections. All native batches perform one guarded borrowed call per
request, with zero promotions and zero positive partial writes in the timed
loopback workloads; the separate failure probes exercise partial writes.

**This round does not reduce resident memory.** Combining the controls increases
median peak RSS by **32 / 68 KiB**. Key caching alone increases it by **34 / 68 KiB**;
scatter/gather leaves the streamed median unchanged. Accounted managed-heap peaks
stay around 65.5 KiB in all four native controls. The cache adds bounded strong
roots and changes allocation/collection patterns; these measurements do not
identify the allocator-level cause of the larger resident peak. Object counts
must not be presented as process-RAM savings. The controls remain independently
selectable: vector writes provide a streamed CPU gain without the cache's measured
RSS cost.

Combined median p99 latency is **0.333 / 0.358 ms**, versus **0.379 / 0.397 ms** for
the native baseline. Every batch passes the common 1 ms budget; the maximum
observed p99 is **0.605 ms**. Combined median throughput is **3902 / 3457 requests/s**,
versus **3746 / 3148**. The same shared-CPU, closed-loop client limitation applies;
these are not fixed-arrival-rate capacity results. Whole-server CPU is **40.5% /
48.3% below YJIT** in this fixture, but those comparisons include all runtime and
adapter differences and do not establish Rails performance.

Selected [verification](results/owned-http-optimizations-2026-10-11-verify.json)
and [performance samples](results/owned-http-optimizations-2026-10-11-benchmark.json)
record source hashes and hashes of all four optimized/sanitized server/probe
binaries. Verification covers **1316 application/protocol requests across twenty
configurations**, nine Rack::Lint cases, eight cancellation processes, and both
IO/key/partial-write/budget probe builds. ASan leak detection and UBSan report no
failures. The [fresh independent Rails baseline](results/owned-http-optimizations-2026-10-11-rails.json)
passes twelve tests and 48 assertions; it still runs through CRuby. Compiler and
shared-runtime sources are unchanged in this transport follow-up.

## Next experiments

The two controls are independently measured and remain opt-in. The subsequent
[packed String experiment](owned-string-layout.md) removes eleven separate buffer
allocator calls per cache-enabled request and lowers paired peak RSS by 10–14 KiB,
with unchanged managed objects and no established HTTP CPU gain. It also shows a
14.1% resident saving on a retained fixed-String graph and no median resident
saving for a growing graph. Next inspect object-header metadata density before
treating fewer managed objects as a RAM improvement. The remaining
request environment still creates mutable value Strings, containers and IO state;
removing those requires an escape/observation proof and materialization on the
proper boundary, rather than sharing mutable values across requests.

Keep-alive is a separate future control. A load generator on another CPU and
matched arrival-rate/latency constraints are required before making concurrency
or server-capacity claims. Broader Ruby/Rails runtime compatibility remains ahead.

The [shared-runtime regression record](results/owned-http-2026-10-11-regressions.json)
contains 38,512 fresh forwarding comparisons and sixteen native root configurations,
linked against the final runtime, plus the independent Rails baseline's 12 tests
and 48 assertions. The Rails baseline still executes through CRuby.
