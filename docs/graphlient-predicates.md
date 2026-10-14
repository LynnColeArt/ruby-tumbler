# Graphlient module helpers and guarded predicate loops

This experiment extends the [literal milestone](graphlient-literals.md) into
unchanged included-module helpers. Tumbler accepts the three terminal argument
classifiers and optionally executes `field_args` and `hash_arg` with native
loops. Each original upstream run records 366 native loop entries, 145 builtin
item predicates and the earlier 394 native indent repetitions.

The loop option remains **experimental and disabled by default**. Compatibility
checks establish a bounded set of behaviors, not complete Ruby/Rails support.
In particular, erased iterator frames cannot supply every event when tracing is
activated inside a callback. Complete query measurements below determine CPU
profitability independently of successful compilation and fewer VM operations.

## Unchanged source and method boundaries

Source remains the corpus's `ashkan18/graphlient` commit
`b311a85d6288e2ddf3a7cf9aeb85139c011382a5`, with no source repair. The real owner
is `Graphlient::Query::Serializer::Arguments`, included in the serializer.
The class frontend now accepts an explicitly selected lexical module owner,
and the loader installs into that module while preserving private visibility.
Original source hashes, ABI, owner and method bodies remain checked.

Supported block syntax is deliberately small: a complete terminal method call
to `reject`, `select` or `detect`, with one plain block parameter and only
`parameter.is_a?(LexicalConstant)` as its body. Captures, multiple statements,
nonlocal returns, block forwarding and blocks within partial method regions
remain unsupported by this frontend extension. Keywords and general block
delivery are not added in this round. The owned runtime retains its existing
separate block implementation and rejects module owners.

Generic execution and failed native entry guards invoke the **original Ruby
method body**, through a rooted captured binding primitive. The original caller
block is forwarded. This preserves the actual block's local names, arguments,
receiver and incoming block if an overridden iterator retains it and later
inspects its `Binding`. A copied call-site block would expose compiler locals;
it is not used for this fallback. `select` always uses its original method body.

Nested block ISeqs record their loading paths. Build-time and application paths
can differ despite identical instructions. The shared body checker normalizes
only those nested ISeq path metadata fields. Source lines, arguments, locals,
catch tables and executable instructions remain compared. Literal operands of
`putobject`, `duparray` and `duphash` stay opaque, even when their data resembles
ISeq metadata. Negative tests reject a changed nested block and distinguish
changed literal operands from load-path changes.

The loader also returns a captured statistics Method per unit. Loading the
module extension after the indent extension no longer makes the latter's
counters inaccessible through the shared support module's current `stats` name.

## Native loops with live callbacks

`TUMBLER_ARRAY_PREDICATE=1` recognizes whole terminal `reject`/`detect` methods
whose Array receiver is a plain parameter read. Before effects, it requires an
exact Array, the current public builtin iterator, a verified tracing adapter and
no tracing history. `detect` includes an additional conservative builtin-`each`
guard in this prototype; pinned Ruby 4.0.7's Array-specific `detect` actually
iterates directly, so this condition is stricter than necessary. An Array subclass, singleton override,
iterator replacement, visibility change or unavailable adapter selects the
original method body. No stack callback can escape to an unknown iterator.

After entry, the loop:

1. Fetches the current element before constant lookup.
2. Runs the lexical constant expression in its original namespace context.
3. Checks that element's live public `is_a?` implementation.
4. Uses public `rb_obj_is_kind_of` for the builtin, or the ordinary source-mapped
   Ruby send for an override, then continues without replaying the callback.

Constant lookup remains inside every iteration. Autoload and `const_missing`
may mutate the Array or replace later predicates/constants; no target is cached
across them. A non-class constant raises only if the selected builtin requires
it: an overridden predicate can accept that value. Arbitrary predicate results
use Ruby truthiness. Array length is reread after callbacks, and no buffer pointer
survives them. `reject` keeps the yielded object; `detect` returns that object's
identity and stops at the first truthy predicate.

Live C values use conservative stack roots across Ruby API calls. Tests compact
the heap while an overridden predicate is suspended in a Fiber, then resume and
check the returned identities. This uses CRuby's heap and collector; it adds no
owned-runtime borrowing or new object representation.

## Two concrete compatibility findings

The ordinary-Ruby diagnostic warms `select` 100 times, then replaces the current
Array slot inside an overridden predicate. On the pinned CRuby 4.0.7 interpreter
the result contains the replacement; with YJIT it contains the old yielded
object. No Tumbler code is installed in that probe. The interpreter behavior
matches the reread in the pinned [Array implementation](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/array.c).
This is an observed implementation discrepancy, not a change to Ruby's intended
semantics or a claim about other Ruby versions. `select` stays in its original
Ruby body while this remains unresolved.

Tracing uses the earlier pinned ELF/sticky-history adapter. Tracing enabled
before entry selects the original method; once enabled, future native entries
remain disabled. If constant lookup enables tracing during an already native
loop, subsequent predicate sends use the real dispatch path. Tests preserve
their actual `:c_call` receivers. A separate diagnostic records the **missing
Array `:c_return` event** from the erased iterator frame. This experimental path
therefore does not preserve complete mid-call iterator tracing. General native
frame reflection, alias/caller inspection and Ractor execution also remain
outside the validated scope. Original-body fallback preserves the retained
block bindings tested here; that is not a proof of every possible frame API.

## Verification and controls

Six controls cover all three accepted module helpers or selective placement:
original-body delegates, native loops, deliberate ELF mismatch, native loops
with both lexical/direct bridge shortcuts disabled, selective native placement,
and selective delegates. Every control runs with YJIT off/on.

- **2,156 focused checks**, including separate fresh-process probes enabling
  tracing inside constant lookup. Cases cover identity/freshness, subclasses,
  private methods, mutation/growth/shrinkage, predicate and constant replacement,
  arbitrary truthiness, exceptional values, autoload, retained block bindings,
  forwarded caller blocks, GC stress, Fiber suspension and compaction.
- **180 loader/frontend checks**: unsafe/partial blocks and owned module support
  remain rejected, changed bodies cannot install, and normalization keeps literal
  operands and instructions distinct. A rescue-bearing method also checks the
  distinct `BeginNode` body shape: it remains supported by the owned frontend
  and explicitly unsupported by this class frontend, without a compiler crash.
  Block and class/module rescue bodies also reject cleanly.
- **1,152 upstream example executions**: all 96 original specs pass in twelve
  runs. Full native placement records 366 native loops and 183 original-body
  delegates; selective native placement records 366 native loops and zero
  delegates in the module unit. Generic/mismatch controls execute no native loops.
- The preceding **2,832 chilled-literal checks and 437 ordinary class checks**
  are rebuilt and rerun separately, plus six original 96-example suite runs.
  **642 Rails tag proof checks** and the pristine owned corpus audit check the shared
  loader and frontend boundaries. The audit returns to **353 / 1,420 isolated
  methods, 0 / 245 complete files and zero compiler exceptions**.

The standalone coverage metric remains separate from installing these CRuby
extensions. No complete serializer, library, Rails application or standalone
executable is produced here.

## Complete query measurements

All controls include complete unchanged query construction and serialization;
every timed output is compared with original Ruby. There is no network or
GraphQL-service execution. `ruby` installs no extension; `repeat` installs only
the earlier indent optimization. Both module controls additionally install an
Arguments unit. Full placement wraps three helpers; selective placement leaves
`directive_args` entirely in Ruby and wraps only `field_args`/`hash_arg`.

Each matrix uses five fresh processes per control/workload/JIT combination,
rotating order, 10,000 warmups and 60,000 small or 10,000 nested timed queries.
Each matrix covers 2,800,000 timed queries. CPU affinity is checked as CPU 4;
affinity is not exclusive core ownership. Containers are sequential, offline,
non-root and limited to 1 GiB/128 processes. Versions remain Ruby 4.0.7,
Prism 1.8.1 and LLVM/Clang 22.1.3 in the pinned image recorded by the reports.

Median CPU microseconds per query, full placement (three wrappers):

| JIT / query | Ruby | Indent only | Original-body delegates | Native loops + delegate |
| --- | ---: | ---: | ---: | ---: |
| off/small | 10.287 | 10.023 | 12.145 | 11.928 |
| off/nested | 152.995 | 154.018 | 189.408 | 188.064 |
| yjit/small | 7.836 | 7.724 | 9.634 | 9.547 |
| yjit/nested | 117.991 | 117.985 | 146.948 | 142.699 |

Median CPU microseconds per query, selective placement (two wrappers):

| JIT / query | Ruby | Indent only | Original-body delegates | Native loops |
| --- | ---: | ---: | ---: | ---: |
| off/small | 10.062 | 9.878 | 11.331 | 10.944 |
| off/nested | 157.051 | 156.200 | 175.979 | 171.819 |
| yjit/small | 8.170 | 8.163 | 9.475 | 8.893 |
| yjit/nested | 116.311 | 121.659 | 140.000 | 135.010 |

Selective native execution uses **8.8% / 16.1% more CPU than Ruby/YJIT**
on small/nested queries, and **9.0% / 11.0% more than indent-only execution**.
Its median improves 6.1% / 3.6% against the corresponding delegate control,
but those gains do not establish profitability against original Ruby. Full
placement uses 20.9–21.8% more CPU than Ruby/YJIT. Off-JIT comparisons also lose.

The selective YJIT small native CPU range is 8.561–9.409 µs versus Ruby’s
7.857–8.887; nested is 131.064–143.623 µs versus 114.455–122.281.
Ranges and raw samples remain in the reports. Frequency/load variation and
the small sample count limit interpretation of small differences; the controls
provide no basis for enabling this transformation generally.

Rounded objects per query are stable in both JIT modes:

| Placement / query | Ruby | Indent only | Delegates | Native loops |
| --- | ---: | ---: | ---: | ---: |
| Full / small | 70 | 64 | 82 | 70 |
| Full / nested | 986 | 888 | 1,182 | 986 |
| Selective / small | 70 | 64 | 76 | 64 |
| Selective / nested | 986 | 888 | 1,084 | 888 |

Each original-body module delegate adds two measured allocations. In the pinned
[binding implementation](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/proc.c),
`bind_call` cannot use its current-entry shortcut after the module method has
been replaced. Its module fallback clones and complements a method entry.
That is a concrete boundary cost worth investigating further, rather than
assuming a bound-call API is allocation-free.

Full placement spends the earlier indent allocation saving on the always-Ruby
`select` delegate. Selective placement preserves the existing **8.6–9.9%**
saving, with **no additional reduction over indent-only execution**. Removing
native loop scaffolding allocations helps the delegate control but does not
reduce the original Ruby loops’ required result objects.

Selective native median post-timing RSS exceeds Ruby in all four combinations:
52.47 vs 52.15 MB (off/small), 52.22 vs 52.00 MB (off/nested), 58.32 vs 57.99 MB
(YJIT/small), and 58.33 vs 58.09 MB (YJIT/nested), in decimal MB. There is no
demonstrated process-memory saving. The extra extension, original method
snapshots and lexical factories have their own retained costs.


The architectural decision is to keep compatibility expansion separate from
profitability. These loops remove per-item Ruby block/type dispatch, but retain
constant/context transitions and fresh method/visibility guards. The real inputs
are mostly empty or short. Future work should measure a larger caller region
that can share proofs within a callback-free interval and remove multiple helper
transitions together. Keyword parameters and block delivery in `append_node`
remain prerequisites, not implemented features. Guard reuse across callbacks
still requires complete invalidation or rechecking; a profile is not a proof.

## Reproduction and evidence

These commands and raw reports describe predicate milestone `828387e`.
The subsequent [binding-reuse experiment](graphlient-bindings.md) changes the
runtime, uses isolated build paths, and supplies its own current regression and
provenance checks. Historical timing fingerprints are retained unchanged.
The later [shared guard experiment](predicate-guards.md) fixes an inherited
Enumerable body identity gap in the original builtin-only guard and measures
corrected public and shared-lookup controls separately.

After the existing external-corpus dependency preparation:

```sh
python3 tools/graphlient_predicates.py build
python3 tools/graphlient_predicates.py verify
python3 tools/graphlient_predicates.py benchmark
python3 tools/graphlient_predicates.py benchmark --placement selective
python3 tools/graphlient_predicate_regression.py
```

The regression driver also rebuilds/reruns the preceding literal/class controls,
checks Rails tag proofs with YJIT off/on, records tracing limits, and re-audits the
pristine corpus. Its provenance section checks the timing artifacts after the
parser repair.

- [Native/module builds](results/graphlient-predicates-2026-10-14-build.json).
- [Focused, loader and original-suite verification](results/graphlient-predicates-2026-10-14-verify.json), including the ordinary-Ruby `select` diagnostic.
- [Full-placement measurements](results/graphlient-predicates-2026-10-14-benchmark-all.json) and [selective-placement measurements](results/graphlient-predicates-2026-10-14-benchmark-selective.json).
- [Regression, corpus summary, trace boundary and artifact provenance](results/graphlient-predicates-2026-10-14-regression.json).
- [Rebuilt literal controls](results/graphlient-predicates-2026-10-14-literal-build.json) and [literal/class verification](results/graphlient-predicates-2026-10-14-literal-verify.json).

Selected reports retain their execution-time source/compiler, native artifact,
image, dependency-lock and upstream-source fingerprints. The final corpus audit
caught an AST-shape regression in the new terminal classifier. Parser guards
now cover rescue-bearing method, block and namespace bodies. Rebuilding reproduces all
measured native artifact hashes exactly, so timing is retained for those same
executables. A separate provenance record preserves the measured and final
compiler fingerprints and the exact parser-only changes; raw reports are not
rewritten with newer source hashes.
