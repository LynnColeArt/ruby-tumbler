# Guarded object leaves and primitive sends

This opt-in experiment extends specialization to real compiler-owned receivers.
It preserves Ruby source and runs the current selected method body, with ordinary
native execution whenever a type, operator, or arithmetic assumption fails.
It remains the bounded object backend; it does not run general Ruby or Rails.

## Two independent changes

`object-leaves` selects pure expression bodies after live method lookup,
visibility, block validity, and arity checks. The candidate is attached to the
**current body**, so replacement can select a different candidate or an ordinary
activation. Accepted bodies contain only parameters, ivar reads, self, immediate
literals, and reviewed numeric operations, with at most 32 expression nodes.
Assignments, allocation, user calls, handlers, and captured cells are excluded.

Ivar and parameter returns retain arbitrary values and their identity. Arithmetic
requires small tagged Integers and unchanged relevant core methods. Every
intermediate operation checks both native overflow and Ruby's tagged range;
temporary big integers therefore use ordinary execution even if the final answer
would fit. Rejected candidates have made no writes, allocations, calls, or logical
work charges. The original body executes once.

Accepted candidates preserve the original instruction ticks, cancellation,
work limits, call-depth checks, and opcode profiling. A terminal polling error
does not restart the method. The candidate needs no additional collector frame:
it makes no collecting calls, and dispatch already roots its receiver and inputs.

`object-primitives` lowers reviewed binary sends to an instruction that can use
the existing numeric runtime operation directly when both operands are small
Integers. Live core replacement and privacy still apply. Overflow can allocate a
big integer, so this instruction remains a collecting checkpoint. Other values
take receiver dispatch, including instances with their own arithmetic methods.

`object-fast` enables both. `native` enables neither. All four controls share one
executable, heap layout, cached live lookup, native activations, and caller driver.
The optimizations remain disabled by default. They do not yet inline callees,
specialize whole loops, unbox object fields, or eliminate object lookup.

## Verification and measurement

Reproduce with the pinned Docker toolchain:

```sh
python3 tools/owned_objects.py build
python3 tools/owned_objects.py verify
python3 tools/owned_objects.py benchmark --repeat 6 --scale 10
```

The expanded object corpus covers current-body replacement by pure, allocating,
and wrong-arity methods; compiled instance operator overrides; private and changed
Integer operators; nested expressions; arbitrary-size integer arguments; aliases;
GC stress; and the earlier constructor/closure/unwind cases. Seven VM/native and
specialization controls run in optimized and ASan/UBSan builds against Ruby with
YJIT off and on.

Independent C probes compare exact instruction, work, activation, allocation,
collection, error, and opcode-profile observations between the native control and
each specialization option. They cover intermediate overflow, unknown operand
types, live replacement, depth exhaustion, cancellation, deferred cleanup, and
every work-budget boundary around a nested expression. Receiver/root restoration
and cycle reclamation also run across the new controls.

Timing uses three unchanged workloads from the object experiment, four cached
native controls, and Ruby with JIT off/on: six rotated fresh-process repetitions,
CPU 4, and 2,000 warmup calls. No build or verification job overlaps timing.
Ruby has a different outer driver. Compare specialization against this run's
native control; the larger verification fixture makes an absolute comparison
with the October 9 executable unsuitable for attributing a performance change.

The [verification record](results/owned-specialization-2026-10-11-verify.json)
contains **3,975 operations × seven controls × two builds = 55,650 comparisons**.
The C probes add **192** independent contract comparisons with matching opcode
profiles, plus receiver/root/cycle checks in ten configurations per build.
Twenty unsupported-source probes still reject explicitly. Rebuilt scalar,
graph, consumer, and closure suites add **118,014** comparisons, for **173,664**
differential comparisons in this round. Three Rack host-adapter lint cases and
the Rails baseline's **12 tests / 48 assertions** also pass; these retain their
existing host paths. See the [regression record](results/owned-specialization-2026-10-11-regressions.json).

The [timing record](results/owned-specialization-2026-10-11-benchmark.json)
contains **108** fresh-process samples. The toolchain is Ruby 4.0.7, Prism 1.8.1,
Clang/LLVM 22.1.3, musl, and image
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
Owned code uses LLVM `default<O3>` and static linking. Median process CPU seconds:

| Workload | Native control | Leaves | Primitives | Both | Ruby, JIT off | Ruby, YJIT |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Monomorphic: 50,000 calls × 512 reads | 1.460130 | 1.393511 | 0.891875 | 0.848360 | 0.658541 | 0.091460 |
| Polymorphic: 50,000 calls × 256 paired reads | 1.590251 | 1.363658 | 0.939005 | 0.819917 | 0.615944 | 0.092916 |
| Construction/update/read: 2,500,000 calls | 0.689767 | 0.645259 | 0.610471 | 0.586420 | 0.486136 | 0.285276 |

Both options reduce native-control CPU **41.9% / 48.4% / 15.0%**, with
nonoverlapping sample ranges. Primitive dispatch alone saves **38.9% / 41.0% /
11.5%**; leaves alone save **4.6% / 14.2% / 6.5%**. These isolated controls point
to primitive dispatch as the larger removable cost in these workloads. The
combined path remains **9.3× / 8.8× / 2.1× slower than YJIT**, and slower than Ruby
with JIT off. There is no Ruby or HTTP performance win established here.

Allocation counts remain **50,000 / 100,000 / 2,500,000** in every owned control;
collection counts remain **67 / 134 / 3,364**. Peak managed heap is **65,472 bytes**,
with **88 bytes** retained after collection. Native-control versus combined
median peak RSS is **360/364 KiB**, **392/392 KiB**, and **388/388 KiB**. There is
no demonstrated memory saving. All controls allocate the same **4,640-byte**
lookup cache outside the managed heap.

The static executable is **905,328 bytes**, including debug information, with
**255,949 bytes text / 34,232 data / 3,864 bss**, 56 methods, four closures, and
12 eligible leaf candidates. Switches share this executable, so this experiment
does not isolate the additional compiled-code footprint against a build without
candidates. Each method descriptor gains one function pointer; state gains two
switches and three counters. The instance representation remains unchanged.

## Follow-on: automatic borrowing

The user proposes automatic borrowing without source annotations. This is a
natural extension of Tumbler's existing [borrowed application blocks](owned-blocks.md)
and [derived byte views](derived-byte-views.md), not a new implemented guarantee.
The earlier block pass already removes heap environments when a reviewed current
callee cannot retain the block, and promotes bindings before entering an unknown
replacement. Real-object mode deliberately still uses heap blocks because that
older proof did not include receiver/class and lexical-self assumptions.

The next bounded borrowing experiment should make those proofs receiver-aware:
borrow a block environment from its rooted caller only after current method
lookup confirms the reviewed nonretaining body. Keep the lexical receiver alive;
use shared heap cells and a heap closure before dispatch when the proof fails.
Test retention through replacement methods, aliases, collection, exceptions, and
callbacks before measuring allocation and CPU differences.

General automatic lifetime analysis could later select stack storage, borrowed
buffers, or short-lived regions for proven nonescaping values. Unknown calls and
publication through ivars, containers, closures, globals, or foreign interfaces
must retain safe heap ownership unless their lifetime is proven. Request scope
alone is insufficient: a request can publish values into a longer-lived cache.
Mutable byte snapshots and Ruby identity also constrain copy elimination.

This analysis belongs primarily in the compiler, with cheap runtime guards where
method identity can change. Ruby programmers should not need ownership syntax or
new aliasing restrictions. A general background process cannot recover a missed
escape after borrowed storage has expired. Keep garbage collection for escaping
or uncertain graphs, and measure whether reduced allocation/copying/GC work pays
for the remaining guards. This proposal does not establish a RAM or CPU gain for
the real-object backend.
