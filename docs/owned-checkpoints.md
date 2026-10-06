# Cheaper native root checkpoints

This experiment builds on native register placement. It keeps the previous
register checkpoint emitter as a matched control and adds an opt-in
`--compact-checkpoints` strategy. Ruby source, runtime operations, cancellation
polling, instruction budgets, bindings and exception behavior stay the same.
The flag implies `--register-activations`; the default remains native slots.

## Compiler proofs

The compiler infers guaranteed immediate values from instruction semantics,
not profiles. Small integer literals, booleans, nil, self, block-presence tests,
byte lengths and successful iterator initialization cannot point into the heap.
Moves carry that fact. Parameters, binding reads, arbitrary calls and arithmetic
remain unknown: an Integer can require a heap BigInteger. At joins, facts must
hold on every incoming path. Exceptional edges retain only facts true before
and after the instruction, covering cancellation before execution and failure
after partial execution. Iterator advancement conservatively invalidates both
item and cursor facts.

After omitting proven immediates, interference at collecting checkpoints assigns
the remaining logical values to reusable root slots. The lexical block occupies
one permanent entry, written once on activation entry. Captured bindings keep
their persistent addressable roots; this experiment does not shorten those
lifetimes.

A second forward analysis tracks which native variable is already copied into
each root slot. Any write to that variable invalidates the cached fact. A branch
join or exception edge keeps a fact only if all paths agree. Inactive root slots
lose their cache facts, because a subsequent collection could reclaim their old
values. Before a collecting operation, the emitter writes missing copies,
clears unused holes inside the scanned prefix, and updates the root count.

The current collector is nonmoving, and callbacks cannot rebind unaddressable
native temporaries. Root snapshots therefore need no reload. These are runtime
contracts: a moving collector or addressable temporary representation would
require revisiting both checkpoint implementations. No collector ABI change is
needed for this experiment.

## Generated storage

Both layouts compile the same assembled fixture: 100 native method/block
bodies, 1,322 logical slots, 68 addressable bindings and 233 collecting
checkpoints. The old emitter has 1,058 static checkpoint value copies, including
the block at each checkpoint. The new emitter has 435 temporary copies, one nil
clear, 129 immediate omissions and 261 reused temporary copies. The block is
written once per activation, and initial cell-boxing snapshots are separate.
These are static generated counts; loops, execution frequency and LLVM's own
optimization determine actual runtime work.

Summed root-array capacity across all bodies falls from 346 to 314 entries;
the largest falls from 12 to 11. This is generated stack storage, not physical
register usage, peak stack usage or a process-memory measurement.

## Correctness evidence

The new Ruby cases exercise immediate-to-heap branch joins, heap-to-immediate
loop iterations, differently populated root caches at joins, and overwritten
values through rescue/ensure. The standalone host callback forces collection
and checks returned Strings and Arrays after the caller continues. Existing
probes cover replacement callees that retain closures, shared binding writes,
cancellation, cleanup and stack overflow. These probes pass under ASan/UBSan
with collection stress in both native layouts and the VM control.

The discarded-String overlap probe preserves the previous lifetime improvement:
both register layouts peak at 100,450 owned bytes, against 166,051 for the VM.
The 65,601-byte difference is unchanged; this larger fixture adds one pooled
literal. There is no additional peak-heap saving from checkpoint compaction in
this probe.

Both layouts pass 119,680 matched comparisons each: 5,440 operations through
11 controls in optimized and sanitizer builds, against ordinary Ruby and YJIT.
Streaming adapters pass 5,800 Rack::Lint cases across the two layouts. A `reuse`
call still executes 258 logical instructions, eight activations and two heap
allocations. Layout-specific expansion-budget and syntax-rejection checks pass.

The earlier rebuilt integer, container, consumer, writer, closure and escape
corpora pass 252,028 comparisons with compact checkpoints enabled, bringing
the experiment to **491,388 total comparisons**. The unchanged
Rails app passes 12 tests and 48 assertions. This validates the bounded runtime
and preserves the existing Rails baseline; the owned runtime cannot yet run
Rails or general Ruby.

## Matched timing and footprint

Timing uses the same Ruby source, compiler/runtime, native driver, guards and
logical work budgets in separate repeated/compact checkpoint executables.
Four rotated repetitions run in fresh processes pinned to CPU 4 on the shared
host, with 2,000 warmup calls. This single longer set has 48 timed samples;
small/failure cases use 1,600,000 calls and large uses 240,000. Ordinary Ruby
with YJIT is a contextual control with a different outer driver. No compilation
or verification runs concurrently with these timings.

Median CPU seconds:

| Workload | Repeated checkpoints | Compact checkpoints | Change | VM | Ruby/YJIT |
| --- | ---: | ---: | ---: | ---: | ---: |
| 64-byte success | 4.296286 | 4.268806 | −0.64% | 5.441541 | 0.957605 |
| 8 KiB success | 0.885882 | 0.865827 | −2.26% | 1.042278 | 4.131669 |
| Producer failure | 4.029859 | 4.064441 | +0.86% | 4.776181 | 2.494342 |

Ranges overlap in every native comparison: small 4.274–4.389 versus
4.215–4.339 seconds, large 0.832–0.911 versus 0.852–0.897, and failure
3.947–4.153 versus 3.967–4.168. The lower static copy count does not establish
a stable CPU improvement. Further parameter tuning is outside this milestone;
the pass stays opt-in, and both older layouts remain available as controls.

The native layouts allocate two owned heap objects per call. Small/failure peak
owned heap is 65,451 bytes, retained heap 2,179 bytes and collections 4,456;
large is 65,459/26,563 bytes and 1,085 collections. Those metrics are identical
between checkpoint strategies.

ELF text shrinks from 546,837 to 540,061 bytes: **6,776 bytes (1.24%)**.
Data is 42,968 bytes and BSS 3,864 bytes in both. Unstripped file sizes are
1,472,520/1,462,872 bytes; they include debug information. Median peak RSS
falls from 580 to 572 KiB for small, 604 to 600 KiB for large, and 576 to
572 KiB for failure. This small observed process-footprint reduction is
consistent with fewer executable pages, while managed heap usage is unchanged.
It does not establish application memory or HTTP/Rails throughput savings.

This closes the checkpoint-copy experiment. The remaining two experiments in
this optimization round are captured-binding lifetime pruning and container
host-allocation costs, followed by general object/class dispatch and a native
Rack server milestone. A compatible Rails runtime still requires considerably
more language and native-gem support.

## Reproduction and records

The pinned image is
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`:
Ruby 4.0.7, Prism 1.8.1, LLVM/Clang 22.1.3, GCC 15.2, musl and Rack 3.2.4.
Optimized binaries use LLVM O3 and static linking; standalone root probes use
Clang O1 with ASan/UBSan. The harness uses read-only, network-disabled Docker
containers, a 1 GiB memory limit, a 128-process limit and user 1000:1000.

```sh
python3 tools/owned_checkpoints.py build
python3 tools/owned_checkpoints.py roots
python3 tools/owned_checkpoints.py verify
python3 tools/owned_checkpoints.py regressions --suite base
python3 tools/owned_checkpoints.py regressions --suite writer
python3 tools/owned_checkpoints.py regressions --suite closures
python3 tools/owned_checkpoints.py regressions --suite escape
python3 tools/rails_milestone.py upstream-test
python3 tools/owned_checkpoints.py benchmark --repeat 4 --scale 4
```

Selected records preserve source hashes, versions, controls and samples:
[matched verification](results/owned-checkpoints-2026-10-06-verify.json),
[standalone GC probes](results/owned-checkpoints-2026-10-06-roots.json),
[timing and footprint](results/owned-checkpoints-2026-10-06-benchmark.json),
[base/container/consumer regressions](results/owned-checkpoints-2026-10-06-regressions-base.json),
[writer/shape regressions](results/owned-checkpoints-2026-10-06-regressions-writer.json),
[closure regressions](results/owned-checkpoints-2026-10-06-regressions-closures.json),
[escape regressions](results/owned-checkpoints-2026-10-06-regressions-escape.json)
and [Rails baseline](results/owned-checkpoints-2026-10-06-rails.json).
Regression records were captured before final probe-composition and matched
budget-harness changes; compiler/runtime sources were unchanged. The final
verification, standalone probes and timing records include those harness changes.
Generated files stay under `build/` and `work/`, and raw results under
`benchmarks/results/`. Historical reports and measurements are preserved.
