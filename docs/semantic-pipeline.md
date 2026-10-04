# Shared Ruby semantics before native lowering

Implemented on 2026-10-04. Both compiler entry points now use a shared semantic
pipeline, and selected class instance methods can use the earlier inferred,
unboxed call-graph optimizer. The output remains CRuby extensions.

The subsequent [continuation milestone](continuations.md) now specializes one
terminal scalar suffix after effects. The implementation and measurements below
describe this earlier shared-pipeline milestone and its saved artifacts.

## The design problem

The isolated kernel compiler could infer signatures and fuse calls, while the
Rails class frontend immediately converted calls and constants to `bridge`
nodes. The class build bypassed the earlier optimization passes. LLVM consequently
received runtime calls where the compiler needed Ruby receiver, argument, lookup,
and effect information. Improving each bridge separately left that split intact.

The first vertical slice now follows this order:

```text
kernel or class source
        |
shared IR: Ruby sends, lexical constants, locals, branches, object operations
        |
conservative effect summaries + guarded primitive candidate analysis
        |
unboxed pure call graphs       generic backend projection
        |                              |
native scalar kernels          rooted VALUE slots + live Ruby bridges
        +------------------------------+
                    |
              LLVM optimization
```

`compiler/semantic_pipeline.rb` preserves `ruby_send` nodes with method names,
receiver expressions, implicit/literal-self/explicit dispatch, positional
arguments, keywords, source lines, and context requirements. The class frontend
also preserves `lexical_constant` nodes and their original paths. The emitted
`semantic-ir.json` includes lexical scopes, call-site recipes, identifier/literal
pools, conservative effects, and guarded candidate reports. Only the generic
backend projection converts those operations into bridges.

Existing string, byte-view, and response-fusion passes still consume compatibility
projections in the kernel build. Their migration to semantic operations remains
work ahead. This is a shared semantic foundation and one connected optimizer.

## What is proved, and what remains unknown

Unresolved sends, constant lookup/autoload, string conversion, and heap
construction retain conservative callback, heap read/write, allocation,
exception, and safepoint effects. These summaries describe generic Ruby
operations. The existing Integer and typed-call analyzers separately prove a
bounded candidate graph: immediate Integer/boolean/nil values, local computations,
compatible branches, and bounded pure loops/calls. Input, built-in operator, and
transitive method guards establish the assumptions at runtime. The typed interior
has no Ruby calls, heap allocation, safepoints, or externally visible writes.
It encodes the final immediate Ruby result at the root exit.

For instance receivers, a pinned method-entry adapter compares dependencies
against live lookup on the actual receiver. Singleton overrides, subclass
overrides, prepends, removal, and redefinition retain dynamic dispatch. Captured
entries stay GC-rooted. Custom `method_added` hooks disable graph capture, and
an ELF build-ID mismatch disables it as well. Visibility changes can
conservatively invalidate an entry. Optional immediate defaults are filled
before input guards; omitted callee arguments remain generic when they do not
match a complete inferred signature.

The existing bounds remain: 16 variants, 32 static calls, eight active analysis
frames, 512 analyzed nodes, and one shared work budget of 2048 charges for calls
and loop tests. Overflow or budget exhaustion propagates to the root. Restarting
its generic body is safe because the candidate has performed no visible effect.
Generic loops retain interruptible safepoints.

An effectful caller stays generic, and may subsequently call a separately guarded
pure method. For example, `callback.call(); chain(value)` executes the callback
once and checks the later region against any method changes it caused. A pure
suffix inside that same effectful body is **not yet specialized**. It requires
continuation state and a fallback after the effect, including live locals and
aliases. General escape/lifetime analysis, heap shapes, path-specific String
snapshots, and movable native roots remain unimplemented. Existing experimental
class-path compatibility restrictions still apply.

## Verification

The milestone passes **32,205 differential and boundary checks**, plus the pinned
Rails app's **12 tests / 48 assertions**:

| Coverage | Checks |
| --- | ---: |
| New class controls/lookup probes, class/dispatch/constants/roots/tag regressions, production HTTP | 2,898 |
| Earlier generic/arithmetic/string/scalar compiler suite | 13,450 |
| Earlier inferred-signature call suite | 5,505 |
| Earlier response/call-fusion suite | 2,716 |
| Earlier derived byte-view suite | 7,636 |

New tests exercise transitive replacement, inheritance, singleton methods,
private/protected changes, method removal/undefinition/missing, prepends,
operator replacement/visibility, custom definition hooks, and mismatched runtime
identity in fresh processes. They also test callback/mutation counts,
exceptions, argument/keyword boundaries, immediate defaults, overflow, work
budget exhaustion, interruption, GC stress, and compaction. Counters confirm
that the intended native and generic controls actually execute.

Production HTTP checks compare unchanged Ruby with newly compiled controller/tag
units, preserving response hashes, authentication, CRUD, escaping, and CSRF.
The controller selects two empty actions (`show` and `edit`) as immediate-nil
regions; the tag method remains effectful and uses its earlier guarded
interpolation path. These checks establish regression coverage, without a new
Rails CPU or memory claim.

## Scoped performance experiment

The fixture calls `fold(7, 64)` one million times, after 2,000 warmup calls,
with an expected result of 71. Each sample uses a fresh process, with three
rotating repetitions of Ruby, generic class compilation, and native class
specialization. CPU affinity is verified as CPU 4 in the container. The CPU is
shared with the host; these are single-thread fixture measurements.

| JIT | Ruby CPU seconds | Generic CPU seconds | Specialized CPU seconds | Ruby / specialized |
| --- | ---: | ---: | ---: | ---: |
| YJIT | 0.3157 | 10.1446 | 0.1028 | 3.07x |
| Off | 2.1419 | 10.1318 | 0.1276 | 16.79x |

These are medians of three samples. Specialized CPU ranges are 0.1024–0.1238
seconds with YJIT and 0.1223–0.1614 without it. The generic class control is
about 32x slower than YJIT here; eliminating per-operation bridges changes the
result substantially. Both native and generic controls retain dynamic fallback.
All samples allocate 11 measurement objects across one million calls, with no
per-call allocation benefit. Median post-GC RSS is 15,816/15,916/15,928 KiB for
Ruby/generic/native with YJIT and 15,092/15,276/15,508 KiB without it. Median peak
RSS is 15,908/15,916/15,928 KiB with YJIT and 15,204/15,276/15,508 KiB without it.
The extension grows from 42,640 to 51,664 bytes (21.2%).

Immediate inputs/results already avoid heap allocations in Ruby, so this
experiment tests CPU work and representation boundaries. It does not establish
a Rails speedup or memory reduction. Tiny kernels and code-size/guard costs
remain relevant limitations.

Selected evidence: [verification](results/semantic-verify.json),
[regression summary](results/semantic-regressions.json),
[YJIT controls](results/semantic-benchmark-yjit.json), and
[JIT-off controls](results/semantic-benchmark-off.json). Reports retain image,
runtime, JIT, workload, affinity, artifact hashes, and source hashes.

## Reproduction

Use the existing `tumbler-rails-compiler:local` image: CRuby 4.0.7 revision
`229531a6cfbf07e3caef30dbac24a2a3f3fed482`, Prism 1.8.1, LLVM/Clang 22.1.3,
Rails 8.1.2, SQLite 2.9.0, and Puma 7.1.0. The image is
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
Rails fixtures use the prepared, pinned `mfmfuyu/store` application
at commit `32aa59370d4dd010ee2a5e21beea12adfc2bc9c4`.

```sh
python3 tools/semantic.py build
python3 tools/semantic.py verify
python3 tools/semantic.py benchmark --jit yjit --cpu 4
python3 tools/semantic.py benchmark --jit off --cpu 4
```

Build outputs use `build/semantic/`, preserving historical measured binaries.
`TUMBLER_DISABLE_SEMANTIC_SPECIALIZATION=1` disables the shared primitive paths
for a generic control; earlier kernel string/view/fusion options are independent.
`TUMBLER_BOUNDARY_UNITS` lets Rails regression runners select the new units.

Next, migrate virtual String/byte-view facts to the shared operations and prove
one effect-aware region with a real continuation. Broader rendering and derived
ORM views can then share representations and lifetime boundaries through their
callers. Static asset lookup remains an independent workload experiment.
