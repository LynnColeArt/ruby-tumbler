# Shared method guards and exact builtin bodies

The [binding-cache experiment](graphlient-bindings.md) left repeated method
checks and VM crossings as the next gate. This milestone shares lookup work,
precomputes method IDs and independently removes an unnecessary iterator
assumption. It also fixes a real builtin-identity gap in the existing native
Array predicates.

**Result:** across 5.6 million timed complete queries, the combined path's YJIT
CPU medians are about 8% below the reproduced previous native version and close
to original Ruby. CPU ranges overlap Ruby, allocation counts stay at the earlier
indent-only level, and process RSS does not consistently improve. The new
options and the broader native-predicate experiment remain disabled by default.
This is selective compilation of two unchanged helpers, not a standalone Rails
compiler or a Rails request performance result.

## Stable body proof, live dispatch

A builtin flag does not uniquely identify an implementation. Removing
`Array#reject` reveals `Enumerable#reject`, also marked builtin. With a custom
`Array#each`, the original helper must execute that inherited iterator. The
previous native guard accepted it and ran its own Array loop instead.

The fresh-process diagnostic reproduces this on the prior binary with YJIT off
and on: ordinary Ruby returns `[]` and calls the custom `each` once; the prior
compiled path returns `[nil]` and never calls it. Every corrected variant agrees
with Ruby. Removing `Array#detect` similarly exposes an Enumerable body; this
matters particularly when eliminating the old conservative `each` dependency.

Native predicates now require exact body identity in addition to builtin and
visibility checks. Installation captures off-table VM method-entry clones for
the three original primitives: Array reject/detect and Kernel is_a?. Capture
requires the expected owner, builtin status and a CFUNC definition. The clones
are GC roots and keep their definitions alive. Installed entries can be replaced
or rewritten for refinements without rewriting these snapshots. No receiver
or per-call Method is retained by this mechanism.

On each guard, dispatch is resolved again. The current entry must refer to the
captured definition and have the required flags. Predicate dispatch is checked
after each lexical constant lookup, so a callback's method change is visible
without replaying lookup or earlier effects. An iterator selected before a
callback finishes that same active body; its replacement is used on the next
call. Unknown implementations receive the existing whole-original-method
fallback, preserving real escaping Ruby blocks and caller blocks.

The corrected public-API control retains its builtin/visibility API checks and
adds a raw-entry body check. The shared variant obtains the current callable
entry once through CRuby's existing cache, then checks body identity and flags
from that same entry. CRuby maintains dispatch-cache invalidation. Tumbler does
not retain a mutable dispatch proof across calls or rely on an old entry's
invalidation bit as a universal epoch: some VM invalidation paths discard cache
entries without setting that bit on every old entry.

## Pinned private metadata

The adapter reads method-entry flags, definition identity and owner, plus the
CFUNC tag at capture. It asks the VM to clone entries; it does not rewrite
installed entries or private fields. The definitions are from pinned CRuby
`229531a6cfbf07e3caef30dbac24a2a3f3fed482`
([method.h](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/method.h),
[method lookup/invalidation](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/vm_method.c)).
The regression report records the source hashes.

Layout reads are enabled only for the tested x86-64 library SHA-256
`99a0f56297c9b5f39b0fc75119e74842e49685a370aaa9acaa5399cb51d675f0`.
The loaded ELF must also match the manifest's build ID and exported anchor;
private function addresses must fall in executable segments. Startup compares
the flag interpretation with public APIs. Unknown libraries, disabled layout
proof or ELF mismatch select original Ruby execution. Tests exercise the latter
two controls separately. This is an experimental ABI seam, not a portable public
Ruby API.

The existing scope remains: exact Arrays, bounded terminal block syntax, main
Ractor, and no promise of general native-frame reflection or complete tracing
activated during a native iterator. These compatibility limits still prevent
promotion even if a timing sample looks favorable. Source parsing and the
accepted Ruby syntax are unchanged; select remains in its original VM body.

## Independent changes

- `TUMBLER_PREDICATE_IDS=1` interns fixed guard names at installation. Optimized
  IR confirms that the old variable `names[kind]` executes a dynamic `rb_intern`
  call per helper invocation. Ruby's header already caches literal-name interns;
  the experiment does not claim to remove a hash lookup for every literal use.
- `TUMBLER_PREDICATE_GUARDS=1` shares builtin/body/visibility lookup. It still
  resolves current dispatch every time, including after callbacks.
- `TUMBLER_PREDICATE_EACH_GUARD=0` removes the unrelated `each` dependency only
  after proving the actual Array-specific detect body. The pinned Array body
  has its own loop. The retained guard in the separate lookup-only control
  mirrors the earlier basic/bound check; it is not a body Tumbler executes.

The combined control enables all three. Receiver binding reuse stays off.
The prior native control is rebuilt from Git commit `6c120f9`, and its manifest,
expected VM bodies, method IR and native library reproduce their recorded
hashes exactly. It is included for timing and the identity-gap diagnostic, and
is not a correctness candidate. The corrected control makes the cost of the
additional exact-body proof visible rather than hiding it in a new baseline.

## Verification

- **4,590 focused checks:** 2,868 predicate checks, 240 loader/frontend checks,
  1,200 mutation checks across 350 fresh processes, 246 lifetime/load-GC checks,
  and 36 startup-mutation checks. The old binary's two deliberate mismatch
  diagnostics are reported separately from passing checks.
- **16 original Graphlient suite runs**, each with 96 examples and zero failures,
  cover the five native controls, ELF mismatch, layout mismatch and full-context
  fallback with YJIT off/on. A further six original runs pass in the preceding
  literal regression harness.
- **698 instrumented checks** pass on the combined C adapter with ASan heap/global
  checks and UBSan. As in the previous milestone, CRuby and method LLVM IR are
  uninstrumented, ASan stack instrumentation is disabled for uninstrumented VM
  exception unwinding, and leak checking is disabled. This is not whole-VM or
  stack sanitizer coverage.
- Rebuilt regressions pass **2,832 chilled-literal checks**, **437 class/dispatch/
  constant/root checks**, and **642 Rails tag checks**.

Tests include private/protected methods, replacement, removal, undefinition,
aliases, prepends, restored definitions, inherited Enumerable implementations,
leaf and subclass cache invalidation, callback changes and active iterator
replacement. Startup changes include removal, replacement, private visibility
and refinement wrappers. Lifetime probes verify 40 native entries and 100
builtin item checks after repeated collection/compaction, including collection
through installation. Timed lookup counters are checked independently against
native loop and item counts.

## Complete unchanged query measurements

Upstream remains `ashkan18/graphlient`
`b311a85d6288e2ddf3a7cf9aeb85139c011382a5`, with unchanged source and dependency
locks. The compiler image remains
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`:
Ruby 4.0.7, Prism 1.8.1, LLVM 22.1.3 and musl. Reports identify the dependency
image and host. Eight controls rotate through five fresh samples each, with
YJIT off/on, sequential CPU-4 execution, 10,000 warmups and 60,000 small /
10,000 nested timed queries per sample. Total: **5.6 million timed queries**.
Every timed output matches original Ruby.

Only `field_args` and `hash_arg` are compiled in the module; `directive_args`
stays Ruby. The earlier indent optimization is included in every native control.
The workload includes complete DSL construction and serialization, without
HTTP, SQL or GraphQL execution.

Median process CPU, microseconds/query:

| JIT / query | Ruby | Indent only | Prior native | Corrected control | IDs | Lookup | No each guard | Combined |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| off/small | 10.463 | 10.334 | 11.221 | 11.622 | 10.808 | 11.230 | 11.412 | 10.071 |
| off/nested | 153.302 | 162.517 | 166.712 | 164.776 | 156.771 | 172.600 | 171.996 | 153.431 |
| yjit/small | 7.609 | 7.818 | 8.443 | 8.991 | 8.337 | 8.421 | 8.970 | 7.782 |
| yjit/nested | 117.049 | 118.355 | 127.821 | 129.710 | 119.418 | 128.727 | 131.181 | 117.481 |

With YJIT, combined CPU is 7.8% below prior native for the small query and 8.1%
below it for the nested query; it is 13.5% / 9.4% below the corrected control.
The combined medians remain 2.3% / 0.4% above original Ruby. Its small range is
7.413–8.581 microseconds versus Ruby's 7.374–8.986; nested is 111.742–124.489
versus 113.132–119.402. Ranges also partly overlap the prior native control.
There is no established CPU dominance over ordinary Ruby.

ID caching alone accounts for much of the improvement. Lookup sharing alone
shows a modest small-query change and little nested-query change; removal of
`each` alone does not improve the medians. The combined result supports the
composition, not a claim that one guard optimization produces the whole gain.
Interpreter-mode ranges are broad and overlap substantially.

Managed allocations remain **64 / 888 per query** in every native/indent control,
versus Ruby's **70 / 986**. That retains the earlier 8.6–9.9% reduction; this
milestone adds no per-query allocation saving. The combined path performs eight
current callable lookups per small query and 124 per nested query. The control
retaining the unrelated `each` check performs eleven and 173 respectively.
Snapshots and method IDs are prepared outside timing.

There is no consistent RSS reduction. Combined YJIT median RSS is 58.335 MB on
the small query and 58.167 MB on nested, versus prior native 58.352 / 58.069 MB
and Ruby 58.102 / 58.028 MB (decimal). Lower managed allocation counts do not
establish lower process RAM.

## Next gate and reproduction

The guard experiment materially narrows the prior native CPU gap and establishes
an exact-body dependency seam. Further per-call caching is not the next target.
Expand toward a larger unchanged caller region, with keyword/block support and
fallback checkpoints that cannot replay effects. Compare its CPU and memory
against original Ruby and the combined selective control. VM transition costs,
complete tracing and general frame compatibility remain open.

These commands and reports describe guard milestone `82274e4`; use that revision
to reproduce its source/artifact fingerprints. The subsequent
[native-signature experiment](native-signatures.md) changes the calling adapter,
retains these historical measurements and records its own current controls.

After the existing external corpus/dependency preparation:

```sh
python3 tools/graphlient_predicates.py build --guards
python3 tools/graphlient_predicates.py mutations --guards
python3 tools/graphlient_predicates.py verify --guards
python3 tools/graphlient_predicates.py benchmark --guards
python3 tools/predicate_guard_regression.py
```

The build reconstructs its prior control from the local Git history. Regression
reference downloads, when needed, are pinned by commit and content hash. Build,
verification, mutation and timing source/artifact hashes are checked against
the final files. Raw evidence:
[build](results/graphlient-guards-2026-10-14-build.json),
[mutation matrix](results/graphlient-guards-2026-10-14-mutations.json),
[core/upstream verification](results/graphlient-guards-2026-10-14-verify.json),
[timing](results/graphlient-guards-2026-10-14-benchmark.json),
[regressions and instrumentation](results/graphlient-guards-2026-10-14-regression.json),
and [preceding-suite verification](results/graphlient-guards-2026-10-14-literal-verify.json).
