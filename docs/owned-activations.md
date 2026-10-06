# Native activation control flow

The compiler now specializes reviewed VM instructions into native C control
flow for methods and closures. This removes instruction decoding while retaining
live calls, shared bindings, roots, and exception handling. On the streaming
component it uses **14–17% less CPU** than borrowed blocks executing through the
VM. Allocations and GC work remain unchanged. Executable size and process RSS
increase. This is a CPU experiment in the bounded owned runtime, not a Rails
compiler or memory saving.

## Implemented lowering

`OwnedActivation` reads the existing VM operation bodies and marked frame
prologue/epilogue from `runtime/owned_runtime.c`. It emits one native function
per alternate method definition and closure, with static labels replacing
instruction dispatch and static handler targets replacing exceptional program
counter dispatch. Slot, parameter, capture, cell and handler dimensions become
compile-time constants. Ordinary heap operation bodies are shared, rather than
independently reimplemented in a second backend.

The native frame publishes the same roots, boxes the same captured locals, and
preserves ordinary versus strict block arity. It retains every logical
instruction's cancellation check, work-budget check and counter. Exceptions
pop the same handler/local-depth state, rescue clears the same error, and ensure
restores the same pending error. There is no post-effect replay. The shared
compiler-private bridges preserve live operators, calls, collection, and block
promotion when replacements can retain the block.

Existing scalar/string/graph/consumer/writer candidates retain their original
proofs and priority. Native activation is the ordinary execution path after
those candidates are unavailable or decline before effects. Replacement methods
select their own current definition and calling convention. An instruction the
activation emitter cannot lower retains a VM definition. The current fixture's
instruction bodies all lower successfully. The reviewed source extraction is
prototype scaffolding tied to the VM's case formatting and jump conventions;
future instruction changes must update and verify that seam.

## Work profile and controls

A separate `--profile` build counts logical opcodes. Timed executables omit that
histogram instrumentation. Hardware CPU sampling was not used; the host reports
`perf_event_paranoid=4`. Instruction counts identify execution work, not the
fraction of CPU spent on each instruction.

Successful `.reuse` calls still execute **258 logical instructions in eight
activations**, including three block activations and five method activations.
**105 instructions are moves**, with another 20 nil loads and 21 Integer loads.
The native compiler can optimize generated statements, but this pass retains
the slot/frame representation and per-instruction checks. It does not establish
that 41% of CPU is spent moving values.

| Control | Iterator expansion / borrowed blocks | Native block activations | Native method activations | Objects / logical instructions per call |
| --- | --- | ---: | ---: | ---: |
| `block-vm` | Enabled | 0 | 0 | 2 / 258 |
| `native-blocks` | Enabled | 3 | 0 | 2 / 258 |
| `native` | Enabled | 3 | 5 | 2 / 258 |

All three controls use the same executable, outer C driver, heap representation,
method guards and instruction budget. `heap-calls` and `heap-closures` keep
activation lowering disabled so they remain allocation controls. Other existing
native modes exercise lowering alongside their selected older optimization.
The `generic_calls` counter still counts these ordinary logical activations;
`native_activations` reports the subset executed by generated native functions.

## Verification

The expanded corpus passes **106,590 differential comparisons**: 4,845 operations
across eleven modes, with optimized and ASan/UBSan builds, against CRuby with
YJIT off and on. New source cases put rescue and nested ensure inside application
blocks, replace callees during callback execution, and check exception priority
and partial event writes. Existing streaming cases cover replacement-retained
blocks, later binding writes, Array mutation, frozen values, byte retention,
producer/consumer failures and close.

**2,900 Rack::Lint cases** pass across five controls and two builds. The native
root probe forces collection and interruption inside active blocks, checks
retained bytes after source release, invokes a heap-retained replacement block,
and verifies root/depth cleanup after recursive stack overflow. It tests heap,
expanded-iterator, borrowed VM, native-block and full-native paths under address,
undefined-behavior and leak sanitizers. Resource-budget expansion fallback also
remains verified.

Rebuilt base, graph, consumption, shape, writer, closure and escape suites add
252,028 comparisons for **358,618 total**. The base sanitizer capability probes
and signal/root checks pass. The unchanged Rails baseline passes 12 tests and
48 assertions. No new Rails performance result is claimed.

## CPU and memory

Median process CPU seconds from four rotated repetitions:

| Workload | Calls / chunk size | Borrowed VM | Native blocks | Native methods + blocks | Full-native CPU ratio | Ruby/YJIT |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Small success | 400,000 / 64 bytes | 1.236532 | 1.180600 | 1.020927 | 1.21x | 0.215203 |
| Large success | 60,000 / 8,192 bytes | 0.240128 | 0.238927 | 0.206373 | 1.16x | 0.962405 |
| Producer failure after first chunk | 400,000 / 64 bytes | 1.093704 | 1.077747 | 0.916608 | 1.19x | 0.552338 |

Native blocks alone remove about 4.5% of small-body CPU, 0.5% of large-body CPU,
and 1.5% on failure. Lowering surrounding methods provides most of the measured
benefit. Full-native sample ranges are below VM sample ranges in these sets.
Ruby/YJIT remains about 4.7x cheaper on small bodies and 1.7x cheaper on failure;
its large-body result includes a different outer driver and copying costs.
These are component measurements on a shared host, not deployment speedups.

Allocations stay at two objects per call. Collections are identical: 1,111 for
small/failure and 270 for large bodies. Retained heap is identical (2,044 bytes
small/failure; 26,428 large); peak accounted heap remains around 65 KiB. Compared
with the same-executable VM control, full native execution increases median peak
RSS **54–66 KiB**: 488→552 KiB small, 552→606 KiB large, and 488→554 KiB on
failure. There is no memory saving.

An additional build uses the preceding compiler (`629442c`) on exactly the same
assembled Ruby source and pinned toolchain. The `llvm-size` text field grows
273,057→455,513 bytes (**67%**); data grows 36,960→38,008 bytes and BSS stays
3,864 bytes. The unstripped executable grows 732,064→1,245,128 bytes (**70%**),
including debug data. This separate code-size comparison is not the timed
same-executable control and does not measure application RAM.

## Records and reproduction

Selected records: [verification](results/owned-activations-2026-10-05-verify.json),
[work profile](results/owned-activations-2026-10-05-profile.json),
[measurements](results/owned-activations-2026-10-05-benchmark.json),
[identical-source footprint](results/owned-activations-2026-10-05-footprint.json).
Rebuilt regression records use `owned-activations-*-2026-10-05-verify.json` in
`docs/results/`, including the Rails baseline.

```sh
python3 tools/owned_activations.py build
python3 tools/owned_activations.py verify --cpu 4
python3 tools/owned_activations.py profile --cpu 4
python3 tools/owned_activations.py benchmark --cpu 4 --repeat 4
python3 tools/owned_activation_footprint.py
```

The harness assembles the unchanged streaming class and additional activation
cases into one temporary source file; CRuby and Tumbler read exactly that file.
Records retain its hash and original source hashes. The footprint harness
extracts only compiler/runtime files from the recorded prior commit into an
ignored temporary directory. It does not alter the current checkout.

All builds use the pinned Ruby 4.0.7 / Prism 1.8.1 / LLVM 22.1.3 image with Rack
3.2.4. Timing uses CPU 4, fresh processes, four rotated repetitions and 2,000
warmup calls. Complete final byte hashes, counts and checksums agree. Warmup
contributes to peak RSS, and reused buffers retain capacity. No network server
or general Ruby execution is included.

## Next experiment

Removing dispatch alone does not solve the representation cost. Next test SSA
values with rooted checkpoints at collection/callback/exception boundaries,
keeping addressable shared bindings where Ruby can observe them. That can
eliminate unnecessary slot movement and frame initialization without weakening
live dispatch or replaying effects. Measure precise root liveness and code size
alongside CPU; generated native code for every cold body currently costs memory.
Also isolate host container allocation costs with the existing inline-storage
control. Keep the same failure/retention corpus before widening classes or I/O.
