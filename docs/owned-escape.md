# Eliding local lambdas and captured cells

The owned backend now proves a narrow class of Ruby lambdas cannot escape and
expands their bodies into rooted caller bytecode. In the retained writer fixture,
this removes the two captured cells and the closure object: **three allocations
become zero**. Escaping, aliased, inspected, and otherwise unproven closures keep
their existing heap representation. Ruby source and parsing stay unchanged.

This is a bounded component experiment over the compiler-owned runtime. General
Ruby/Rails compatibility, ordinary blocks, reflection, exception objects, and
network execution remain future work.

## Proof and lowering

`OwnedEscape` examines a standalone local assignment to a lambda in a method's
outer statement sequence. The assignment must dominate every use, have exactly
one write to its callable binding, and have a later statement so its assignment
result cannot become the method's return value. Every read of that binding must
be the receiver of an ordinary positional `.call`. Returning it, putting it into
a container, aliasing it, inspecting/freezing it, reassigning it, capturing it in
another closure, or using it before its definition rejects the proof. Lambda
bodies containing another lambda are not expanded by this pass.

Each proven call evaluates its arguments in source order and checks strict lambda
arity before body effects. Own parameters and locals receive fresh compiler-only
names, and nonparameter locals are reset to nil on every invocation. Lexical
captures map back to the caller's bindings, preserving live rebinding rather than
copying a captured value. A remaining escaping closure can still force such a
binding into a shared heap cell; inlined reads/writes use that same cell.

The compiler retains the original bytecode and adds an alternate definition table.
`native` enables proven local expansion; `heap-closures` keeps the original
closure/binding machinery while retaining the same native fused writer and C
benchmark driver. Generic execution also keeps heap closures. `materialized`
expands local lambdas but materializes producer output. Method replacement chooses
the alternate definition for the current body, and native callees retain their
ordinary revision, visibility, operand, and transitive dependency checks.

Expansion has no speculative type assumption and no bailout after effects.
If its slots, handler storage, or residual closure count would exceed prototype
resource bounds, compilation keeps the original method bytecode and records the
reason. The generated proof reports identify eligible bindings, direct call sites,
conservative rejections, and expansion-budget fallback.

Inlined calls retain logical lambda depth with explicit enter/exit instructions.
Handler records save both pending-cleanup depth and logical call depth. Errors
unwind to the appropriate boundary even when the handler is in the lambda body,
while a caller's rescue unwinds the logical lambda frame first. Normal completion
and error propagation both restore depth. This preserves the owned runtime's
128-frame limit without requiring a second physical C interpreter frame.

All expanded values remain in registered caller slots across GC and native
allocation. The VM still roots complete frames; temporary values from an expanded
body can remain rooted until the enclosing method finishes. Fine-grained slot
liveness, lazy cell promotion, and interprocedural escape analysis are open work.
Memory results below apply to the measured lifetime, rather than all Ruby methods.

## Verification

The new fixture includes local readers/setters over the same binding, parameter
shadowing, repeated loop calls with reset locals, calls nested in argument
expressions, live captured-limit reassignment,
arity failure after argument effects, nested rescue/ensure, mixed escaping and
inlined closures, aliases, inspection, preceding reads, callable capture, and
recursive owner calls through a local lambda. Escaping zero-arity closures are
called after their creators return, including a lambda parameter shared by two
nested closures and rebound after collection.

CRuby 4.0.7 with YJIT off/on agrees on the byte/identity/alias/exception protocol.
Eight owned controls in optimized and ASan/UBSan builds match every operation.
The depth-boundary probe separately compares the heap and inlined controls beyond
the owned 128-frame resource limit; it does not claim CRuby has that same limit.
A generated-code C probe checks exact stack-held roots through native String
growth/GC and cancellation inside a local lambda, including exactly one native
cleanup suffix and zero remaining root/frame/cleanup depths. A large expansion
probe confirms budget rejection retains a functional heap execution path.

The broader corpus also found and corrected the controlled mutator's errors:
missing `.replace` on primitive inputs reports NoMethodError, missing arguments
report the reference's IndexError from `fetch`, and frozen Array/Hash inputs report
FrozenError before replacement-type validation. The base SIGINT probe now waits
for a CLI-ready response before sending its timed signal; a parallel run exposed
the old startup timing assumption, while isolated verification passed.

**252,028 differential comparisons** pass across the new and prior corpora,
plus sanitizer-fault, root-lifetime, cancellation, and resource-bound probes.
The new corpus has 4,041 operations and 64,656 comparisons; the strengthened
closure regression has 57,088. Records include source hashes and the immutable
image ID:

- [New local-escape corpus: 64,656 comparisons](results/owned-escape-2026-10-05-verify.json)
- [closures: 57,088 comparisons](results/owned-escape-closures-2026-10-05-verify.json)
- [base: 13,040 comparisons](results/owned-escape-base-2026-10-05-verify.json)
- [graphs: 6,670 comparisons](results/owned-escape-graphs-2026-10-05-verify.json)
- [consumption: 41,216 comparisons](results/owned-escape-consumption-2026-10-05-verify.json)
- [shapes: 128 comparisons](results/owned-escape-shapes-2026-10-05-verify.json)
- [writer: 69,230 comparisons](results/owned-escape-writer-2026-10-05-verify.json)

## Measurements

The heap and inlined variants both execute the native fused writer, verify complete
output, clear/reuse the same String destination, and use the same C driver. Each
call constructs/calls a local lambda; the rescued cases raise inside it and run
outer cleanup. The binding-change case reassigns the captured limit after lambda
creation. These controls isolate local expansion from producer/writer fusion.

| Scenario | Calls | Heap closures CPU | Inlined CPU | CPU ratio |
| --- | ---: | ---: | ---: | ---: |
| success-small | 400,000 | 0.230552 s | 0.070764 s | 3.26x |
| success-large | 60,000 | 0.084676 s | 0.056271 s | 1.50x |
| rescued-small | 400,000 | 0.271993 s | 0.106917 s | 2.54x |
| rescued-large | 60,000 | 0.089249 s | 0.060666 s | 1.47x |
| binding-change | 400,000 | 0.227519 s | 0.056812 s | 4.00x |

Table entries are median process CPU times.

Heap closures allocate three objects per call; expansion allocates zero when the
destination is reused. The small cases reduce median peak accounted heap from
65,477 to 2,693 bytes (96%); the large cases reduce it from 91,037 to 43,333 bytes
(52%). Binding change reduces it from 65,487 to 2,471 bytes (96%). Retained heap
is identical between controls: the input, destination capacity, and program pools
remain live. Timed collections fall from 1,476–1,481 to zero in the small cases
and from 293 to zero in the large cases.

Median process RSS and peak RSS fall by only 10–40 KiB in these fixtures. These
small absolute process baselines do not establish application RAM savings.
The [measurement record](results/owned-escape-2026-10-05-benchmark.json) retains
all 100 samples, including the CRuby and materialized controls.

The pinned image uses Ruby 4.0.7, Prism 1.8.1, and LLVM/Clang 22.1.3. Measurements
use CPU 4 on a shared host, four rotated repetitions in fresh processes, and
2,000 warmup calls. Every scenario compares the timed checksum and complete final
output FNV-1a hash across heap, inlined, materialized, and CRuby off/YJIT variants.
CRuby uses a different Ruby driver and full exception machinery; its recorded
samples do not isolate compiler-only gains. Warmup contributes to peak RSS, and
cleared Strings retain capacity. No HTTP/Rack/Rails measurements were added.

## Reproduction and next boundary

```sh
python3 tools/owned_escape.py build
python3 tools/owned_escape.py verify --cpu 4
python3 tools/owned_escape.py benchmark --cpu 4 --repeat 4
```

The subsequent [streaming body milestone](owned-stream.md) now exercises
`each`/block delivery, close/cleanup, streaming failure, and retained resources
through a Rack host adapter. Interprocedural block escape proofs and
per-instruction slot liveness can next target costs revealed by that broader
workload. Exact output, exception ordering, and GC roots remain acceptance gates
before adding network I/O.
