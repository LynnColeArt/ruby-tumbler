# Compiler-owned execution experiment

Tumbler now compiles an unchanged Ruby fixture into a static Linux executable
without CRuby. Native candidates and a generic bytecode interpreter share a
tagged value representation, method table, error state, and nonmoving heap.
This is a bounded runtime experiment. It cannot run Rails or general Ruby.
The subsequent [container milestone](owned-graphs.md) extends this design with
Arrays/Hashes, iterative cyclic tracing, and native response graphs; the timing
results below describe the initial leaf-object milestone.

The [producer-boundary result](template-prefix-costs.md) showed why this branch
was worth testing: removing several bridges did not improve complete Rails
requests. Here we can change the execution boundary itself and measure dispatch,
invalidation, generic execution, and representation choices together. Existing
CRuby/Rails experiments remain the broader behavior and application references.

## What is implemented

The frontend still uses Prism 1.8.1 and the existing class-method semantic IR.
There are no new annotations or ownership rules in the Ruby source. The owned
backend rejects an unsupported compilation unit completely; it does not quietly
drop unsupported methods or class-body effects.

The initial compiler emits three kinds of native region; bounded container
construction is added in the [subsequent milestone](owned-graphs.md):

- Inferred Integer/boolean/nil call graphs reuse the existing unboxed LLVM
  analysis, checked arithmetic, and shared work budget. Callees can inline.
- Pure String graphs flatten frozen literals, parameter reads, concatenations,
  and bounded same-receiver calls into fragments. A returned concatenation
  creates one fresh mutable String. Its terminal `bytesize` consumer creates
  no String and does not copy input bytes.
- A direct argument or pooled-literal return passes the tagged value through.
  No input-type check, unboxing, boxing, or heap conversion is necessary.
  Returning a String, large Integer, or callback preserves its object identity.

Native regions use the same values and objects as the interpreter. Small
integers are signed 63-bit payloads; nil, booleans, and the single receiver are
immediate tags. Heap references point to owned String, big-integer, and callback
objects. The experiment targets x86-64 Linux, with its pinned ABI assumptions.

The generic interpreter preserves argument evaluation order, assignments,
conditionals, while loops, Ruby truthiness, and `&&`/`||` short circuiting.
Its ordinary small-integer arithmetic also avoids temporary limb allocation.
Overflow uses sign/magnitude limbs for arbitrary-precision `+`, `-`, `*`, and
comparison. Native overflow or budget failure restarts only a pure region.
Effectful callers remain generic and continue after already executed callbacks.

## Runtime-owned proofs

Each compiled candidate records its root, transitive method-body dependencies,
and relevant core operators. All supported mutation APIs belong to this runtime.
They advance a monotonic revision before publishing a replacement or visibility
change. A proof can therefore be cached until that revision changes. An unrelated
mutation causes one revalidation; a relevant change selects current generic
dispatch. Restoring an original body allows the proof to be certified again.

Root public visibility and current arity are checked on every invocation.
Implicit and explicit-self calls can use private methods, as in the reference
Ruby version. Core-operator visibility is part of specialization validity.
Revision exhaustion refuses mutation rather than reusing a stale version.

This works because the runtime owns every supported mutation route. It is not
an invalidation mechanism that can be attached to arbitrary CRuby execution by
watching a few callbacks. The current mutation protocol installs only existing
compiled bodies, removes them, changes visibility, or selects three reviewed
core replacements. General method generation remains future work.

The warm chain contract performs one dependency scan and 63 cached checks for
64 invocations. The uncached control scans 64 times. The generic control enters
no native candidate. A callback replacing a method invalidates later calls
without repeating the callback.

## Memory and collection

The collector marks exact tagged values from the literal pool, external inputs,
retained handles, the last result, generic frame slots, and temporary native
fragment frames. It sweeps unmarked objects and frees their payloads. Objects do
not move, and byte pointers are acquired after a possible collection. Native
String fragments publish their roots before allocation.

Frame roots currently overestimate liveness: temporary slots stay rooted until
overwritten or the frame returns. The heap's initial collection threshold is
64 KiB and subsequently follows live owned bytes, with a 64 KiB floor. This is
not an arena reset at request completion. Retained aliases can survive arbitrarily
many collections. Error paths remove their frames too.

The initial milestone used leaf heap objects. Arrays/Hashes and iterative
tracing of children and cycles are now implemented in the [container extension](owned-graphs.md).
Closures, finalizers, barriers, moving collection, threads, and native gem pointers
remain unimplemented. Owned heap accounting excludes interpreter
stack space, spare limb capacity, allocator overhead, libc buffers, and compiler metadata; process
RSS is recorded separately. One managed String allocation uses separate object
header and payload allocations internally. This layout is not a settled design.

## Verification

The initial fixture was compared against CRuby 4.0.7 with YJIT off and on.
Both references agree on 1,304 protocol operations. Each is checked in generic,
uncached-native, and cached-native modes, for both optimized and sanitized
executables: **7,824 differential comparisons**.

Coverage includes signed immediate boundaries, up to 1,024-bit random integers,
300-digit values, multiplication, overflow back to managed big integers, loop
budget bailout, default parameters, argument capture before local assignment,
truthiness, short circuiting, UTF-8 and malformed UTF-8 bytes, frozen literals,
retained aliases, method replacement/removal/restoration, visibility, and core
mutation. Callbacks can change later lookup, collect, mutate an input, or raise.
A pre-callback String snapshot preserves its earlier bytes after input mutation.

GC stress collects before every owned allocation, including inside native String
materialization and arithmetic fallback. Separate assertions verify one String
for `render`, zero for `render_size`, tagged returns for multiple dynamic types,
and no leftover frame roots after errors. Eleven unsupported-source probes fail
the build explicitly. Malformed protocol input and unsupported operand operations
produce explicit errors. Long generic execution and bounded-native bailout paths
both respond to SIGINT; this does not establish identical Ruby interrupt timing.

The pinned Alpine image lacks Clang's sanitizer archives but contains GCC 15.2
sanitizer libraries. C code is instrumented by Clang 22.1.3 and linked against
those libraries. Intentional use-after-free, signed-overflow, and leak probes
verify that each diagnostic actually fires. The pure LLVM scalar regions reuse
checked arithmetic; sanitizer results do not constitute a proof of their IR.

The optimized executable is statically linked with musl. ELF inspection confirms
that it has no dynamic section, and the interrupt tests execute it directly on
the host without Docker or Ruby. It is 459,536 bytes including debug information.
This packages the fixture and its small runtime, not an application or server.

## Measured costs

The [verification record](results/owned-runtime-2026-10-04-verify.json) and
[complete measurements](results/owned-runtime-2026-10-04-benchmark.json) preserve
the pinned image ID, source hashes, compiler/runtime versions, and all samples.
The run uses CRuby 4.0.7, LLVM/Clang 22.1.3, a shared Linux host, one process on
CPU 4, 2,000 warmup calls, four rotating repetitions, and no profiler. There are
160 fresh-process timing samples across eight scenarios. Timings include method
entry, validation, execution, result, and checksum work. Build time is excluded.

These are median process CPU seconds per batch:

| Workload | Calls | Ruby, JIT off | Ruby, YJIT | Owned VM | Uncached native | Cached native |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Integer identity | 5,000,000 | 0.517231 | 0.375906 | 0.074200 | 0.085815 | 0.032910 |
| String identity, 64 bytes | 1,000,000 | 0.173843 | 0.106575 | 0.017864 | 0.023387 | 0.007132 |
| Arithmetic call chain | 5,000,000 | 0.754194 | 0.414980 | 0.419213 | 0.085959 | 0.044838 |
| Recurrence, 512 steps | 100,000 | 1.581602 | 0.181721 | 2.771578 | 0.038104 | 0.039534 |
| Renderer, 64 bytes | 500,000 | 0.206864 | 0.171146 | 0.409665 | 0.116466 | 0.111070 |
| Renderer length, 64 bytes | 1,000,000 | 0.411676 | 0.325404 | 0.967434 | 0.019531 | 0.012082 |
| Renderer, 8,192 bytes | 100,000 | 1.675562 | 1.591362 | 1.495561 | 0.412877 | 0.404464 |
| Renderer length, 8,192 bytes | 1,000,000 | 12.766686 | 12.125732 | 14.919259 | 0.019899 | 0.012352 |

The C and Ruby outer drivers perform equivalent checksums with different
execution costs. The identity controls expose that floor: the YJIT chain takes
0.415 seconds while Integer identity already takes 0.376. Do not label the
chain's roughly ninefold ratio a compiler-only improvement or subtract the
identity timings to produce an adjusted claim. Several native batches are
short; all CPU/wall ranges are retained in the raw record.

Within the owned runtime, where the driver and value ABI are shared, compiled
rendering uses about **3.70x less CPU** than generic bytecode at both input sizes
and reduces managed String objects **from four to one per call**. The length
consumer removes all four and its work no longer grows with the bytes it would
have constructed. Its very large ratio reflects elimination of work, not
exceptional copying throughput or evidence about typical application routes.

The recurrence highlights the cost of our simple interpreter: its generic path
is much slower than YJIT, while the compiled path is faster in this bounded
scenario. Caching helps the tiny arithmetic chain relative to rescanning proofs
(0.044838 versus 0.085959 seconds), but provides no measured recurrence benefit
(0.039534 versus 0.038104), and materialized-renderer timing ranges overlap the
uncached control. Mutation ownership makes cheaper guards possible; the benefit
depends on the operation around them.

The 8 KiB renderer's cached-native median peak RSS is 234 KiB, versus 68,004 KiB
for the Ruby/YJIT process. The owned executable implements a tiny fraction of
Ruby and has a much smaller collection threshold and different allocator policy.
This footprint cannot establish the memory of a compatible replacement or a
Rails application. Both owned renderer modes retain 16,978 logical heap bytes
after an explicit collection: live input, final output, and literal pool.
Allocation removal primarily reduces transient objects and repeated copying.
The native large renderer still collects about 20,000 times in 100,000 calls;
collector policy and header/payload layout are worthwhile separate experiments.

## Runtime coverage boundary

| Implemented domain | Explicit boundary |
| --- | --- |
| One method namespace and a synthetic receiver | No general class/module hierarchy, allocation protocol, singleton classes, or reflection |
| Required and immediate optional positional arguments | No keywords, splats, blocks, bindings, or closures |
| Integer arithmetic/comparison and basic equality | No Float, coercion protocol, Numeric subclasses, or complete operator dispatch |
| UTF-8 String concatenation, byte length, frozen literals and a reviewed replacement callback | No general encoding negotiation, String subclasses, String multiplication, or complete String API |
| Local control flow and recursive generic calls | At most 128 generic frames and 100 million bytecode steps per external operation |
| Reviewed host callbacks and current method-table mutations | No Ruby-defined callback bodies, arbitrary metaprogramming, or runtime `eval` |
| Explicit error classes, missing-method names, and callback counts in the test protocol | No Ruby exception object model, rescue/ensure, full messages/backtraces, or OOM equivalence |

Accepted parsing does not imply complete runtime support. Unsupported source
fails compilation; some operand combinations produce `TumblerUnsupportedOperand`
rather than pretending to implement a Ruby method. This boundary is a research
restriction, not a proposal to remove these capabilities from Tumbler's eventual
compatible deployment mode. A full replacement needs a compatible generic
executor for dynamic source and unresolved behavior.

## Reproduction

Use the existing pinned `tumbler-rails-compiler:local` image. No host toolchain
installation is required:

```sh
python3 tools/owned_runtime.py build
python3 tools/owned_runtime.py verify --cpu 4
python3 tools/owned_runtime.py benchmark --cpu 4 --repeat 4
printf 'call render s:6869\ncall render_size s:6869\n' | build/owned-runtime/tumbler_owned native
```

Build outputs contain the generated C program and bytecode tables, pure scalar
LLVM IR, optimized whole-program IR, manifest, and executable. Reports record
the immutable Docker image ID, runtime/compiler versions, source hashes, checks,
and measurements under `benchmarks/results/`.

## Next design gate

Arrays/Hashes, cycles, retained output graphs, mutable aliases, and callback
continuations are now verified by the [container milestone](owned-graphs.md).
Next measure response consumption and longer-lived graphs, and grow class/method
lookup, Ruby-defined closures, and exception unwinding against the CRuby corpus. A realistic
parser/serializer or rendering workload should establish how far the shared
representation helps once most values are not immediate scalars or leaf Strings.

Keep the unchanged Rails/Puma measurements as the application gate. This
standalone experiment gives us an execution design to test; it does not establish
Rails CPU/RAM improvements or replace the work of implementing Ruby semantics.
