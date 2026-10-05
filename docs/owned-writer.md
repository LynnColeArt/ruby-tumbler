# Retained output buffers and fused fragment writes

The compiler-owned runtime now writes actual response body bytes into an existing
mutable String. A native writer can consume a real retained response; a fused
producer/writer can instead copy derived fragments directly into the destination,
eliminating the temporary response graph and its rendered Strings. Ruby source
stays unchanged, and the destination keeps its identity.

The earlier [byte-counting experiment](owned-consumption.md) could avoid byte
construction entirely. This experiment requires output bytes. It remains an
in-memory component: no network delivery, Rack executor, streaming-body protocol,
embedded server, Rails execution, backpressure, or request-latency claim follows.

## Execution and effect boundary

The recognized writer has this bounded semantic shape; method, parameter, and
local names are inferred, and `size` or `length` is accepted:

```ruby
def emit(packet, destination, cap = 16)
  entries = packet[2]
  cursor = 0
  while cursor < entries.length && cursor < cap
    destination << entries[cursor]
    cursor = cursor + 1
  end
  destination
end
```

Native entry checks the response/body Arrays, String destination, small Integer
limit, mutability, and at most 2,048 visited chunks. It verifies that all visited
chunks are Strings before writing anything. A bad later chunk selects the
interpreter at entry; the interpreter then commits earlier writes and raises at
the original failing append. Unread bad chunks are ignored. Other destination
types, large limits, and unsupported shapes use current bytecode execution.
Array destinations and body/destination aliasing have explicit fallback controls.

Once writing begins, the native candidate can return success or error, never
restart its bytecode body. Rooted arguments keep the response and future chunks
alive during buffer growth. Each append validates its inputs and acquires capacity
before changing the destination's length. Cancellation is checked between chunks.
An error preserves earlier committed appends; there is no replay or rollback.

Fusion recognizes a terminal composition such as
`emit(parts(value), destination, limit)`. It reuses the proven pure producer's
fragment plans, validates all produced body lengths before writing, and copies
each consumed virtual chunk in one append operation. Transitive method/core
dependencies include header conversions even when their results are discarded.
Making the header conversion private still raises before a destination write,
including at limit zero. Writer replacement/removal, visibility, changed String
append/concatenation, and changed arithmetic invalidate proofs as appropriate.
Restoration permits a new proof. Effectful outer callers remain in the interpreter
and can enter a freshly checked fused suffix after a callback.

## Snapshots and aliases

Ruby constructs the response before the consumer starts writing. In the
multi-chunk fixture, two rendered Strings capture the original input, while a
separate chunk aliases the input itself. If the destination is also that input,
the aliased chunk sees earlier writes but the rendered chunks keep their original
bytes. Fusing every occurrence against a changing destination would be wrong.

The fused path rejects destination/input aliasing before effects and retains real
producer snapshots through the ordinary path. It also rejects any destination
that appears in a fragment plan. In this bounded heap, distinct String objects
own independent byte buffers; shared backing storage and general Ruby object
alias inference are not implemented. Materialized native writes still handle
self-append correctly: length is captured before growth, and source pointers are
read again afterward. A multi-fragment C caller with an aliased destination gets
one rooted snapshot before mutation.

Returning or retaining a response continues to construct real objects. A writer
with a callback inside the loop stays in bytecode. Tests observe the destination
after a callback raises, establishing that its earlier write remains visible.

## String capacity and memory

String storage now tracks capacity inside the existing object union; the pinned
64-bit object header remains 64 bytes. Growth uses geometric spare capacity and
accounts for the full buffer, including the terminator. Owner/source roots are
published before growth can collect. `clear` sets the length to zero and keeps
capacity; controlled replacement installs an exact-sized buffer and updates the
accounting. Primitive growth, single/multiple self-aliases, future retained chunks,
and callback replacement are exercised under ASan/UBSan and forced collection.

The runtime implements String `<<` and `clear` in both execution paths. Integer
append encodes one UTF-8 codepoint, with tested invalid-range and surrogate
rejection. Argument conversion/range checks precede frozen-destination failure,
matching the tested Ruby ordering. Arbitrary `to_str` coercion, other encodings,
String subclasses, and general Ruby objects remain outside this owned runtime.
Integer `<<` means bit shifting in Ruby and is explicitly unsupported here; it
must not masquerade as a missing method or String append.

Removing managed objects does not remove destination storage. A reused independent
buffer writes with zero new managed objects and no further buffer growth after
capacity is established. A fresh output still allocates one String and grows its
buffer. Clearing a large retained buffer can keep substantial spare capacity;
that trades allocation churn for retention and needs a future trimming policy.
Allocation-failure equivalence and allocation reflection remain outside the
existing bounded domain.

## Independent controls and verification

| Mode | Producer | Writer | Terminal composition |
| --- | --- | --- | --- |
| `generic` | Bytecode | Bytecode | Real graph and Strings |
| `consume-vm` | Native graph/String callees | Bytecode | Real graph and Strings |
| `materialized` | Native graph/String callees | Native loop | Real graph and Strings |
| `native` | Native when its values escape | Native loop | Direct fragments when independent |

Writing the multi-chunk fixture into an existing independent destination allocates
eleven managed objects in generic execution, five with native materialization,
and zero with fusion. The aliased native case retains five allocations and uses
the materialized writer. Exact bytes, destination identity, freezing, partial
limits, malformed chunks, source/destination mutations, operator changes, method
installation/removal, empty bodies, and callback errors are compared with CRuby
4.0.7 with YJIT disabled and enabled.

The writer corpus contributes **69,230 differential comparisons** across seven
modes and both optimized and sanitizer builds. Separate contracts verify
allocation deltas, capacity reuse, and retained lifetimes. Retaining a fresh output
keeps exactly one extra owned object after collection; clearing it retains its
accounted capacity, and dropping it restores the exact literal-only baseline.
A C probe holds allocating primitive inputs only on the stack and also interrupts
the generated native writer with a real signal. Its committed output is verified
as a complete chunk prefix, retained through collection, with no remaining root
frames. Sanitizer runs enable leak detection.

## Measurement protocol

The benchmark compares fresh outputs, cleared/reused destinations, growing output,
and a partial large response. An identity control exposes driver floors. It uses
four rotating repetitions of six implementations across seven scenarios, for
168 fresh-process samples. Input sizes are 64 and 8,192 bytes; the four-chunk output
is three input copies plus 18 literal bytes. Growing output is bounded at
4,200,000 bytes.

CPU timing includes execution and a shared length/end-byte checksum in all owned
modes. A full final-output FNV-1a hash and byte length must also match all variants;
that scan is outside timing. Differential verification compares exact output bytes
throughout the corpus. Ruby timing uses its own outer loop and `Method#call`, so
Ruby ratios are complete fixture comparisons, not isolated compiler gains.
Memory is sampled before the full-output hash; warmup is included in peak RSS.
Warmup performs 2,000 calls, then clears an external destination before timing.
Owned buffers keep the capacity established by warmup. Compilation, process
startup, token creation, final hashing, and reporting are outside the timed region.

The container pins CRuby 4.0.7, Prism 1.8.1, and LLVM/Clang 22.1.3. CPU affinity is
4 on a shared host. Owned byte accounting includes spare capacity but excludes
allocator metadata and process resources. CRuby's object layouts and buffer policy
differ, and this binary omits most Ruby/Rails facilities. Do not infer compatible
application RAM or HTTP throughput from its component RSS.

## Measured costs

Median process CPU seconds per batch follow. The
[timing record](results/owned-writer-2026-10-05-benchmark.json) preserves every
sample, CPU/wall ranges, exact final byte hashes, managed allocations, written
byte counts, growth counts, collections, RSS, and retained owned bytes.

| Workload | Calls | Bytecode | Native producer, VM writer | Native producer and writer | Fused | Ruby, JIT off | Ruby, YJIT |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Fresh, 64 input bytes | 400,000 | 1.360682 | 0.766327 | 0.623522 | 0.390517 | 0.637858 | 0.480966 |
| Fresh, 8,192 input bytes | 30,000 | 1.518188 | 0.959563 | 0.932625 | 0.590535 | 1.065892 | 1.061180 |
| Reused, 64 input bytes | 400,000 | 0.975675 | 0.564814 | 0.429123 | 0.058435 | 0.485385 | 0.364370 |
| Reused, 8,192 input bytes | 30,000 | 0.899963 | 0.232848 | 0.218800 | 0.024761 | 1.610408 | 1.564513 |
| Growing, 64 input bytes | 20,000 | 0.047647 | 0.024244 | 0.017443 | 0.003962 | 0.022393 | 0.019887 |
| Reused, first chunk only, 8,192 bytes | 30,000 | 0.630265 | 0.109056 | 0.103629 | 0.006493 | 0.986121 | 1.000530 |
| String identity, 64 bytes | 2,000,000 | 0.031886 | 0.016477 | 0.016205 | 0.016805 | 0.326086 | 0.193990 |

Adding native writer execution to the same native producer reduces median CPU
about **24%** on the small reused fixture and **19%** on the small fresh fixture.
The large fresh control changes little and its CPU ranges overlap. These controls
keep the same graph and String allocations and isolate loop execution from fusion.

Against the materialized native producer/writer, fusion uses **7.34x less CPU**
for small reused output and **8.84x less** for large reused output, eliminating all
five per-call temporary managed objects. The large reused batch writes
**737,820,000 bytes** in both variants. No buffer growth occurs in either reused
variant after warmup. Fresh output still allocates and grows a destination on
every call: allocations fall from six to one and median CPU improves **1.58–1.60x**.
Destination allocation, growth, and collection remain substantial costs there.
The selected fused/materialized CPU ranges do not overlap in these cases.

Growing output uses **4.40x less CPU** and removes 100,000 temporary objects per
batch. Both variants perform three timed capacity growths and retain the same
**4,850,422 accounted heap bytes** after final collection, including the
4,200,000-byte output and its spare capacity. The materialized variant's peak
accounted heap is **9,410,182 bytes** versus **4,850,422** fused, about **48% lower**.
Temporary objects accumulate between collections as the collector threshold grows
with the live output. Fusion removes that pressure. Median peak RSS falls from
**10,112 to 4,280 KiB** in this bounded component, about **58%**. This is a transient
memory improvement; it does not reduce the storage required to retain the output.

Small fresh output reaches about 65 KiB of accounted heap in both variants despite
fewer allocations, and its RSS changes only from 248 to 228 KiB. Large fresh output
reduces peak accounted heap from 149,441 to 115,704 bytes, while both retain 41,694
bytes after collection. Fewer temporary objects improve CPU but do not guarantee
an equally large process-memory reduction for every destination lifetime.

The partial large case improves by about 16x against materialized native execution
because unconsumed rendered chunks need only their length checks, while the first
chunk's bytes are still copied. Its fused batches last only 6–7 ms, making the
ratio sensitive to driver overhead and shared-host variation. The identity floor
and differing Ruby driver prohibit interpreting the much larger Ruby ratios as
compiler-only gains. There are no new Rails or HTTP measurements here.

The [writer verification record](results/owned-writer-2026-10-05-verify.json)
preserves the new corpus and primitive contracts. Updated
[base runtime](results/owned-writer-base-2026-10-05-verify.json),
[graph](results/owned-writer-graphs-2026-10-05-verify.json),
[byte-counting](results/owned-writer-consumption-2026-10-05-verify.json), and
[renamed-shape](results/owned-writer-shapes-2026-10-05-verify.json) regressions add
13,040, 6,670, 41,216, and 128 comparisons respectively, for **130,284 total**.
Reports include the immutable image ID and exact source hashes. Historical
measurements remain separate.

## Reproduction and next boundary

```sh
python3 tools/owned_writer.py build
python3 tools/owned_writer.py verify --cpu 4
python3 tools/owned_writer.py benchmark --cpu 4 --repeat 4
python3 tools/owned_runtime.py build
python3 tools/owned_runtime.py verify --cpu 4
python3 tools/owned_graphs.py verify --cpu 4
python3 tools/owned_consumption.py verify --cpu 4
python3 tools/owned_consumption_shapes.py
```

The subsequent [closure/unwind milestone](owned-closures.md) now verifies
Ruby-defined lambdas, shared captured bindings, and reviewed rescue/ensure
across native writers. Its effect ordering, exact roots, and partial-output
contracts carry this work forward. Escape analysis for short-lived closures
and a representative Rack body are next. Keep the production Rails corpus as
the application gate; richer class lookup, encodings, native extensions, and
I/O remain required compatibility work.
