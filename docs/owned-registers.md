# Native values and live root checkpoints

This experiment separates temporary values from addressable Ruby bindings in
the compiler-owned runtime. Native variables replace the instruction-slot array
for values that blocks cannot address. Before a potentially collecting operation,
the compiler copies live references into a compact root checkpoint. LLVM can
then construct SSA values and remove redundant moves without making the
collector search native registers.

The pass reduces peak owned heap **39.5% in the controlled overlap probe** by
reclaiming a dead String during its caller. The streaming CPU comparison remains
essentially unchanged on success and its failure median is about 1.5% higher;
process RSS does not meaningfully improve. Executable text grows 0.2%.

The pass is opt-in with `--register-activations`. The ordinary native slot layout
and bytecode interpreter remain controls. This is a bounded application/body
component, not a packaged Rails compiler.

## Placement and correctness

`compiler/owned_registers.rb` computes a fixed point over normal and exceptional
control-flow edges. Handler stacks propagate through protect, unprotect, branch,
loop, rescue and ensure paths. Every protected instruction has a cancellation
edge, including moves and literal loads. Values needed only in a handler must
remain live at an earlier collecting call. An instruction's output kills the
previous value only on its ordinary edge; exceptional edges preserve the
pre-operation value. `EACH_NEXT` conservatively keeps both cursor/item versions
because the exhausted branch does not write either one.

The effect classification names every supported opcode explicitly. Allocations,
operators, builtins, method calls, callback calls, yield and each receive
checkpoints. Pooled frozen literal loads and the listed noncollecting instructions
do not. A future unclassified instruction or an exceeded handler-state budget
falls back to the previous native slot layout before execution begins.
Changes to existing helpers' allocation behavior require updating these facts.

Captured locals, cells and guarded borrowed-block bindings retain addressable
storage. Their compact binding array stays rooted for the entire activation.
The borrowed-call bridge receives pointers into that array and already evaluated
argument values. A replaced callee can still promote a binding to a heap cell,
retain its closure, and observe subsequent writes. These bindings do not receive
the temporary-value lifetime shortening yet.

Checkpoint copies never need to be reloaded: the current collector is nonmoving,
and a callback cannot address these temporary variables. Observable shared
bindings remain memory locations and are read again after calls. The lexical
block is included in every collecting checkpoint. Initial checkpoints are needed
only when the activation boxes cells before executing its first instruction.

Ruby operation order, live method/core lookup, guards, fallback, exception
unwinding, depth limits, cancellation polling and the logical instruction budget
are unchanged. The VM instruction bodies remain the shared semantic source;
register emission substitutes constant operand locations and expands argument
copies. This textual emission seam still needs replacement before arbitrary
runtime instruction formats can evolve independently.

## Verification and measurement

The assembled fixture has 96 native method/block definitions, 1,202 logical
slots and 68 addressable bindings. The largest checkpoint has 12 entries. Its
Array iteration method previously rooted 82 slots plus the lexical block; the
new layout roots at most 12 entries for that method. These are generated storage
capacities, not counts of physical registers or a process-memory measurement.

The harness compiles identical assembled Ruby source with both layouts, in
optimized and sanitizer builds. It compares results with ordinary Ruby and YJIT,
runs the Rack adapter through `Rack::Lint`, and checks allocation/instruction
contracts. Native probes force collection during callbacks, retained replacement
closures, shared binding writes, loops, rescue, ensure, cancellation and stack
overflow. A lifetime probe checks that a discarded 64 KiB String is collected
during the still-active caller, while a String used only by rescue/ensure remains
alive. Earlier integer/container/consumer/writer/closure/escape corpora are
rebuilt with the register pass enabled.

Both layouts pass 114,730 comparisons each: 5,215 operations through 11 controls
in two builds, against matching ordinary Ruby/YJIT references. Earlier rebuilt
corpora contribute 252,028 comparisons, for **481,488 total**. Streaming adapters
pass **5,800 Rack::Lint cases** across both layouts. The native probes and
ASan/UBSan/leak checks pass; the preserved Rails baseline passes 12 tests and
48 assertions. A successful `reuse` call still executes 258 logical instructions,
eight activations and two heap allocations in each activation control.

The additional overlap probe starts with a retained 32 KiB input, constructs a
discarded 64 KiB String inside an Array, clears its local, and enters a host
callback. The callback collects and allocates another 64 KiB String. With VM or
native slot roots, the discarded String remains alive inside the caller. With
register checkpoints it is reclaimed before the callback's allocation:

| Layout | Dead Strings after callback collection | Peak owned heap |
| --- | ---: | ---: |
| VM | 1 | 165,985 bytes |
| Native slots | 1 | 165,985 bytes |
| Native registers | 0 | 100,384 bytes |

The overlap measurements use the standalone ASan/UBSan probe at `-O1`, with
collection stress. That removes 65,601 bytes of overlapping managed storage, including the String
header and terminator. It demonstrates lifetime shortening under collection
pressure; it does not establish a general 40% application-memory reduction.

Timing uses matched source, flags, driver, runtime and logical work budgets in
separate slot/register executables. Controls run in rotating order, in fresh
processes, with 2,000 warmup calls, pinned to CPU 4 on a shared host. The Ruby
control has a different outer driver. Allocation counts, collector counts, peak
owned heap, retained heap, RSS, peak RSS and ELF sections are distinct metrics;
none establishes HTTP/Rails throughput or deployment memory savings.

The initial four repetitions used 400,000 small/failure calls and 60,000 large
calls. Register-layout medians were 0.8% slower, 2.5% faster and 1.1% slower,
respectively, with wide overlapping ranges. Because these differences were
small, a second set used four times as many calls, again with four rotated
repetitions. Median CPU seconds in that longer set:

| Workload | Calls | VM | Native slots | Native registers | Ruby/YJIT |
| --- | ---: | ---: | ---: | ---: | ---: |
| 64-byte success | 1,600,000 | 5.028083 | 4.135024 | 4.131528 | 0.880779 |
| 8 KiB success | 240,000 | 0.841260 | 0.693994 | 0.694298 | 3.902856 |
| Producer failure | 1,600,000 | 4.500093 | 3.732675 | 3.789621 | 2.258536 |

The successful workloads are effectively tied: 0.08% less CPU for small output
and 0.04% more for large output. Failure uses 1.53% more CPU. This provides no
stable speedup from register placement alone. Native execution still improves
on the VM control, while the tiny/failure component remains slower than
Ruby/YJIT. The large comparison has different outer-driver/copy costs.

Both native layouts allocate two heap objects per call and have identical
collector counts and owned heap metrics in these timings. Small/failure peak
heap is 65,473 bytes, retained heap 2,113 bytes; large is 65,481/26,497 bytes.
Collections are 4,444 small/failure and 1,085 large in the longer set. Peak RSS is
560/560 KiB small, 624/622 KiB large and 558/558 KiB failure for slots/registers.
The initial set's differences were also just 0–4 KiB, insufficient evidence for
a process-RAM saving.

On identical source and flags, ELF text is 499,641/500,701 bytes for
slots/registers (+0.21%). Data is 40,744 bytes and BSS 3,864 bytes in both.
Unstripped files are 1,319,000/1,387,904 bytes (+5.2%); those include debug data.
This experiment changes value placement and the borrowed-binding call bridge,
while preserving the existing cancellation and instruction-accounting work.

The next experiment should coalesce repeated checkpoint copies, allocate root
slots across disjoint live ranges, and omit roots for proven immediate values.
Captured bindings need a separate lifetime proof before their persistent roots
can shrink. Keep the new layout opt-in until those changes demonstrate a useful
CPU/memory tradeoff beyond this controlled lifetime case.

Reproduce with the pinned Docker image:

```sh
python3 tools/owned_registers.py build
python3 tools/owned_registers.py verify
python3 tools/owned_registers.py roots
python3 tools/owned_registers.py regressions --suite base
python3 tools/owned_registers.py regressions --suite writer
python3 tools/owned_registers.py regressions --suite closures
python3 tools/owned_registers.py regressions --suite escape
python3 tools/rails_milestone.py upstream-test
python3 tools/owned_registers.py benchmark --repeat 4
python3 tools/owned_registers.py benchmark --repeat 4 --scale 4
```

Temporary artifacts go to `build/` and `work/`; machine-readable measurements go
to `benchmarks/results/`. Selected records include
[full verification](results/owned-registers-2026-10-05-verify.json),
[overlap/root probes](results/owned-registers-2026-10-05-roots.json),
[initial timing](results/owned-registers-2026-10-05-benchmark.json),
[longer timing and footprint](results/owned-registers-2026-10-05-benchmark-long.json),
[base/container/consumer regressions](results/owned-registers-base-2026-10-05-verify.json),
[writer/shape regressions](results/owned-registers-writer-2026-10-05-verify.json),
[closure regressions](results/owned-registers-closures-2026-10-05-verify.json),
[escape regressions](results/owned-registers-escape-2026-10-05-verify.json) and
[Rails tests](results/owned-registers-rails-2026-10-05-verify.json).
Each record carries source hashes; the overlap probe and longer timing were
added after the initial full verification without changing the compiler/runtime.
