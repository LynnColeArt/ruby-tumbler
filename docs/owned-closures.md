# Captured bindings and native writer unwinding

Tumbler's standalone branch now compiles ordinary Ruby lambda syntax into owned
closures. A closure can retain its output buffer after its creator returns, share
reassignable locals with other closures, and create nested closures. Reviewed
`begin`/`rescue`/`else`/`ensure` regions handle errors from either bytecode or native
writers. This is a bounded runtime experiment; general blocks, exception objects,
and Rails execution remain open.

## Implemented representation and execution

Prism supplies lexical local depths. The owned frontend keeps those depths in IR;
bytecode compilation resolves each outer reference to a shared cell. Only locals
actually referenced by a nested lambda are boxed. Reads and writes in the creator
and all closures use the same cell, including assignment after capture and
parameter rebinding. Uncaptured locals and lambda parameters remain ordinary
rooted frame slots. Frame entry visits only the set bits in the capture mask,
so ordinary methods skip binding allocation work. Each closure stores its immutable code ID and cell references
in one inline payload; cells also use inline payloads. There is no separate
allocation for either object's initial storage.

The existing iterative cycle collector traces closures and cells along with
Arrays and Hashes. A self-referential closure can form a cycle through its own
binding without leaking. Environments retain only referenced bindings, rather
than the creator's entire frame. Generic VM frames still root all their value
slots during execution; precise per-instruction liveness is future work.

Lambda bodies execute conservatively in bytecode and call native methods through
the existing proof/invalidation seam. A callback can collect, replace an input
String, or replace a method. The next native call checks its current proof and
operands. It cannot restart effects already performed by the closure. The native
writer can still fuse the pure producer's fragments directly into the retained
output destination. Closure dispatch itself is not yet specialized.

Protected regions carry explicit handler targets. When an operation fails, the
VM selects the nearest handler and unwinds its pending cleanup state. Rescue
clauses match reviewed built-in exception classes, in source order; unmatched
errors propagate. Else executes only after normal completion of the protected
body. Ensure saves the pending error, clears it while cleanup executes, and
restores it on normal cleanup completion. A new cleanup error takes precedence.
The saved method-name pointers refer to immutable program metadata; exception
objects and their messages are not represented in this experiment.

Handler and pending-error stack capacities come from static instruction counts,
capped at 64 per frame. Methods without protected regions reserve one entry of
each, rather than paying for the maximum stacks. Call depth remains bounded at
128 and value slots at 512. These are prototype resource limits.

Owned SIGINT cancellation remains latched. An interrupted native writer preserves
its committed complete chunks, then VM unwinding runs ensure once. Cancellation
checks are deferred during cleanup, including its nested native callees, and
re-enabled afterward. This verifies cleanup on cancellation; resuming arbitrary
Ruby code after rescuing a process signal is not implemented.

## Behavioral and lifetime evidence

The unchanged Ruby fixture exercises retained writers, three callback invocations
with failure at each position, collection and input mutation inside callbacks,
method/operator invalidation, shared reader/setter closures, nested captures,
parameter shadowing, cyclic environments, multiple rescue clauses, else, cleanup
errors, frozen output, and partially committed native output. CRuby with YJIT off
and on produces identical protocol results. Seven owned modes in optimized and
ASan/UBSan builds match all 3,568 operations: **49,952 new differential
comparisons**.

A generated-code C probe interrupts a 2,048-chunk native writer with a real signal.
It verifies the complete committed prefix and exactly one native cleanup suffix,
then checks that VM/root/cleanup depths return to zero. The same probe exercises
an error raised inside nested cleanup under collection stress. Escaped closures
retain three objects in the simple writer case: destination, its binding cell,
and the closure. Dropping that closure restores baseline owned heap usage; a
self-referential closure cycle also returns to baseline after collection.

Earlier base-runtime, graph, scalar-consumer, renamed-shape, and output-writer
regressions pass another **130,284 comparisons**, totaling **180,236**. Intentional
sanitizer-fault probes remain part of base verification. Preserved records:

- [New closure/unwind checks](results/owned-closures-2026-10-05-verify.json)
- [Base runtime](results/owned-closures-base-2026-10-05-verify.json)
- [Graphs](results/owned-closures-graphs-2026-10-05-verify.json)
- [Scalar consumption](results/owned-closures-consumption-2026-10-05-verify.json)
- [Renamed shapes](results/owned-closures-shapes-2026-10-05-verify.json)
- [Output writer](results/owned-closures-writer-2026-10-05-verify.json)

## CPU and memory experiment

Each measured call creates a short-lived lambda, captures destination and limit,
clears/reuses its output buffer, and executes the same four-chunk writer. The
failure version raises inside that lambda, rescues outside it, and appends one
cleanup byte. This retains closure and unwind machinery in every owned control.
The remaining three allocations are two captured cells and one closure.

| Scenario | Calls | Materialized native CPU | Fused native CPU | CPU ratio |
| --- | ---: | ---: | ---: | ---: |
| success-small | 200,000 | 0.380496 s | 0.115203 s | 3.30x |
| success-large | 30,000 | 0.242036 s | 0.041685 s | 5.81x |
| rescued-small | 200,000 | 0.398677 s | 0.132145 s | 3.02x |
| rescued-large | 30,000 | 0.233834 s | 0.041737 s | 5.60x |

Table entries are median process CPU times. The materialized native control
allocates eight objects per call; the fused
control allocates three, eliminating five temporary producer objects. The generic
VM allocates fourteen. Large output lowers peak accounted owned heap from
102,488 to 89,994 bytes (about 12%); both controls retain 42,826 bytes after
collection. Tiny output has almost identical peak accounted heap but raises
median peak RSS from 232–234 to 270–272 KiB. Large-output medians change
from 324–326 to 318–320 KiB.
Fewer allocations therefore establish a CPU benefit here, without a consistent
process-RAM saving. In the fixture, escaping captures are correctly reclaimed;
that result establishes reachability, not process-wide RAM savings. Cleared
String buffers continue to retain capacity. Peak RSS, accounted owned heap, and
post-collection retained heap are recorded separately in the
[measurement record](results/owned-closures-2026-10-05-benchmark.json).

Measurements use the pinned Ruby 4.0.7 / Prism 1.8.1 / LLVM 22.1.3 Docker image,
CPU 4 on a shared host, four rotated repetitions in fresh processes, and 2,000
warmup calls. Every scenario compares the timed checksum and complete final
output hash across all five variants. The native controls use the same C driver;
the CRuby off/YJIT references use a Ruby driver. Their full samples are retained,
but cross-driver ratios cannot isolate compiler gains. There are no HTTP latency,
network throughput, Rack executor, or Rails measurements here.

## Supported boundary and next experiment

Supported closures use `->` with zero or plain required positional parameters;
arity is strict. Nested lambdas and lexical rebinding are supported. There are at
most 16 parameters and captured cells per lambda and 256 lambda bodies per unit;
boxed locals must be among the first 64 local slots. A unit remains one class
without inheritance and at most 64 instance methods.

Rescue supports the reviewed built-in classes listed in `OwnedFrontend::EXCEPTIONS`,
plus the default/explicit StandardError, Exception, and NameError groupings.
FrozenError matches RuntimeError. Raising a reviewed class or a literal String
is supported by error class; exception identity, message/backtrace inspection,
`rescue => error`, bare reraising, custom classes, overriding Kernel#raise,
dynamic raise operands, rescue modifiers, and nonlocal control transfers remain
unsupported. Those syntax paths reject compilation. Ordinary blocks, proc/yield,
block passing, optional/keyword/rest/numbered/implicit lambda parameters, and
reflection also reject. Existing reviewed operand/encoding/core-method limits
still apply; unsupported runtime operands retain their explicit diagnostic.

Next measure escape analysis for locally created, immediately called lambdas.
The current three allocations are now a visible cost to attack: a proof could
keep nonescaping bindings in the frame and invoke a known closure body directly,
while retaining real heap cells whenever a closure escapes, is shared, or can be
observed. Exception edges and mutation guards must remain intact. A representative
Rack body follows that experiment; fuller lookup, encodings, native gems, and I/O
are still prerequisites for a replacement Ruby/Rails runtime.

```sh
python3 tools/owned_closures.py build
python3 tools/owned_closures.py verify --cpu 4
python3 tools/owned_closures.py benchmark --cpu 4 --repeat 4
```
