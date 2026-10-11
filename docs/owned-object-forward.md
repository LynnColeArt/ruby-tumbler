# Borrowed environments across method boundaries

Tumbler now carries an incoming block through reviewed forwarding methods without
allocating its environment. Every actual method entry validates the selected
implementation. A retaining implementation receives heap ownership before it
executes, including when a callback replaced it after an outer call began.
Ruby source and parsing are unchanged. This is an opt-in component experiment.

## Conditional lifetime contracts

The [first object borrowing experiment](owned-object-borrow.md) excluded every
named `&block` parameter. The new proof permits reads of that parameter only as a
direct block argument, such as `worker.run(value, &block)`. Assignment, aliases,
ordinary arguments, publication, identity inspection, direct `block.call`, and
closures still exclude a body from the reviewed set. Ordinary lexical `yield`
continues to be supported.

This is a conditional contract: the body either yields synchronously or forwards
through a checked boundary. It does not claim that all transitive callees remain
nonretaining. Recursive forwarding needs no optimistic recursion assumption:
each entered implementation satisfies the same contract or receives a promoted
environment. Current body IDs, not profiled receiver classes, select the proof.

The guard runs after receiver/argument evaluation and ordinary visibility/arity
checks. It uses the implementation actually selected by live dispatch. An entered
body continues executing if a callback replaces its method; later inner calls
validate their own current implementations. No earlier effect is repeated.

Promotion creates shared heap cells for previously unboxed captures, reuses cells
that already exist, and retains lexical self and the original lexical block.
One cached heap environment serves later forwards. Borrowed descriptors trace
that cache through collection, including when application references have been
cleared. Creator writes after promotion follow those same cells. Stack descriptors
are never published to unreviewed Ruby code.

## A handler is not a Proc

The Ruby oracle exposed a missing distinction in the earlier heap representation.
When an incoming block parameter is used only for forwarding, Ruby can pass an
internal block handler without materializing a Proc. Separate downstream captures
can then create **distinct Procs sharing the same environment**. Passing an
already materialized Proc preserves that Proc's identity instead.

Both heap and borrowed execution now distinguish these cases. Syntactic ordinary
blocks carry an internal handler flag; lambdas and materialized Procs do not.
`RT_BLOCK_PROC` materializes and caches a Proc in its named binding at an actual
value read. Direct forwarding does not materialize. Conditional reads therefore
act on the executed branch, rather than forcing identity at method entry. A bare
discarded read does not materialize. Captured block bindings use the same dynamic
cell access as other shared locals.

The cached promotion identity belongs to the **environment**, not every visible
Proc. Downstream reification copies the closure's capture references, sharing the
existing cells. This preserves both distinct lazy captures and an explicitly
passed Proc's stable identity. It also means retaining fallbacks can allocate
additional Proc wrappers; they are not zero-allocation paths.

The object header remains 64 bytes. Its existing kind-specific flag distinguishes
heap handlers; the unused managed-list link in stack descriptors holds their
promotion cache. The program gains a reviewed-body mask, state gains a promotion
counter, and native root placement treats `RT_BLOCK_PROC` as collecting. General
object ownership inference, arbitrary closure nesting, reflection, concurrency,
finalizers, and foreign retention remain outside this prototype's scope.

## Verification and controls

```sh
python3 tools/owned_object_forward.py build
python3 tools/owned_object_forward.py verify
python3 tools/owned_object_forward.py benchmark --repeat 6 --scale 5
```

The dedicated corpus compares unchanged Ruby with YJIT off/on against eight owned
execution controls in optimized and ASan/UBSan builds: **2,407 operations × eight
controls × two builds = 38,512 comparisons**. It covers multi-method forwarding,
recursion, inheritance, safe and retaining replacements, conditional Proc
materialization, discarded reads, explicit Proc identity, aliases, closures that
capture block parameters, errors, bigint arithmetic, output bytes, and overridden
operators.

Independent C probes exercise VM/native × heap/borrow × cached/uncached lookup in
both builds. They check callback replacement after outer entry and during inner
argument evaluation, one-time environment promotion, distinct downstream Proc
identities, stable explicit Proc identity, post-creator capture writes, shared
cells with an escaping lambda, collection after dropping application aliases,
recursive forwarding, depth limits, public visibility, arity, aliased output
buffers, cancellation, and 100 work-budget boundaries per configuration. Each
configuration restores roots/self/depth and reclaims to its 192-byte instance
baseline.

The four timed owned controls share one executable: `native` and `object-fast`
use heap environments; `object-borrow` and `object-borrow-fast` permit borrowing.
The latter pair independently crosses borrowing with leaf/primitive specialization.
Ruby off/YJIT execute unchanged application source with a different outer driver.
The experiment adds a forwarding boundary to the earlier small arithmetic,
reused-buffer, and raise/rescue/ensure workloads.

The [dedicated record](results/owned-object-forward-2026-10-11-verify.json)
contains the corpus and probe results. Rebuilt earlier suites add **313,552**
comparisons, for **352,064** total, plus **1,743 Rack cases** and the Rails baseline's
**12 tests / 48 assertions**. A final source-generation audit confirms that the
discarded-read refinement produces identical C/LLVM for the five earlier
compilation units; its exact script is included in the
[regression record](results/owned-object-forward-2026-10-11-regressions.json).
That audit is not an additional execution test. Rack still uses the existing Ruby
host adapters, and Rails tests still run ordinary CRuby.

## Measured costs

The [timing record](results/owned-object-forward-2026-10-11-benchmark.json) contains
**108 fresh-process samples**, six rotated repetitions of six controls across
three workloads. The pinned image is
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`:
Ruby 4.0.7, Prism 1.8.1, Clang/LLVM 22.1.3, musl, and Rack 3.2.4. Owned controls
use static linking and LLVM `default<O3>`. CPU 4 is pinned on a shared host;
2,000 warmup calls precede each timed batch. Builds and tests stop before timing.
Timings include method entry and checksum accumulation; output buffers are reused
and cleared each call. Checksums match across all controls.

Median process CPU seconds:

| Workload | Calls | Heap | Borrowed | Heap + primitives | Borrowed + primitives | Ruby, JIT off | Ruby, YJIT |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Small arithmetic, forwarding → yield | 1,000,000 | 0.406542 | 0.128074 | 0.387142 | 0.108582 | 0.156691 | 0.083151 |
| Reused buffer, two 8 KiB appends | 250,000 | 0.218077 | 0.131019 | 0.217937 | 0.133208 | 4.130323 | 3.963740 |
| Forwarded yield, raise/rescue/ensure | 1,000,000 | 0.520014 | 0.230461 | 0.480230 | 0.205725 | 1.036562 | 0.872632 |

Borrowing reduces paired heap-control CPU **68.5% / 39.9% / 55.7%** without
primitive specialization and **72.0% / 38.9% / 57.2%** with it. Every paired CPU
range is nonoverlapping, despite some shared-host outliers. These gains show that
allocation elimination survives an additional method boundary; they do not
measure the incremental benefit against the earlier single-callee fixture.
The combined small path remains about **31% slower than YJIT** in this workload.

Timed owned allocations fall from **two per call to zero**: one captured cell and
one environment disappear. Heap controls allocate **2,000,000 / 500,000 /
2,000,000** objects and collect **2,577 / 1,037 / 2,577** times. Borrowed controls
allocate and collect zero times in all three batches. No inner callee in these
timed workloads retains a block: promotion counters are zero in every sample.
The mutation/retention probes verify fallback behavior separately.

| Workload | Peak owned heap, heap → borrowed | Retained heap, both | Median peak RSS, heap → borrowed | With primitives, heap → borrowed |
| --- | ---: | ---: | ---: | ---: |
| Small | 65,448 → 192 B | 192 B | 420 → 396 KiB | 424 → 394 KiB |
| Buffer | 65,459 → 24,899 B | 24,899 B | 472 → 456 KiB | 472 → 456 KiB |
| Failure | 65,448 → 192 B | 192 B | 424 → 396 KiB | 424 → 396 KiB |

Peak RSS medians fall **16–30 KiB** with nonoverlapping paired ranges. Managed
heap peaks fall about **99.7% / 62.0% / 99.7%**; retained heap is unchanged.
Stack descriptors are outside managed-heap accounting and included in process
RSS. These tiny component working sets do not establish application RAM savings.

The Ruby buffer comparison also includes different capacity policies: this owned
runtime retains cleared buffer capacity, while the earlier
[pinned Ruby observation](results/owned-object-borrow-2026-10-11-regressions.json)
shows String-owned storage released on clear. Failure paths also use bounded
owned error codes rather than ordinary Ruby exception/backtrace objects. Those
existing differences benefit both heap and borrowed controls; the large Ruby
gaps must not be attributed to borrowing. The outer Ruby driver also differs.

The executable is **1,040,368 bytes**, including debug information: **327,821
text / 30,104 data / 3,864 bss**. It contains 41 methods, 21 original/transformed
closure bodies, and eight borrowed sites. All owned controls share this binary;
code-size growth against a build without forwarding support is not isolated.

Native Rack network I/O remains the next application milestone. General alias,
retention, and effect summaries can build on this conditional contract, but a
general compositional ownership-inference system is future work. There is no
Rails compatibility or HTTP performance claim for this executable.
