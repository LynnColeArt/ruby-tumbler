# Block delivery and a Rack body boundary

The owned runtime now executes positional call-site blocks, `yield`, named
`&block` parameters/forwarding, `block_given?`, and built-in `Array#each`.
A compiled body fixture delivers real chunks, preserves partial writes and
failure ordering, and releases its resource through ordinary `ensure`/`close`.
A proof removes the block/captured-cell allocations for direct, nonescaping
`Array#each` blocks. Ruby syntax and parsing stay unchanged.

This remains a bounded runtime experiment. The native fixture exposes
`each(resource, ...)` and `close(resource, ...)`; a Ruby host adapter presents
Rack's zero-argument body interface. General instance objects, a native Rack
application, an HTTP server, and Rails execution are not implemented here.

## Calling convention and lifetime

Methods receive a separate rooted block value, not an extra positional argument.
Plain blocks currently support zero or one positional parameter: missing values
become nil and extra values are ignored. Lambdas retain strict arity. Named
`&block` parameters can be returned, captured, and forwarded; genuine escaping
blocks retain shared heap cells. A closure stores its enclosing method's block,
so `yield` and `block_given?` retain their lexical meaning after the creator
returns. A missing block raises LocalJumpError when a yield is actually reached.

The builtin Array iterator reloads length and element storage after each
callback. Appending, clearing, replacing entries, and retaining shared chunks
therefore preserve Ruby's iteration behavior. Internal iteration does not dispatch
Array#[] or Array#length. Entry checks preserve Array#each visibility; arbitrary
replacement implementations and blockless enumerators remain unsupported.

The alternate bytecode table expands a direct syntactic Array#each block only
when it contains no nested closure. Exact Array/builtin visibility checks occur
at iterator entry. Own block locals get fresh compiler names and reset per
invocation; captured reads/writes use the caller's live bindings. Logical block
depth and rescue/ensure boundaries are preserved. The original heap-block path
is independently executable with `heap-closures`; expansion-budget rejection
keeps it as the fallback. Nested blocks and blocks passed to application methods
retain their current heap representation.

A native host callback can retain a managed value; GC traces that edge and roots
its receiver and delivery arguments across host code. Its metadata lives in an
inline payload specific to that callback kind, keeping the common object header
unchanged. The caller owns the lifetime of unmanaged callback context pointers.

## Streaming protocol

The test adapter invokes compiled enumeration and receives one chunk at a time.
The native producer waits for an acknowledgement before advancing. Ruby runs
Rack 3.2.4's actual lint wrapper and consumer block; its failure acknowledgement
unwinds the native enumerator, and the original Ruby exception is re-raised at the
host boundary. Server-side Ruby `ensure` then invokes compiled close. Native
producer errors and close errors follow the same ordering; a close failure can
replace a pending delivery failure.

The body fixture logs iteration start/end, attempted delivery indexes, and close. It drops
its chunk-storage edge before a possible close error. Its close method is
idempotent by application design; the compiler still executes each close call.
Discarded bodies release resources without being enumerated. Empty Strings are
real delivery events, and invalid non-String chunks are rejected by Rack lint.
The transport copies String bytes into Ruby and does not share object identity
between runtimes. Native alias/retention tests cover that property separately.

## Verification

**318,860 differential comparisons** pass: 66,832 new streaming comparisons
(4,177 operations × eight modes × two builds) plus 252,028 prior comparisons.
**1,160 Rack lint cases**, the native cancellation/root probe, **437 CRuby
frontend checks**, and the Rails app's **12 tests / 48 assertions** also pass.

- [Streaming corpus, allocation contracts, Rack cases, and native roots](results/owned-stream-2026-10-05-verify.json)
- [Base runtime](results/owned-stream-base-2026-10-05-verify.json)
- [Local escape analysis](results/owned-stream-escape-2026-10-05-verify.json)
- [Closures and unwinding](results/owned-stream-closures-2026-10-05-verify.json)
- [Output writers](results/owned-stream-writer-2026-10-05-verify.json)
- [Shared graphs](results/owned-stream-graphs-2026-10-05-verify.json)
- [Consumption](results/owned-stream-consumption-2026-10-05-verify.json)
- [Recognition shapes](results/owned-stream-shapes-2026-10-05-verify.json)
- [Shared CRuby frontend](results/owned-stream-cruby-2026-10-05-verify.json)
- [Rails upstream regression](results/owned-stream-rails-2026-10-05-verify.json)

The corpus covers binary/Unicode/empty/frozen values, producer/consumer/close
failures, mutating and collecting callbacks, shared retained chunks, array
mutation, block-local reset, lenient/strict arity, lexical yield, escaped blocks,
method replacement, visibility, and private internal container operations.
Optimized and ASan/UBSan builds run all eight owned modes against CRuby 4.0.7
with YJIT off/on. Leak detection remains enabled.

A native C probe cancels after the first delivered chunk while forcing GC. Both
heap and expanded blocks run close once, release the source storage, restore all
root/frame/cleanup depths, and keep the received chunk alive through the traced
host-callback edge. Dropping those roots reclaims the remaining graph.
Nonlocal `break`/`next`/`return`, autosplat/multiple block parameters, and unsupported
parameter forms reject compilation. Exception objects, general block control flow,
Enumerator, and arbitrary `to_proc` conversion remain future work.

The new coverage corrected two oracle/probe assumptions: the Ruby harness now
resolves its command before changing Array#[] visibility and forwards blocks
through restored core wrappers. The SIGINT probe acknowledges request dispatch
instead of inferring it from a wall-clock delay. Historical result records remain
unchanged; the links below identify this milestone's exact sources and image.

## Measurements

| Scenario | Calls | Heap blocks CPU | Expanded CPU | Heap/expanded | Ruby off CPU | Ruby YJIT CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| small | 400,000 | 1.892575 s | 1.881707 s | 1.01x | 0.542435 s | 0.254556 s |
| large | 60,000 | 0.347972 s | 0.241555 s | 1.44x | 1.168913 s | 1.100267 s |
| producer-failure | 400,000 | 1.451583 s | 1.498392 s | 0.97x | 0.731195 s | 0.574445 s |

Table entries are median process CPU times. Expansion uses **1.44x less CPU** in
the large-body case. Small-body medians differ by less than 1%, with overlapping
sample ranges. The producer-failure case uses **3.2% more CPU**. Thus allocation
removal alone is not a general CPU win. The small expanded case still uses about
7.4x Ruby/YJIT's CPU; the failure case uses about 2.6x. The large owned case is
faster in these recorded samples, but the Ruby driver and runtime differ.

All three owned scenarios reduce **11 allocations to 6 per call** (45%): four
captured binding cells and the Array iterator block disappear. The block passed
to the application body method still needs three cells and a closure; the other
two objects are body/resource Arrays. Ordinary Ruby allocates about two objects
per successful call and four in the failed case, plus fixed harness bookkeeping.
That remaining gap is a concrete target for interprocedural escape analysis.

Timed collections fall from 5,633 to 3,100 in the small/failed cases and from
1,363 to 749 in the large case. Peak accounted heap changes by only 40–64 bytes
around a 65 KiB collection threshold. Retained heap is identical: 1,404 bytes for
small/failed and 25,788 for large. Median RSS falls 8–10 KiB in small/failed but
rises 18 KiB in large. There is no consistent process-memory saving.

The [measurement record](results/owned-stream-2026-10-05-benchmark.json) preserves
all 48 samples, input sizes, output verification, runtime versions, source hashes,
and the immutable image ID. These remain prototype controls; the measurements
do not establish general profitability or Ruby/Rails replacement performance.

The timing fixture clears/reuses a String destination, enumerates three chunks
(including an empty one), writes actual bytes, closes the resource, and returns
the destination. The failed case stops before its second chunk and writes its
reviewed rescue suffix. Heap and expanded variants use the same C driver and
native candidates; their difference is the proven Array iterator block expansion.
CRuby off/YJIT controls use the same Ruby fixture with a different driver.

Measurements use CPU 4 on a shared host, four rotated repetitions in fresh
processes, and 2,000 warmup calls. Timed checksums and complete final FNV-1a byte
hashes agree across controls. Warmup contributes to peak RSS, cleared destination
Strings retain capacity, and VM frame slots remain conservatively rooted.
These are in-memory component measurements, not HTTP or Rails performance.

## Reproduction and next experiment

```sh
python3 tools/owned_stream.py build
python3 tools/owned_stream.py verify --cpu 4
python3 tools/owned_stream.py benchmark --cpu 4 --repeat 4
```

The subsequent [guarded application-block experiment](owned-blocks.md) implements
the next proof and measures it against a separate heap-application-block control.
The original next experiment was to prove whether a block passed to a known compiled body method can remain in
its caller frame too. That requires a callee escape/effect summary, guarded
method lookup, and a heap path for replacement methods that retain the block.
Use the same streaming/failure/retention corpus to prevent replay or dangling
captures. General instance-object dispatch and an embedded server follow those
proofs; preserve the existing Rails baseline throughout.
