# Original Ruby body bindings: reuse and cost

The [module-predicate experiment](graphlient-predicates.md) exposed two managed
allocations on each original-module-body delegation after native replacement.
This follow-up implements optional receiver-specific binding reuse, tests its
lifetime and ancestry rules, and measures complete unchanged Graphlient queries.

**Decision: keep `TUMBLER_BINDING_CACHE=1` experimental and disabled by default.**
It removes repeated binding allocations but regresses small-query CPU, does not
establish a nested-query CPU win, and gives no consistent process-RAM benefit.
It does not improve the allocation count of the earlier indent-only control.

## Mechanism and guards

On a cache miss, capture a bound Method from the original UnboundMethod. Later
calls for the same receiver can invoke that Method through public
`rb_method_call_with_block`, supplying the current arguments and incoming block.
The Method's receiver is never changed, including during reentrant calls or a
suspended Fiber. Original Ruby ISeqs, lexical constants and retained block
bindings stay in the VM.

A per-unit ObjectSpace::WeakMap holds weak keys and weak values. Each value is a
private TypedData payload containing its receiver, class, include-class context
and lazily populated Methods. The payload strongly marks those references while
it is alive. The map does not keep the payload or receiver alive by itself;
collection can clear a value while its receiver is still alive, which becomes a
safe miss. Active C calls root the payload and Method across Ruby calls.
The type is write-barrier unprotected and marks references conservatively.

WeakMap can be discovered and edited through ObjectSpace. A hit must match the
unit's exact private payload type, receiver identity, current class and current
nearest ancestor context. Foreign objects and another receiver's payload cannot
substitute an implementation. A singleton-class change or a different nearest
include-class forces rebinding. Tests keep an old payload alive while prepending
a second copy of the helper module, then compare `super(args)` evaluated through
the retained original block's Binding against a freshly bound original Method.
Module prepends and compaction are checked too.

The ancestor-search function and builtin WeakMap type identity use the pinned
ELF adapter: exact build ID, exported anchor, appropriate mapped segments and
data bounds/alignment. No private Method layout is read or modified. The type
identity check rejects replacing WeakMap with Hash or WeakKeyMap, which would
change the retention contract. Missing adapters/constants or changed core
binding/storage primitives at installation disable caching. Captured public
primitives remain valid if their Ruby method names are replaced afterward.
Receivers without the owner in their ancestry use the existing bind_call path.

Tracing history disables reuse, as it disables the native predicates. The
experiment retains the previous scope: main Ractor, bounded helper syntax,
original block-binding behavior, and explicit dynamic fallback. General native
frame/caller equivalence and complete mid-call iterator tracing remain outside
that scope. Reusing a bound Method changes outer implementation frames; preserving
its original Ruby body does not establish complete stack-reflection equivalence.
This adds no owned-runtime borrowing or standalone Rails packaging.

## GC fixes found during the experiment

An early payload used ordinary Object as its class. Ruby duplication could copy
the builtin object kind into an incompatible ordinary-object allocation; the
subsequent GC crashed. Payloads now use an anonymous class whose allocator is
undefined, so both `dup` and `clone` raise TypeError. The existing native root
keeper had the same unsafe allocation pattern and receives the same fix,
including when binding reuse is disabled. Neither private object is copyable.

Captured cache Method destinations are registered as GC roots before later
installation allocations. A fresh-process probe runs collection throughout
installation, exercising this initialization boundary as well as later calls.

## Verification

- **5,680 focused checks**: 4,312 predicate checks, 360 loader/frontend checks,
  996 cache checks including load-time collection and fail-closed controls, and
  12 retained-binding ancestry checks. Both YJIT modes are covered.
- **24 original upstream runs**, each with 96 examples and zero failures, cover
  six placement/adapter controls and their six cache-enabled counterparts.
  A further six original suite runs pass in the literal regression harness.
- The rebuilt earlier suites pass **2,832 chilled-literal checks**, **437 class,
  dispatch, lexical-constant and root checks**, and **642 Rails tag checks**.
- **492 instrumented checks** pass in the new C adapter with ASan heap/global
  checks and UBSan. CRuby and the method LLVM IR are uninstrumented. ASan stack
  instrumentation is disabled because noninstrumented CRuby exception unwinding
  left stale poisoned stack state in the first full-suite attempt. Leak checking
  is disabled. These results do not establish stack or whole-VM sanitizer coverage.
  A separately built deliberate payload heap overrun is rejected by ASan,
  confirming the remaining heap checks are active.

The cache tests include weak-value reclamation, receiver reclamation, map
poisoning, forbidden copying, frozen receivers, live constants, saved wrappers,
method replacements, incoming blocks, Fiber suspension, compaction and tracing.
The ancestry checks use the original VM body as their independent reference.

## Complete-query measurements

Source remains `ashkan18/graphlient` commit
`b311a85d6288e2ddf3a7cf9aeb85139c011382a5`; upstream source and dependency locks
are unchanged. The pinned compiler image is
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`
(Ruby 4.0.7, Prism 1.8.1, LLVM 22.1.3, musl). Raw reports also identify the
prepared dependency image and host. Runs execute sequentially on CPU 4, with
five fresh samples per control, rotated control order, 10,000 warmups, and
60,000 small / 10,000 nested timed queries per sample. Two six-control matrices
cover **8.4 million timed queries**. Every timed output matches original Ruby.
The workload includes DSL construction and serialization, with no HTTP,
database or GraphQL execution.

Median process CPU, microseconds/query, compiling all three helpers:

| JIT / query | Ruby | Indent only | Delegate | Cached delegate | Native loops | Loops + cache |
|---|---:|---:|---:|---:|---:|---:|
| off/small | 9.573 | 9.215 | 11.105 | 11.837 | 10.783 | 11.807 |
| off/nested | 143.643 | 142.679 | 173.418 | 167.911 | 167.308 | 170.816 |
| yjit/small | 7.306 | 7.228 | 8.840 | 9.632 | 8.578 | 9.569 |
| yjit/nested | 105.570 | 111.548 | 139.475 | 133.155 | 136.679 | 132.912 |

The selective matrix compiles only `field_args` and `hash_arg`; `directive_args`
remains ordinary Ruby:

| JIT / query | Ruby | Indent only | Delegate | Cached delegate | Native loops | Loops + cache |
|---|---:|---:|---:|---:|---:|---:|
| off/small | 9.631 | 9.366 | 10.740 | 11.591 | 10.194 | 10.674 |
| off/nested | 145.145 | 149.454 | 170.217 | 163.751 | 165.247 | 155.315 |
| yjit/small | 7.840 | 7.630 | 8.852 | 9.328 | 8.727 | 8.702 |
| yjit/nested | 111.206 | 113.370 | 132.216 | 130.470 | 129.052 | 128.729 |

The selective native cache control records **zero hits and zero misses**: there
are no fallback bindings to reuse in these inputs. Its timing and RSS changes
cannot be credited to binding reuse. It provides a control for process variation
and code-layout/startup effects. Compare controls within their own matrix.

Managed allocations/query (small / nested, rounded; both JIT modes):

| Placement | Delegate | Cached delegate | Native loops | Loops + cache | Indent only |
|---|---:|---:|---:|---:|---:|
| All three helpers | 82 / 1182 | 74 / 898 | 70 / 986 | 68 / 892 | 64 / 888 |
| Two helpers | 76 / 1084 | 71 / 895 | 64 / 888 | 64 / 888 | 64 / 888 |

A cold bound Method needs three managed objects, and a new receiver also needs
one payload. With all three delegates, the usual per-query cache cost is ten
objects; with only the select delegate it is four. Reuse amortizes those costs
across later calls on the serializer. Occasional collection within a query
causes extra misses, explaining the small fractional allocation counts in raw
reports. The first YJIT loops+cache sample records about 66.6% hits on the small
query and 97.9% on the nested query.

For all-helper YJIT execution, caching the native path moves the small median
from 8.578 to 9.569 microseconds (+11.6%). The nested median moves from 136.679
to 132.912 (-2.8%), with overlapping ranges of 128.692–138.439 and
128.775–135.333. The latter remains 19.2% above indent-only and 25.9% above
ordinary Ruby in that matrix. It is not an established application CPU win.
Interpreter-mode nested native CPU also rises with caching.

Process RSS does not show a consistent saving. In the all-helper YJIT matrix,
native caching moves small-query median RSS from 58.085 to 58.536 MB and nested
RSS from 58.180 to 58.221 MB (decimal). The selective matrix has variation even
in the zero-hit control. Managed object counts do not measure WeakMap buffers,
Method payload storage or total retained memory.

## Next gate and reproduction

Stop tuning this per-receiver cache. The allocation diagnosis is confirmed, but
caching does not remove the cost of crossing into the VM. Investigate shared
method-dependency proofs and larger executable regions which amortize guards
and transitions. A runtime-supported prepared original-body handle, with context
rooted independently of any receiver, is another candidate to compare rather
than assume profitable. Neither design is implemented by this milestone.

These commands and raw reports describe binding milestone `6c120f9`; run them
at that revision to reproduce its source/artifact fingerprints. The subsequent
[shared guard experiment](predicate-guards.md) fixes an inherited-builtin body
identity gap, uses separate controls and records current verification. The
historical measurements remain unchanged.

```sh
python3 tools/graphlient_predicates.py build --bindings
python3 tools/graphlient_predicates.py verify --bindings
python3 tools/graphlient_predicates.py benchmark --bindings
python3 tools/graphlient_predicates.py benchmark --bindings --placement selective
python3 tools/binding_cache_regression.py
```

The new build paths are isolated from the prior predicate measurements. All 100
artifact fingerprints remain unchanged across verification and timing, and the
regression driver checks timed source/artifact hashes against the final files.
Selected raw evidence: [build](results/graphlient-bindings-2026-10-14-build.json),
[verification](results/graphlient-bindings-2026-10-14-verify.json),
[all-helper timing](results/graphlient-bindings-2026-10-14-benchmark-all.json),
[selective timing](results/graphlient-bindings-2026-10-14-benchmark-selective.json),
[regression and sanitizer checks](results/graphlient-bindings-2026-10-14-regression.json),
and [earlier-suite regression](results/graphlient-bindings-2026-10-14-literal-verify.json).
