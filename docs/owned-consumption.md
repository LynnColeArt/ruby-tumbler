# Response byte accounting and derived body views

The owned runtime now compiles a bounded Ruby body-byte reduction, then fuses it
with a proven pure response producer when only the resulting Integer escapes.
For these fixtures, the fused path returns the count without allocating response
containers or body Strings. Returning the response or one of its constructed
chunks still produces real objects with the original identities and aliases.

This is byte accounting, including a limit on how many chunks are inspected.
It does not deliver bytes, run Rack, implement a streaming body or embedded
server, or execute Rails. The earlier [container milestone](owned-graphs.md)
established graph construction and tracing; this experiment separates the cost
of construction, consumption, and eliminating construction entirely.

## Recognized Ruby and proof

The consumer has two parameters and this semantic shape:

```ruby
def consume(response, limit = 16)
  body = response[2]
  i = 0
  bytes = 0
  while i < body.size && i < limit
    bytes = bytes + body[i].bytesize
    i = i + 1
  end
  bytes
end
```

Recognition infers parameter and local names and accepts `length` in place of
`size`. It requires this operation order and excludes effects inside the loop.
A separately compiled renamed class verifies these facts, including rejection
of a consumer that invokes a callback. This is a narrow semantic pattern, not
general loop, escape, or collection inference.

The native consumer checks an Array response, its Array body, and a small Integer
limit. It inspects only the visited chunks: an unread nil chunk must not raise
a `bytesize` error. Zero and negative limits still execute the original body-size
dependency check. More than 2,048 visited chunks, a non-String visited chunk,
other receiver types, large Integers, and possible accumulator overflow select
the bytecode body before effects. Supported Hash lookup remains available there.
String slicing and Integer bit indexing are outside this runtime's current
indexed-operation domain and report `TumblerUnsupportedOperand` explicitly.

Fusion recognizes a terminal composition such as
`consume(response(value), limit)`. The producer must already satisfy the bounded
straight-line native graph proof. Its body Strings are then represented as
ordered fragment lists referencing the input and pooled literals. The compiler
substitutes these derived views into the scalar consumer and uses fragment
lengths directly, removing concatenation, byte copying, and graph construction.
Decimal conversions in headers are permitted by the graph proof but are not
supported as virtual body chunks. Fragment lists are limited to 64 entries.

All transitive method and core-operation dependencies remain guarded, including
operations whose results the scalar consumer discards. A private header
`Integer#to_s` still raises when the consumer limit is zero. Length bounds are
checked for all virtual body chunks, including unconsumed ones. Replacement,
removal, visibility changes, or supported operator replacement invalidate cached
proofs and select current bytecode execution. Restoring a method allows a fresh
proof. Root visibility and arity are checked separately at every invocation.

The candidate interface returns success, pure fallback, or error. Fallback can
occur after reading values but before allocation, callbacks, or published writes;
there is no replay of effects. An effectful outer caller stays in bytecode and can
invoke the fused method after its callback, using the current mutated input.

These proofs use the owned runtime's existing bounded domain: one receiver,
reviewed primitives, byte Strings, and no user-defined classes, finalizers,
allocation reflection, or general exception unwinding. Eliminating allocations
does not establish equivalence under allocation failure. These are explicit
compatibility limits, not a claim about arbitrary Ruby response producers.

## Identity, retention, and controls

The multi-chunk producer returns two separately rendered Strings, the original
input String, and an empty literal. A constructed chunk returned to the caller
retains its fresh identity. The input chunk aliases the input. The actual response
graph remains materialized whenever it is returned or saved.

Sanitized lifetime tests retain the input and one constructed chunk, drop the
response, and collect. Exactly those two extra objects survive above the literal
baseline. Releasing both handles restores the exact baseline owned heap bytes.
The corpus also changes retained chunks, freezes them, uses cyclic bodies, forces
collection, and verifies that callback mutation is observed once without replay.

| Mode | Producer | Consumer | Terminal composition |
| --- | --- | --- | --- |
| `generic` | Bytecode | Bytecode | Real response |
| `consume-vm` | Native graph and String callees | Bytecode | Real response |
| `materialized` | Native graph and String callees | Native reduction | Real response |
| `native` | Native graph when returned | Native reduction | Derived body view when proved |

The single-chunk fixture allocates eight managed objects in fully generic
execution, five with native String/graph construction, and zero when fused.
The multi-chunk fixture allocates eleven, five, and zero respectively. Reading a
retained body allocates zero in every mode. The native retained-body consumer
also removes its VM instructions; it does not remove objects already retained by
the caller. `leaf`, `uncached`, and `inline` remain additional verification modes.

## Measured work removed

The run has **144 fresh-process samples**: six scenarios, six modes, four rotating
repetitions. Median process CPU seconds per batch are below. CPU/wall ranges,
checksums, allocations, collection counters, RSS, and owned heap bytes are in the
[timing record](results/owned-consumption-2026-10-05-benchmark.json).

| Workload | Calls | Bytecode | Native producer, VM consumer | Native producer and consumer | Fused | Ruby, JIT off | Ruby, YJIT |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| One chunk, 64 input bytes | 1,000,000 | 2.154909 | 1.370344 | 1.206046 | 0.013309 | 0.740706 | 0.515332 |
| One chunk, 8,192 input bytes | 100,000 | 1.600630 | 0.708897 | 0.682158 | 0.002045 | 1.339001 | 1.293500 |
| Four chunks, 64 input bytes | 500,000 | 1.419069 | 0.768560 | 0.565352 | 0.012324 | 0.540482 | 0.332824 |
| Four chunks, 8,192 input bytes | 100,000 | 2.246789 | 1.097555 | 1.032470 | 0.003667 | 2.702550 | 2.488394 |
| Four chunks, limit zero, 8,192 bytes | 100,000 | 2.148270 | 1.077208 | 1.065719 | 0.002299 | 2.633602 | 2.512078 |
| String identity, 64 bytes | 5,000,000 | 0.089650 | 0.043559 | 0.043146 | 0.045219 | 0.912421 | 0.527851 |

Adding the native consumer to the same native producer reduces median CPU by
about **12%** for the small single-chunk fixture and **26%** for the small
multi-chunk fixture. Their four-run CPU ranges do not overlap. Large copying
workloads show smaller consumer benefits; the single-chunk ranges overlap.
This comparison uses the same C driver and retains the same five result objects.

Fusion reduces the small single-chunk median from 1.206046 to 0.013309 seconds,
about **91x**, while eliminating all five per-call managed allocations and all
timed collections. The gain comes from avoiding construction and copying when
only lengths are needed. It is not a faster byte-delivery rate. Large fused
batches are only a few milliseconds, so their ratios are especially sensitive
to the driver floor and shared-host variation.

For the small single-chunk batch, median peak RSS changes from 238 to 210 KiB.
The materialized path reaches roughly 65 KiB of accounted owned heap, whereas
the fused path stays at its 1,671-byte literal/input baseline. Those quantities
exclude allocator metadata and process resources. Physical layout differs from
CRuby, and the bounded executable omits most Ruby/Rails facilities. They do not
establish a compatible application's process-memory saving.

Every variant has an identical result checksum for each scenario. Owned variants
share the C driver, while Ruby uses its own outer loop and `Method#call`. Identity
controls expose different driver floors; do not subtract those timings or label
Ruby ratios as isolated compiler gains. Input-token allocation, startup,
compilation, and reporting are outside the measured region. Warmup is 2,000 calls,
CPU affinity is 4, and the host is shared. The container pins CRuby 4.0.7,
Prism 1.8.1, and LLVM/Clang 22.1.3; the image ID is preserved in each report.

## Verification and next boundary

The [consumer verification](results/owned-consumption-2026-10-05-verify.json)
contains **41,216 differential comparisons** across seven modes and optimized
and ASan/UBSan builds. Both CRuby JIT settings agree on the oracle corpus. The
[renamed-shape record](results/owned-consumption-shapes-2026-10-05-verify.json)
adds **128 comparisons** and checks effect/escape rejection. Existing
[runtime regressions](results/owned-consumption-base-2026-10-05-verify.json)
contribute **13,040** and
[graph regressions](results/owned-consumption-graphs-2026-10-05-verify.json)
contribute **6,670**: **61,054 total comparisons**, plus allocation, lifetime,
invalidation, primitive-root, Rack-host-data, and sanitizer capability contracts.
Reports preserve the exact source hashes. Historical measurements remain separate.

```sh
python3 tools/owned_runtime.py build
python3 tools/owned_runtime.py verify --cpu 4
python3 tools/owned_graphs.py verify --cpu 4
python3 tools/owned_consumption.py verify --cpu 4
python3 tools/owned_consumption_shapes.py
python3 tools/owned_consumption.py benchmark --cpu 4 --repeat 4
```

The subsequent [output-writer experiment](owned-writer.md) now requires actual
bytes in a retained destination, comparing ordinary materialized production with
direct fragment writes and preserving aliases, partial writes, cancellation, and
destination lifetime. It distinguishes output work from this cheaper scalar
query. Ruby-defined
closures, exception unwinding, richer class/method lookup, and the production
Rails corpus remain gates before claiming a compatible Rack executor.
