# Appending virtual String regions to an existing destination

Implemented October 4, 2026, following the [output-buffer experiment](output-buffer.md).
The class compiler can now eliminate a terminal region's temporary Strings and
copy its pieces directly into an existing plain String. The destination retains
its identity. This experiment extends the representation boundary from returning
a fresh String to committing bytes into a live destination.

```ruby
def row(callback, output, left, right)
  callback.call(output, left)
  header = "[#{left}]"
  body = "(#{right})"
  combined = header + body
  output << combined
end
```

The original allocates three intermediate String objects, then copies the final
one into `output`. The fused suffix allocates none of those objects and copies the
final pieces once into the destination. Storage growth can still allocate native
memory. There is no Ruby descriptor object, arena, replacement collector, or
syntax change. Compilation is explicitly enabled with `TUMBLER_STRING_SINK=1`;
the default remains disabled.

## Proof and commit boundary

The existing bounded `DeferredStrings` plan now recognizes a terminal public
`<<` send with one argument and a local destination. The destination must remain
a borrowed value; a fresh virtual destination is rejected. The appended result
must be fresh, with at least one original construction. `Continuation` supplies
live rooted locals after the committed prefix. All original constructions,
including discarded ones, remain part of the guard plan. Locals assigned in the
terminal suffix cannot have subsequent observers inside this supported region.

The runtime requires an exact mutable plain String destination, exact plain
String atoms, one shared nondummy encoding, valid/ASCII code ranges, public
built-in String `<<`, and public built-in String `+` when used by the plan.
An atom equal to the destination is rejected. This preserves snapshots when the
input aliases the output. Distinct Strings sharing storage remain supported:
CRuby's public mutation API makes the destination independent before copying.
Subclasses, singleton methods, frozen buffers, altered visibility, custom
conversions, invalid bytes, and mixed encodings use the original generic suffix.
The callback is never replayed.

Every speculative rejection occurs before destination preparation. The runtime
then uses public `rb_str_capacity`, `rb_str_modify`, and `rb_str_modify_expand`
APIs. Capacity grows geometrically when needed and is retained when adequate;
exact-size resizing on every row would undermine a growing-page workload.
Preparation can allocate or raise and begins the commit boundary. No later path
returns `Qundef`. Input VALUEs and the destination remain rooted/pinned. Byte
pointers are acquired after preparation; copying, length publication, and code
range publication contain no Ruby callbacks or allocating operations.

Earlier visible appends stay in the generic prefix. In `visible`, the callback
observes the opening `<` before the fused suffix. If the callback freezes the
destination or raises, that earlier write remains visible. Pre-callback String
snapshots remain real and rooted: `snapshot` eliminates its three suffix Strings
but retains its earlier saved fragment. Custom conversions that mutate the
output, yield, collect, throw, or raise execute once in Ruby.

Bounds remain 32 candidate cuts, 16 live inputs, 64 statements/atoms/constructions,
and 16 pieces per construction. Existing native-frame, reflection/tracing,
refinement, Fiber/Ractor, and pinned-runtime restrictions still apply; see
[String-returning continuations](materialized-continuations.md). ObjectSpace,
allocation tracing, finalizer timing, and allocation-failure timing remain outside
the optimized String contract. The region cannot cross arbitrary effects or
continue into later code. `TUMBLER_DISABLE_STRING_MATERIALIZATION=1` also suppresses
this terminal String plan; `nosink` leaves existing specialization enabled while
omitting the new opt-in flag.

The semantic report records the destination expression and original virtual
constructions under the continuation's `materialized_string` plan, with consumer
`append`. `continuation_appended` counts successful commits separately from
`continuation_materialized`; fallbacks share the existing checkpoint counter.

## Verification

There are 5,372 focused checks with YJIT and 5,372 without it, across native,
`nosink`, shared specialization disabled, per-slot registered roots, and uncached
literal controls. Coverage includes randomized bytes/encodings, destination and
input mutation, shared storage, destination aliasing, frozen buffers, subclasses,
singletons, discarded failing constructions, public/private method changes
inside callbacks, prefix-visible writes, conversion exceptions/throw, GC stress,
compaction, two yielding threads, root cleanup, identity, and allocations.

String-returning/scalar/kernel regressions add 8,580 checks, including the new flag
being enabled while a fresh-String-returning method stays a returning consumer.
Shared compiler/class/Rails regressions add 2,898 checks and the upstream fixture's
12 tests / 48 assertions. The milestone passes **22,222 checks**, plus that upstream
suite. Full existing HTTP functional responses match between Ruby and the prior
compiled Rails slice. The new sink is not installed in those Rails routes.

## Measurement scope

Component comparisons use four fresh-process repetitions with four modes rotated
through every position: original Ruby, `nosink`, native, and `pieces`. `pieces` is
a manually rewritten Ruby reference that appends the pieces directly. It matches
bytes for these fixed plain-String inputs, but is not a proposed general Ruby
rewrite: arbitrary conversions or overridden methods can observe its several
appends. It helps distinguish the value of eliminating representations from the
relative cost of native entry and guards.

Small inputs are eight bytes each with 500,000 calls; all other cases use 8,192
bytes per input with 100,000 calls. Warmup is 2,000 calls; concurrency is one,
verified CPU affinity is CPU 4, shared with the host. Code ranges are warmed.
The small, large, and snapshot cases clear/reuse one destination per call;
in pinned CRuby, `clear` discards backing storage, so they reuse Ruby identity
rather than preallocated byte capacity. Native storage allocations remain real;
snapshot retains its pre-callback fragment. Growing appends 100 rows before
clearing, ending at 1,638,800 output bytes. Fresh creates a new destination per
call. Warmup checks identity and bytes, and every timed sample verifies its final
complete output. Peak RSS includes boot and warmup; post-GC RSS retains the live
inputs, expected output, and final destination. Lower temporary object counts
alone do not establish lower resident memory.

## CPU, allocations, and process memory

Median process CPU seconds, with all original output bytes constructed:

| JIT | Case | Ruby | `nosink` | Native | Manual Ruby pieces | Ruby / native |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| YJIT | Small | 0.2279 | 0.2887 | 0.1733 | 0.1024 | 1.32x |
| YJIT | Large | 3.2577 | 3.1276 | 0.1487 | 1.6847 | 21.90x |
| YJIT | Snapshot | 3.2748 | 3.3492 | 0.6841 | 2.2115 | 4.79x |
| YJIT | Growing | 2.3676 | 2.3496 | 0.9077 | 0.8842 | 2.61x |
| YJIT | Fresh | 3.5309 | 3.6184 | 1.0279 | 1.4118 | 3.44x |
| Off | Small | 0.2396 | 0.3071 | 0.1889 | 0.1117 | 1.27x |
| Off | Large | 3.1955 | 3.3629 | 0.1300 | 1.6720 | 24.59x |
| Off | Snapshot | 3.1906 | 3.2477 | 0.6717 | 2.1987 | 4.75x |
| Off | Growing | 2.4339 | 2.3105 | 0.8588 | 0.8295 | 2.83x |
| Off | Fresh | 3.4571 | 3.4810 | 1.0039 | 1.3973 | 3.44x |

The small/growing manual Ruby reference beats native with YJIT by about 41% and
2.6% respectively. A native entry is still costly for small work. Larger-region
fusion improves the original source without requiring that manual rewrite.
The 21.90x large YJIT ratio is specific to a repeatedly cleared destination and
zero temporary Ruby objects; the growing and fresh cases give much smaller
2.61x and 3.44x gains. These are component CPU measurements, not Rails throughput.

Per-call temporary String counts fall from three to zero for row/growing, four
to one for snapshot. Fresh adds one destination String in every mode, falling
from four total per call to one. The manual reference matches native object
counts. Each timing sample includes 11 instrumentation objects. No native byte
storage allocation count or collector scheduling equivalence is claimed.

| JIT | Case | Post-GC RSS KiB, Ruby / native | Peak RSS KiB, Ruby / native |
| --- | --- | ---: | ---: |
| YJIT | Small | 15,732 / 15,954 | 15,766 / 15,972 |
| YJIT | Large | 15,980 / 15,912 | 84,980 / 15,912 |
| YJIT | Snapshot | 16,148 / 16,092 | 81,314 / 65,552 |
| YJIT | Growing | 19,180 / 19,162 | 87,542 / 19,162 |
| YJIT | Fresh | 16,572 / 16,328 | 78,344 / 90,800 |
| Off | Small | 15,146 / 15,376 | 15,198 / 15,376 |
| Off | Large | 15,472 / 15,358 | 84,588 / 15,358 |
| Off | Snapshot | 15,586 / 15,552 | 80,536 / 64,904 |
| Off | Growing | 18,612 / 18,516 | 87,054 / 18,516 |
| Off | Fresh | 16,134 / 15,774 | 77,898 / 90,312 |

Growing YJIT peak RSS falls about 78%, while post-GC RSS is effectively unchanged.
Fresh YJIT peak RSS rises about 16%, from 78,344 to 90,800 KiB, despite the lower
object count. Fresh JIT-off shows the same roughly 16% peak increase.
These runs do not isolate why that case retains a higher peak. Buffer lifetime,
allocator behavior, and collector pacing require separate investigation before
claiming an application RAM reduction or enabling the sink broadly.

The fixture extension grows from 39,344 bytes (`nosink`) to 43,272 bytes
(native), about 10.0%. Peak RSS includes boot/warmup and compiler metadata.
Control/manual memory values and all individual CPU/memory samples are retained
in the evidence reports. Shared-host timing has variation: for growing YJIT,
Ruby spans 2.3406–2.5097 seconds and native 0.8737–1.1783; for fresh, Ruby spans
3.4721–3.6229 and native 1.0154–1.0373. There is no saturated server load here.

## Rails boundary and next work

This is a component milestone. No new Rails template adaptation, helper, or HTTP
performance claim accompanies it. The real product-index ERB already appends
literal formatting directly and receives a SafeBuffer from `link_to`; the plain
String suffix above is not present there. Adding an artificial helper would add
boundaries whose cost the earlier experiment has already exposed.

The next application opportunity is interprocedural: prove the lifetime and
safety of a tag/link result and connect its construction directly to the existing
OutputBuffer consumer. That must preserve escaping, custom safety/conversion
methods, raw-buffer replacement during capture, lookup changes, and the timing of
visible writes. The plain String sink establishes a commit mechanism for such a
region; it does not yet prove Rails' SafeBuffer or output-wrapper behavior.
Semantic diagnostics stay after the performance work in the roadmap.

## Reproduction and evidence

Pinned image: `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`;
CRuby 4.0.7 revision `229531a6cfbf07e3caef30dbac24a2a3f3fed482`, Prism 1.8.1,
LLVM/Clang 22.1.3, x86_64-musl. Reports retain exact runtime strings, flags, source
and artifact hashes, host kernel, affinity, inputs, individual samples, and
memory values. The Rails regression fixture remains the MIT store app at
`32aa59370d4dd010ee2a5e21beea12adfc2bc9c4` with Rails 8.1.2.

```sh
python3 tools/string_sinks.py build
python3 tools/string_sinks.py verify --jit yjit
python3 tools/string_sinks.py verify --jit off
python3 tools/string_sinks.py regression --jit yjit
python3 tools/string_sinks.py benchmark --jit yjit --cpu 4
python3 tools/string_sinks.py benchmark --jit off --cpu 4
python3 tools/semantic.py build --output build/string-sink/regression --report-prefix string-sink-regression
python3 tools/semantic.py verify --output build/string-sink/regression --report-prefix string-sink-regression
```

Evidence: [YJIT checks](results/string-sink-verify-yjit.json),
[JIT-off checks](results/string-sink-verify-off.json),
[String/kernel regressions](results/string-sink-regression-yjit.json),
[shared/Rails regressions](results/string-sink-regression-verify.json),
[YJIT measurements](results/string-sink-benchmark-yjit.json), and
[JIT-off measurements](results/string-sink-benchmark-off.json).

The subsequent [Rails tag consumer experiment](tag-sinks.md) now establishes an
explicit compiled composition entry with reviewed SafeBuffer/OutputBuffer
contracts and current raw-buffer selection. Automatic ERB/link_to integration
remains open.
