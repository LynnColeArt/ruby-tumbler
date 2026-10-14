# Unchanged Graphlient literals and guarded repetition

Tumbler now installs the unchanged private
`Graphlient::Query::Serializer#indent` as a native CRuby extension method.
An optional terminal-region optimization removes its temporary chilled String
and generic native-frame machinery. Complete query construction allocates
**8.6–9.9% fewer objects than original Ruby**. Longer YJIT measurements establish
an improvement over the generic compiled control, but **no CPU win over Ruby
or consistent process-RAM saving**. Literal repetition remains disabled by default.

This is one compiled method in a real library. The rest of the serializer,
its included modules, query DSL, and dependencies still execute in CRuby.
Standalone Graphlient, general Ruby compilation, and native Rails execution
remain future work.

## Source and execution boundary

The [external corpus](source-corpus.md) selected Graphlient before compiler
inspection. Its traced original tests enter `indent` 394 times, making it an
exercised compatibility candidate rather than a demonstrated CPU bottleneck.
Source is pinned to `ashkan18/graphlient` commit
`b311a85d6288e2ddf3a7cf9aeb85139c011382a5`. There is no application-source repair
for this project. Its prepared dependency image and resolved bundle are the
same frozen inputs as the passing original baseline.

The original method returns `'  ' * @indents`. The loader checks the original
source hash, Ruby ABI, owner and method bytecode before installing the native
entry, and restores its private visibility. No upstream source is rewritten.
Full original specs run with the extension installed before test execution;
the benchmark separately compares complete query output to original Ruby.

## Preserve chilled literals first

Under the pinned Ruby 4.0.7 defaults, a String literal without a freeze directive
is chilled: it is fresh and mutable, but its first mutation can emit a
deprecation warning. Debug mode can also report where it was created.
Replacing it with either an ordinary mutable String or a pooled frozen String
would change observable behavior.

The class frontend retains a distinct `chilled_string` semantic operation.
Generic lowering invokes a rooted VM literal factory compiled with the original
encoding, source filename, line and unspecified freeze policy. All-octal byte
escapes keep binary data and JSON/source encodings separate. CRuby creates the
actual object and warning state; Tumbler does not manufacture private String
flags. Literal factories invoke the actual Proc through the C API, bypassing
an overridden `Proc#call`.

If a send receives a chilled String, the native bridge retains its source-mapped
Ruby call context. This preserves mutation-warning locations even when a
conversion callback enables warnings partway through the operation. The
read-only flag test follows the pinned public header's `rb_check_frozen` test.
Other sends retain the existing dispatch controls.

The owned runtime still explicitly rejects chilled literals; it has neither
these VM factories nor an equivalent warning implementation. Its unchanged
corpus re-audit remains **353 isolated methods accepted out of 1,420**, with
**0 complete files compiled out of 245** and no unexpected compiler exceptions.
The new class-backend capability must not inflate that separate coverage metric.

## Remove only a proven temporary

With `TUMBLER_LITERAL_REPEAT=1`, the compiler recognizes a complete terminal
method body containing a chilled literal multiplied by one parameter or instance
variable read. Effectful argument expressions, intermediate statements, and
later consumers are outside this region.

At every entry it checks a nonnegative immediate Integer count and the live,
public, original `String#*` implementation. The public `rb_str_times` API then
repeats an immutable literal carrier and returns a fresh ordinary mutable String.
The builtin cannot retain or expose its input for this immediate argument.
The temporary literal and generic rooted frame can therefore be omitted.
An override, private operator, coercion, negative/large count, or unavailable
adapter takes the complete generic path, preserving the actual fresh chilled
receiver and normal lookup. No effectful callback is repeated on fallback.

Tracing can expose a C method's receiver, so the optimization also requires
that tracing has never been enabled. The experiment reads the pinned VM's
sticky `ruby_vm_event_enabled_global_flags` mask, which only accumulates events,
including events enabled by other Ractors. Once nonzero, repetition stays
disabled even after tracing ends. The adapter verifies the loaded ELF build ID
and existing exported anchor, then checks the data address's segment bounds,
read/write permissions and alignment. Missing symbols or a mismatched build
select generic execution. This is an experimental version-specific read, not
a portable tracing API or a proof of general Ractor support.

Files using lexical `using` are explicitly rejected by the class frontend.
Copied call contexts and builtin guards do not establish refinement semantics.
The native method remains a C entry: this experiment does not establish original
Ruby method-body `:line`/`:call` tracing. Its tracing tests specifically preserve
the real `String#*` receiver, including callback mutation.

## Verification

Generic, repetition-enabled, and deliberately mismatched-ELF controls pass:

- **2,832 focused checks**: 236 per control/JIT/debug configuration, with YJIT
  off/on and debug-frozen-string-literal off/on. Cases include fresh identity,
  binary/NUL/Unicode literals, warning/thaw behavior, `dup`/`clone`, warning
  locations, exceptional/coercing counts, live operator changes and visibility,
  retained literal receivers, tracing mutation, GC stress and compaction.
- **576 upstream example executions**: all 96 original specs in each of three
  controls with YJIT off/on, with zero failures. Each repetition-enabled run
  records **394 optimized calls**; both controls record zero. No active native
  frames remain at exit.
- **437 existing class checks** covering ordinary class behavior, dispatch and
  keywords, lexical constants, recursion and GC roots. Separate negative probes
  verify refinement rejection and the owned runtime's chilled-literal boundary.
- **8,252 existing `unless` checks** rerun against the changed compiler: 7,500
  owned comparisons across optimized and ASan/UBSan controls, and 752 extension
  checks. These sanitizer results cover the owned regression, not the new
  CRuby extension itself.

## Complete query measurements

The pinned toolchain is Ruby 4.0.7, Prism 1.8.1 and LLVM/Clang 22.1.3, using base
image `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
The dependency image, lock, source and native-artifact fingerprints are in the
saved reports. Runs are sequential, offline, non-root, limited to 1 GiB/128
processes and pinned to CPU 4. Each control runs in a fresh process; order rotates
between samples. The longer run also checks CPU affinity from `/proc`.

The small query calls `indent` six times; the nested query, with twelve invoices,
arguments, a variable and nested fields, calls it 98 times. Both construct the
query DSL and serialize it completely. Every timed output is compared with the
original expected bytes. There is no HTTP or GraphQL service execution, and no
profiler is active during timing.

The first matrix uses five samples per combination, 2,000 warmup queries and
12,000 small or 2,000 nested timed queries, with YJIT off/on: **420,000 timed
queries**. Median CPU microseconds per query:

| JIT / workload | Original Ruby | Generic native | Guarded repetition |
| --- | ---: | ---: | ---: |
| Off / small | 9.924 | 11.321 | 9.437 |
| Off / nested | 144.031 | 180.915 | 146.498 |
| YJIT / small | 7.649 | 10.994 | 7.889 |
| YJIT / nested | 112.239 | 138.119 | 110.809 |

The short YJIT samples were noisy. A separate longer matrix uses five fresh
samples per control/workload, 10,000 warmup queries and 60,000 small or 10,000
nested timed queries: **1,050,000 timed queries**. CPU microseconds per query,
median [minimum–maximum]:

| YJIT workload | Original Ruby | Generic native | Guarded repetition |
| --- | ---: | ---: | ---: |
| Small | 7.295 [7.125–7.615] | 9.072 [8.713–9.723] | 7.443 [7.376–7.899] |
| Nested | 109.837 [106.272–113.041] | 136.198 [135.267–141.487] | 110.806 [109.709–112.334] |

Repetition uses **18.0% / 18.6% less CPU than generic native** in the longer
small/nested controls. Against original Ruby/YJIT it uses **2.0% / 0.9% more CPU**
at the median, with overlapping ranges. The first off-JIT small case improves
4.9%, but the nested case regresses 1.7%. There is no general query-level CPU win.

Allocation counts are stable across both JIT modes and measurement windows,
apart from a small constant measurement overhead:

| Objects per query | Original Ruby | Generic native | Guarded repetition | Saving vs Ruby |
| --- | ---: | ---: | ---: | ---: |
| Small | 70 | 76 | 64 | 6 / 8.6% |
| Nested | 986 | 1,084 | 888 | 98 / 9.9% |

Generic execution adds one object per `indent` relative to Ruby. Repetition
removes that context cost and the temporary literal: two objects per call
against generic, one against Ruby. This is a reduction in transient allocations,
not a measured reduction in retained object memory.

Process RSS does not consistently improve. In the longer YJIT run, median
post-timing RSS is 58.16 / 57.43 MB for Ruby / repetition on small queries, and
57.34 / 58.23 MB on nested queries (decimal MB). The shorter matrix's repetition
RSS exceeds Ruby in all four combinations. VM/JIT/extension roots and allocator
history also contribute; these results do not justify a process-memory saving.

## Reproduction and next target

After the external corpus's fetch and repaired dependency preparation:

```sh
python3 tools/graphlient.py build
python3 tools/graphlient.py verify
python3 tools/graphlient.py benchmark
python3 tools/graphlient.py benchmark --jit yjit --scale 5 --warmup 10000 --report-suffix steady
python3 tools/unless.py
python3 tools/source_corpus.py audit
```

Selected evidence: [build](results/graphlient-2026-10-12-build.json),
[verification](results/graphlient-2026-10-12-verify.json),
[initial timing](results/graphlient-2026-10-12-benchmark-initial.json),
[longer YJIT timing](results/graphlient-2026-10-12-benchmark-steady.json),
[`unless` regression](results/graphlient-2026-10-12-unless-regression.json), and
[owned corpus re-audit](results/graphlient-2026-10-12-corpus-audit.json).
Reports retain their execution-time harness fingerprints. Later harness changes
add artifact hashes, explicit warmup/affinity reporting and existing class
regressions; the compiler/runtime fingerprints agree across all four Graphlient
reports. Earlier records are preserved without substituting newer metadata.

The next experiment should expand the real serializer region through included
module helpers, keyword parameters and bounded blocks, then compare complete
query generation again. A smaller allocation count alone cannot select the
runtime design. The useful target is removing several method/context transitions
together while preserving live lookup, callback order and retained values.
Those larger regions and proof composition are planned, not implemented here.

The subsequent [module-predicate experiment](graphlient-predicates.md) implements
narrow terminal blocks and module owners, preserves original retained bindings,
and measures native `reject`/`detect`. Its CPU losses keep that option disabled;
larger caller regions remain ahead.
