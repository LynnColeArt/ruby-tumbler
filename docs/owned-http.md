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

## Next experiments

The transport milestone is complete within the stated scope. The current request
path still allocates about 30 managed objects and uses linear Hash lookup and
heap scans for canonical String keys. Measure request-environment construction
independently; cache immutable CGI key objects with correct rooting and identity,
and preserve mutable/retained environment values. Do not assume a whole environment
cannot escape merely because a profile sees no retention.

Separately test scatter/gather writes and keep-alive against identical native
transport controls. The current chunk writer uses separate sends for the length,
bytes, and CRLF; batch those without copying payloads, replaying partial sends,
or changing callback/close/error order. A load generator on another CPU and
matched arrival-rate/latency constraints are required before making concurrency
or server-capacity claims. These are proposed experiments, not implemented gains.

The [shared-runtime regression record](results/owned-http-2026-10-11-regressions.json)
contains 38,512 fresh forwarding comparisons and sixteen native root configurations,
linked against the final runtime, plus the independent Rails baseline's 12 tests
and 48 assertions. The Rails baseline still executes through CRuby.
