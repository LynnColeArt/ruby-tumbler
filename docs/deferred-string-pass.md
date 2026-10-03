# Deferred String construction across locals

Implemented October 2, 2026. Tumbler now removes intermediate String allocations across a bounded sequence of local assignments without changing the Ruby source. The [earlier study](deferred-materialization.md) remains the record of the hypothesis and its semantic counterexamples; this report measures the implemented pass.

A subsequent [byte-length consumer](bytesize-consumer.md) now avoids the final String as well when the only consumer is a guarded `bytesize` call. The results below remain the record of String-returning construction.

## What compiles

The unchanged benchmark source includes:

```ruby
def staged_page(title_html, text_html)
  header = "<h1>#{title_html}</h1>"
  body = "<p>#{text_html}</p>"
  header + body
end
```

Ordinary Ruby creates two fragments and the final result. The new pass tracks the fragments as compiler plans and emits one fresh, mutable output String. Its pieces are copied directly from the inputs and rooted literal pool. There are no runtime Ruby descriptor objects or request arenas.

`compiler/deferred_strings.rb` analyzes the Ruby-aware IR. Each assignment records a local version; each construction has a logical allocation ID. Aliases share an ID, and reassigning a parameter changes the binding without changing earlier plans. The plan, original construction checkpoints, and final pieces appear in `ruby-ir.json`. The build manifest lists eligible methods and their piece, construction, and atom counts. Construction counts describe IR nodes, not a promise about CRuby's allocation count for every source form.

The first pass accepts straight-line assignments, aliases, literals, interpolation, and String `+`. The returned value must be a fresh construction, with at least two construction nodes in the region. Returning an input or frozen literal stays conservative to preserve its identity. Every construction can contain at most 16 flattened pieces; regions have at most 64 statements, 64 construction nodes, and 64 atoms. The atom bound applies before unused inputs are pruned. Branches, loops, nested assignments, other operations, and unsupported syntax are excluded from this pass. Existing frontend restrictions still apply.

## Guards preserve the source's work

The fast path requires every relevant leaf to be an exact String with no singleton class, the same nondummy encoding, and a valid or ASCII code range. Regions using `+` also require the public built-in String operator. These deliberately conservative guards reject some legal inputs that the generic path can handle.

Every original construction contributes a checked length sum, including discarded and overwritten results. Interpolation also reserves its terminator capacity in the overflow check. A dead fragment cannot erase a possible conversion, encoding failure, operator effect, or length failure. Raw local reads and aliases that feed no construction impose no String guard, so an irrelevant Object argument does not disable allocation removal.

All guards run before the fast path allocates or invokes user code. A failed guard selects the original conservative body from its beginning. That body retains the source's conversion count, exception order, and byte-snapshot points. For example, if converting `text_html` mutates `title_html`, the staged source must retain the earlier title bytes. That input takes the fallback; this pass does not postpone the conversion or read the mutated title into the earlier fragment.

The native materializer pins input VALUEs on its stack before allocating and obtains their byte pointers after allocation, so compaction cannot leave stale pointers. It copies the selected pieces into one result under the GVL, with no Ruby callback or explicit safepoint between successful guards and copying. The generic path's registered roots and `rb_ensure` cleanup remain in place. Existing integer variants retain priority over this new guard path.

This remains a native-extension experiment with separate entry points. ObjectSpace/allocation tracing, finalizer and allocation-failure timing, TracePoint/debugger behavior, refinements, reflection/backtrace equivalence, Ractors, and transparent method replacement are outside the current compatibility contract. Allocation tracing below is a measurement tool, not a promised equivalent observation.

## Verification

The complete native suite passes **9,612 differential and boundary checks**. Coverage includes local aliases and rebinding, fresh returned values, borrowed/frozen identity exclusions, irrelevant arguments, discarded and overwritten constructions, custom `to_s`/`to_str` effects, operator replacement and visibility, mutable literals, random bytes and seven encodings, unsupported control flow, piece limits, and GC stress/compaction.

The separate [semantic study](results/deferred-string-pass-semantics.json) passes **166 checks** against the newly compiled staged and flat methods. It retains the mutation, conversion, exception-order, identity, streaming, and retention counterexamples from the original investigation. Not every probe exercises an optimized path: several intentionally demonstrate why fallback or a future restriction is required. Length overflow is guarded in the runtime; this run does not construct near-`LONG_MAX` Strings to force that boundary.

## Measurements

The source SHA-256 is unchanged from the study: `68887ba0165999c5f573c5de52adee36fae18816f6841738b6e0821e264e1ac4`. Each implementation/scenario uses three fresh processes, alternating Ruby/native order, 1,000 warmup calls, full GC before timing, and 50,000 measured calls. Both implementations load the originals and extension. String storage is profiled separately over 1,000 calls; tracing is outside CPU and RSS timing.

Versions: CRuby 4.0.7, Prism 1.8.1, Clang/LLVM 22.1.3, x86-64 Linux/musl on an AMD Ryzen 5 5600X. Docker uses networking disabled, a read-only root filesystem, a 1 GiB memory limit, and a 128-process limit. Image ID: `sha256:5f9fcfbd6bc4e38213b772aaf38e3f1b4265e366254f4f70f98f2c9f5fd4b47c`. Raw [JIT-disabled](results/deferred-string-pass-off.json) and [YJIT](results/deferred-string-pass-yjit.json) reports include flags, environment, all samples, and medians. Timestamps are UTC; the runs occurred October 2 locally, October 3 UTC. The host was not CPU-pinned, and these short runs are microbenchmarks.

Median elapsed milliseconds for 50,000 calls:

| JIT | Output | Staged Ruby | Compiled staged | Speedup | Flat Ruby control | Compiled flat |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Off | 26 bytes | 16.254 | 11.558 | 1.41x | 10.515 | 8.830 |
| Off | 1,168 bytes | 95.706 | 57.490 | 1.66x | 55.765 | 55.729 |
| YJIT | 26 bytes | 14.617 | 12.223 | 1.20x | 9.682 | 9.754 |
| YJIT | 1,168 bytes | 97.634 | 61.843 | 1.58x | 59.481 | 59.937 |

Small inputs are 3/7 bytes; medium inputs are 128/1,024 bytes. Both JIT configurations produce the same allocation result:

| Output | Strings per call, Ruby → native | Allocated String storage per call, Ruby → native | Storage reduction |
| --- | ---: | ---: | ---: |
| 26 bytes | 3 → 1 | 160 → 80 bytes | 50.0% |
| 1,168 bytes | 3 → 1 | 2,602 → 1,209 bytes | 53.5% |

The timed allocation counters are 150,016 → 50,016 objects, including harness overhead. GC counts fall from 19 to 8 for small output and 19 to 9 for medium output. With YJIT, median GC time falls from 2.224 to 1.239 ms and from 25.461 to 14.308 ms respectively. Process CPU measurements broadly follow the elapsed-time improvements.

The flat control already allocates one String in ordinary Ruby. With YJIT, compiled staged execution still takes about 26% longer than flat Ruby for the tiny case and 4% longer for the larger case. The additional atoms and original construction checks have a measurable cost. The flat rewrite is a control for this pure input domain; applying it indiscriminately would change the mutation and failure semantics demonstrated by the study.

RSS does not establish a consistent reduction. For example, YJIT small-case peak RSS medians are 16,580,608 bytes for staged Ruby and 16,621,568 for native; medium medians are 23,629,824 and 23,400,448, with differing starting RSS. Less allocated String storage and fewer collections are demonstrated. Application RAM, retained heap, Rails throughput, and request latency remain unmeasured.

## Next consumer

The subsequent [byte-length consumer](bytesize-consumer.md) implements a checked length from virtual pieces without a final String allocation, guarding String#bytesize and preserving original construction failures. [Scalar propagation and Rack integration](scalar-and-rack.md) now extend virtual lengths through assignments, arithmetic, comparisons, and bounded scalar branches. More general consumers, path-specific String state, branch/loop liveness, snapshot buffers across callbacks, and continuation state after observable effects remain later work. Streaming requires its own failure/visibility contract before any response bytes can be emitted early.

Reproduce:

```sh
python3 tools/native.py verify
python3 tools/native.py compile --source experiments/materialization.rb --output build/materialization
python3 tools/native.py materialization-check --output build/materialization
python3 tools/native.py materialization --output build/materialization
python3 tools/native.py materialization --output build/materialization --jit yjit
```
