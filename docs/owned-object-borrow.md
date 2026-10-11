# Automatic borrowing through object receivers

This report records the first receiver-aware borrowing round. The subsequent
[forwarding experiment](owned-object-forward.md) extends its proof to named
forwarding-only block parameters and distinguishes internal handlers from visible
Proc identities. Its separate results cover the expanded behavior.

Tumbler now recognizes bounded nonescaping application blocks in the real-object
backend. Ruby source needs no ownership or lifetime annotations. The compiler
prepares a borrowed representation; live method lookup decides whether it is
safe to use. Unknown or retaining bodies receive shared heap cells and a normal
closure before execution. This remains an opt-in component experiment, not a
general Ruby/Rails runtime.

## Proof and execution

The new pass reviews compiled bodies that cannot name or capture their incoming
block. Named `&block` parameters and all closures inside a callee exclude it from
the reviewed set. This is deliberately stricter than the older single-receiver
pass: an object can override `each`, retain an iterator's closure, and thereby
retain a lexical `yield`. Treating every syntactic `each` as nonretaining would
make the outer block's borrowed storage unsafe.

Eligible call sites pass an ordinary syntactic block without nested closures to
a selector with a reviewed compiled implementation. The pass does not transform
inside closure bodies. A static body-ID mask records the reviewed implementations;
it is independent of observed receiver types or call profiles.

`RT_SEND_BORROW` evaluates receiver and arguments in source order, then resolves
the current instance method once. Inheritance, removal, and replacement select
the same live tables as ordinary sends. If the current body is reviewed and
borrowing is enabled, a stack descriptor refers to rooted caller bindings.
Otherwise those bindings become shared heap cells and a heap closure is created.
Already shared cells are reused. Creator reads and writes follow the same cells
after promotion, including when one call borrows and a later call must retain.

The descriptor stores the block's lexical receiver separately from its callee's
receiver. Yield temporarily restores that lexical self; normal/error returns
restore the suspended receiver and collector roots. Both descriptors and heap
closures retain the original lexical block and lenient ordinary-block arity.
The collector traces live borrowed descriptors without adding them to its heap.
The instance header and field representation do not change.

Visibility and arity checks remain ordinary invocation checks. Changes during
argument evaluation affect selection; an entered body continues its original
execution even if a callback changes the method table. Promotion does not execute
Ruby, and this runtime's GC has no Ruby finalizers, so lookup remains valid through
pre-entry storage preparation. No effects are restarted after execution begins.
Closure/handler resource limits roll back partial transformed bodies and retain
ordinary heap execution.

## Controls

All timed owned controls use the same static executable, cached live lookup,
native method/block activations, collector, and input driver:

| Mode | Block environments | Leaf/primitive specialization |
| --- | --- | --- |
| `native` | Heap | Off |
| `object-borrow` | Borrow when proven; heap otherwise | Off |
| `object-fast` | Heap | On |
| `object-borrow-fast` | Borrow when proven; heap otherwise | On |

`object-borrow-vm` verifies the same proof and representations through the VM.
Ordinary VM and uncached controls are also verified. Borrowing stays disabled by
default while this backend remains experimental. Runtime counters distinguish
borrowed selections from heap selections, including the deliberately disabled
heap control. They count guard decisions, which can precede a later invocation
error.

## Verification

The [dedicated record](results/owned-object-borrow-2026-10-11-verify.json) contains
**2,083 operations × eight controls × two builds = 33,328 comparisons**, against
Ruby with YJIT off/on. It covers inherited/overridden methods, repeated replacement
by safe and retaining bodies, wrong arity, private visibility, shared captures,
retained closure invocation after collection, bigint operands, callbacks that
collect or raise, output-buffer use, and changed/private Integer operators.

Independent C probes run eight VM/native × heap/borrow × lookup-cache
configurations in optimized and ASan/UBSan builds. They check:

- Original lexical self while a different object yields, including a temporary receiver.
- Replacement during argument evaluation, between calls, and inside an entered callee.
- A retained block's captured writes after its creator returns and collection runs.
- Shared cells with a separate escaping lambda, and promotion after an earlier borrowed call.
- An overriding iterator retaining a closure that contains lexical yield.
- Actual output bytes and an aliased source/destination buffer.
- Cancellation with ensure cleanup, 40 work-budget boundaries per configuration, and root/depth restoration.
- Reclamation back to the 176-byte entry-instance/worker baseline.

A generated resource-limit fixture exceeds the closure-table budget while
transforming a method, then executes a later successful borrowed site. It checks
that partial closure/site IDs were rolled back correctly.

The earlier object corpus adds **79,500** comparisons, now across ten controls and
two builds. Rebuilt scalar, graph, consumer, closure, and older borrowed-block
suites add **200,724**, for **313,552 differential comparisons** in this round.
The existing Rack host adapters pass **1,743 cases**, and the Rails baseline passes
**12 tests / 48 assertions**. These adapters and Rails tests keep their existing
host paths; the object executable does not boot Rails. See the
[regression record](results/owned-object-borrow-2026-10-11-regressions.json).

## Reproduction and measurement

```sh
python3 tools/owned_object_borrow.py build
python3 tools/owned_object_borrow.py verify
python3 tools/owned_object_borrow.py benchmark --repeat 6 --scale 5
```

The harness uses the pinned Ruby 4.0.7 / Prism 1.8.1 / Clang/LLVM 22.1.3 / musl
image `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`,
LLVM `default<O3>`, static linking, CPU 4 on a shared host, 2,000 warmup calls,
and six rotated fresh-process repetitions. Builds and verification stop before
timing. The four owned controls isolate borrowing from primitive specialization.
Ruby off/YJIT use unchanged application source with a different outer driver.
Timings include method entry and checksum accumulation. Output storage is reused
and cleared each call; warmup establishes its capacity and contributes to peaks.

The [timing record](results/owned-object-borrow-2026-10-11-benchmark.json) contains
**108 fresh-process samples**. Median process CPU seconds:

| Workload | Calls | Heap | Borrowed | Heap + primitives | Borrowed + primitives | Ruby, JIT off | Ruby, YJIT |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Small arithmetic block | 1,000,000 | 0.392823 | 0.109307 | 0.366737 | 0.089997 | 0.132624 | 0.086522 |
| Reused buffer, two 8 KiB appends | 250,000 | 0.218926 | 0.127567 | 0.215601 | 0.126652 | 4.067521 | 4.021158 |
| Raise/rescue/ensure after yield | 1,000,000 | 0.440472 | 0.162041 | 0.413111 | 0.137666 | 0.943717 | 0.870616 |

Borrowing reduces paired heap-control CPU **72.2% / 41.7% / 63.2%** without
primitive specialization, and **75.5% / 41.3% / 66.7%** with it. Each paired
comparison has nonoverlapping sample ranges. The small workload has substantial
shared-host outliers: heap CPU spans 0.382–0.728 seconds and borrowed CPU spans
0.105–0.250 seconds. The median gains survive those ranges; they are not precise
deployment-speed predictions.

All four owned controls produce matching checksums. Borrowing changes timed
allocations from **two objects per call to zero** in all three workloads: one
captured cell and one lexical-self closure disappear. The owned heap controls
allocate **2,000,000 / 500,000 / 2,000,000** objects and collect **2,570 / 1,037 /
2,570** times; both borrowed controls allocate and collect zero times in the timed
batches. Output-buffer storage and the existing worker/entry instances remain.

| Workload | Peak owned heap, heap → borrowed | Retained owned heap, both | Median peak RSS, heap → borrowed | With primitives, heap → borrowed |
| --- | ---: | ---: | ---: | ---: |
| Small | 65,528 → 176 B | 176 B | 444 → 384 KiB | 442 → 384 KiB |
| Buffer | 65,443 → 24,883 B | 24,883 B | 460 → 436 KiB | 460 → 440 KiB |
| Failure | 65,528 → 176 B | 176 B | 440 → 380 KiB | 440 → 384 KiB |

Peak RSS falls **20–60 KiB** across these paired controls, with nonoverlapping
sample ranges. Managed-heap peaks fall about **99.7% / 62.0% / 99.7%**; retained
heap is unchanged. Borrowed descriptors still occupy native stack storage,
which is outside owned-heap accounting and included in process RSS. These are
small component working sets, not matched application-memory results.

The small combined path has a CPU median near YJIT, with overlapping ranges.
Ruby already avoids block-object allocation on its successful yield paths. The
large buffer comparison also includes different capacity policies: an untimed
pinned-Ruby probe observes `ObjectSpace.memsize_of(output)` change from **32,808
bytes to 40 bytes** after `clear`, then back to 32,808 after refill. The owned
runtime retains output capacity across clear. The
[buffer observation](results/owned-object-borrow-2026-10-11-regressions.json)
records the exact probe; it excludes allocator retention and process RSS.
Likewise, the failure control uses the owned runtime's existing bounded error
codes, while Ruby creates ordinary exception/backtrace objects. These differences
already benefit the heap control and must not be attributed to borrowing.
There is no Rails or HTTP performance claim.

The executable is **1,013,760 bytes**, including debug information: **311,193
text / 29,528 data / 3,864 bss**. It contains 36 methods, 30 original/transformed
closure bodies, and 13 borrowed sites across 12 methods. One reviewed-body mask
adds eight bytes per site, and state gains a switch and two counters. Because
controls share this binary, this experiment does not isolate code-size growth
against a build without the pass.

## Boundaries and next work

This is automatic borrowing of closure environments and captured bindings, not
general stack allocation of Ruby objects. Passing ordinary values and aliases
through a borrowed block is permitted; their existing ownership remains intact.
Nested closures, named incoming block handles, and unreviewed dispatch use heap
ownership. Mutable byte snapshots still need their original semantics. General
object publication, foreign interfaces, finalizers, concurrency, and dynamic
class creation are outside this bounded backend's existing compatibility scope.

The result should guide broader temporary-object lifetime inference and call/loop
specialization, while native Rack network I/O remains the next application
milestone. Keep the heap fallback as a measured control when widening the proof;
allocation elimination alone does not establish application throughput or RAM
savings.
