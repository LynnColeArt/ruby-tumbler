# Captured-binding lifetime experiment

`--live-bindings` makes the collector scan only addressable bindings that remain
live at a collecting checkpoint. It implies compact checkpoints and register
activations. The persistent-binding layout remains the matched control; default
compilation still uses native slots.

Bindings remain actual memory locations. A masked root describes the compact
binding array and a 64-bit selection mask, rather than copying binding contents.
Collection reads selected slots after callback writes or promotion to heap cells.
The contiguous-root structure retains its three fields; an internal reserved
count identifies a masked descriptor. Frames with more than 64 compact bindings
keep persistent roots, preserving compilation behavior without truncating a mask.

All bindings are rooted during initial cell boxing. Before a potentially
collecting instruction, the compiler installs the mask from normal/exceptional
liveness. Binding reads, writes and borrowed-call captures are uses. In particular,
a future cell write keeps the cell alive even if its previous contents will be
overwritten. Values required only by cancellation, rescue or ensure also remain
live. The mask does not change storage, write order, lookup, promotion, instruction
budgets or cancellation polling.

A reachable escaping closure retains its heap cells through ordinary graph
tracing, independent of the creator's root mask. Borrowed closures still trace
their caller's actual binding addresses while their synchronous call is active.
This does not shorten captured values during a still-active borrowed call, or
remove captures from a reachable closure's environment.

The assembled fixture has 114 native method/block bodies and at most four
addressable bindings per body. Across collecting checkpoints, the old plan
selects 214 binding entries and the new plan 126. These are static, unweighted
counts; they do not quantify executed collector work or process memory.

## Verification and lifetime result

The extended corpus has 5,700 operations, tested through 11 controls in optimized
and sanitizer builds for both layouts: 125,400 comparisons per layout. Earlier
rebuilt integer/container/consumer/writer/closure/escape suites contribute
252,028, for **502,828 total comparisons**. Streaming adapters pass **5,800
Rack::Lint cases**. The existing allocation/instruction/activation contracts,
resource-budget rollback and syntax-rejection checks remain intact. The Rails
baseline passes 12 tests and 48 assertions.

Standalone ASan/UBSan probes with collection stress check callback writes,
replacement callee promotion, retained closures after their creator returns,
rescue/ensure-only values, future writes, cancellation and stack overflow. The
new overlap probe builds a 64 KiB captured String from a retained 32 KiB input,
uses it in a synchronous block, then enters a collecting host callback that
allocates another 64 KiB String. The binding is dead after its final block use:

| Layout | Peak owned heap |
| --- | ---: |
| VM | 165,979 bytes |
| Persistent native bindings | 165,979 bytes |
| Live native binding mask | 100,378 bytes |

The reduction is **65,601 bytes (39.5%)** in this controlled overlap. A value
needed by rescue survives collection, and an escaping closure still returns its
captured String after collection and after the creator returns. Existing
temporary-root lifetime savings are also preserved. This establishes reclamation
of a dead captured value inside its caller; it is not a general Rails memory
reduction.

## Streaming cost and decision

A clean set of 48 timed samples used four rotated fresh-process repetitions,
CPU 4 on the shared host, 2,000 warmup calls, 1,600,000 small/failure calls and
240,000 large calls. Verification was stopped before this saved set; an earlier
startup overlapping the Rails check was discarded. Compiler, runtime, source,
driver and work budgets match between the two executables.

| Workload | Persistent CPU seconds | Live-mask CPU seconds | Median change |
| --- | ---: | ---: | ---: |
| 64-byte success | 4.432019 | 4.337091 | −2.14% |
| 8 KiB success | 0.837973 | 0.891222 | +6.35% |
| Producer failure | 3.888177 | 3.928805 | +1.04% |

Every pair has overlapping ranges: small 4.363–4.711/4.305–4.584, large
0.825–0.951/0.840–1.086, failure 3.821–3.914/3.860–4.027 seconds. There is no
stable CPU benefit. Both native layouts allocate two heap objects per call and
have identical collection counts, peak managed heap and retained managed heap.
Small/failure peak/retained heap is 65,451/2,179 bytes with 4,456 collections;
large is 65,459/26,563 bytes with 1,085 collections.

ELF text grows 1,664 bytes, from 579,777 to 581,441 (+0.29%). Data/BSS remain
48,040/3,864 bytes. Unstripped files are 1,554,360/1,561,656 bytes. Median peak
RSS is 660/668 KiB small, 688/700 KiB large and 658/668 KiB failure. The mask
adds root metadata and writes; the successful lifetime probe does not predict
lower process RAM on this streaming workload. Keep the pass opt-in rather than
making a broad performance recommendation. Container allocator costs are the
last experiment in this optimization round.

## Reproduction

```sh
python3 tools/owned_bindings.py build
python3 tools/owned_bindings.py roots
python3 tools/owned_bindings.py verify
python3 tools/owned_bindings.py regressions --suite base
python3 tools/owned_bindings.py regressions --suite writer
python3 tools/owned_bindings.py regressions --suite closures
python3 tools/owned_bindings.py regressions --suite escape
python3 tools/rails_milestone.py upstream-test
python3 tools/owned_bindings.py benchmark --repeat 4 --scale 4
```

Use the pinned Ruby 4.0.7/LLVM 22.1.3 image
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
Optimized binaries use LLVM O3/static linking; standalone probes use Clang O1
with ASan/UBSan. The harness uses network-disabled, read-only containers with
1 GiB memory, 128 processes and user 1000:1000.

Selected records: [verification](results/owned-bindings-2026-10-06-verify.json),
[GC/lifetime probes](results/owned-bindings-2026-10-06-roots.json),
[timing/footprint](results/owned-bindings-2026-10-06-benchmark.json),
[base regressions](results/owned-bindings-2026-10-06-regressions-base.json),
[writer regressions](results/owned-bindings-2026-10-06-regressions-writer.json),
[closure regressions](results/owned-bindings-2026-10-06-regressions-closures.json),
[escape regressions](results/owned-bindings-2026-10-06-regressions-escape.json)
and [Rails baseline](results/owned-bindings-2026-10-06-rails.json). Compiler/runtime
hashes are identical across these component records. Earlier regression records
precede the final checkpoint-probe entry macro and binding-harness composition;
matched verification and standalone probes include that composition.
