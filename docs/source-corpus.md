# External Ruby and Rails source corpus

This milestone adds six external Ruby libraries and two standalone Rails
applications. It tests compiler assumptions against code selected without
consulting Tumbler acceptance. Ordinary CRuby functionality, source-only compiler
coverage, and traced call counts are distinct experiments. No application speedup
or native Rails compatibility follows from this round.

## Selection and reproducibility

The frozen [selection record](../experiments/source-corpus/selection.json)
contains GitHub search queries, page bounds, license metadata, repository sizes,
all candidates from the selected pages, deterministic ranking, and exclusions preceding
the chosen repositories. Ranking sorts SHA256 of
`tumbler-corpus-2026-10-12:<case-sensitive owner/repo>` ascending. The Ruby page
contains 50 results sorted by descending stars from a bounded Ruby-topic query;
the SQLite/Rails page contains 73 results. This is a reproducible sample of those
filtered pages, not a uniform sample of GitHub or production Ruby applications.
GitHub repository size measures repository storage, not Ruby source size.

Ruby candidates need checked-in test/spec suites. The initial Rails stratum
requires a root application/database configuration, SQLite, and nonempty
Minitest application tests. Engines, generators, nested applications, and
RSpec-only Rails applications are excluded from that stratum. An initial broad
Rails-topic discovery query was replaced before final selection because it
mostly returned gems. These choices limit representativeness; failures under
CRuby or Tumbler never cause replacement of a selected repository.

The [manifest](../experiments/source-corpus/manifest.json) records exact commits,
license files, every tracked regular-file hash, source roots, commands, and
Hana's pinned JSON-patch test submodule. Upstream sources remain untouched in
ignored `work/source-corpus/repos`. Separate dependency images contain disposable
copies. Original upstream lockfiles stay frozen; repositories without one use
the checked-in generated locks in `experiments/source-corpus/locks`.

CRuby/toolchain base: Ruby 4.0.7, Prism 1.8.1, Clang/LLVM 22.1.3,
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
Application dependency versions are their own resolved bundles, not necessarily
the base image's Rails version. Added OS package versions and dependency-image
IDs are recorded; fresh registry builds are not guaranteed bit-identical.
Preparation can access package registries;
execution is offline, non-root, read-only except disposable `/tmp`, limited to
1 GiB and 128 processes, with CPU 4 and one Rails test worker. Workbench needs
Node/npm, Bash, and `npm ci` as well as Ruby gems. Graphlient's gemspec needs Git.
An executable tmpfs is necessary for the asset builder's extracted native module.
These are environment preparation, not application source changes.

```sh
python3 tools/source_corpus.py fetch
python3 tools/source_corpus.py build
python3 tools/source_corpus.py baseline
python3 tools/source_corpus.py build --repaired
python3 tools/source_corpus.py baseline --repaired
python3 tools/source_corpus.py audit
python3 tools/source_corpus.py profile --repaired
python3 tools/source_corpus.py native-hana
python3 tools/unless.py
```

Builds and tests execute sequentially. Reports include image IDs, dependency
locks, source/repair/harness fingerprints, exact argument vectors, outputs, exit
status, and bounded execution time. These elapsed times are harness diagnostics,
not benchmark measurements. `--project <exact ID>` repeats individual entries
without discarding other results. An image, repair, or frozen dependency-lock
mismatch requires rebuilding before baseline execution. Timed-out run containers
are explicitly removed.

## CRuby baselines and separate repairs

Selected repositories are Action Cable Client, Tus Ruby Server, Humanizer, Hana,
TTY Logger, Graphlient, Save Me, and RubyLLM Workbench. Initial CRuby failures are
preserved separately from repaired execution. Patches are explicit files in
`experiments/source-corpus/repairs`, applied only to dependency-image copies.

- Action Cable Client needs an explicit `ostruct` dependency and a modern
  SimpleCov instead of the old reporter's incompatible SimpleCov dependency.
- Tus needs declared extracted standard-library gems and a modern Rake. Its
  S3 stub tests also assume an older AWS resource API. The separately recorded
  dependency set and byte-chunk adapter preserve that bounded test contract;
  stubbed S3 tests do not establish compatibility with the live AWS service.
- Humanizer's RSpec 3.6 invokes the removed positional ERB API; the repair updates
  its test dependency to RSpec 3.13.
- TTY Logger derives a log type from a caller's label. Ruby 4 includes the owner
  in `label`; `base_label` retains the method name used by the logger. Its repair
  uses that API. The functional `spec/unit` subset is separate from its original
  full suite, whose performance expectations fail on this machine. The repaired
  result must not be described as a passing complete upstream suite.

Hana's upstream suite includes four intentionally skipped cases. Workbench has
explicit skipped tests, and normal `rails test` does not establish browser/system
or live provider compatibility. Sources with failing original baselines remain
in the corpus and coverage denominator.

| Repository | Usable CRuby baseline | Scope / preparation |
| --- | --- | --- |
| NullVoxPopuli/action_cable_client | 49 examples, 0 failures | Explicit dependency/test-tool repair |
| janko/tus-ruby-server | 82 tests, 285 assertions, 0 failures/errors | Dependency and streaming chunk repair; S3 is stubbed |
| kiskolabs/humanizer | 19 examples, 0 failures | Test dependency repair |
| tenderlove/hana | 132 tests, 133 assertions, 0 failures/errors, 4 skips | Unchanged source |
| piotrmurach/tty-logger | 152 examples, 0 failures | Caller-label repair; functional subset only |
| ashkan18/graphlient | 96 examples, 0 failures | Unchanged source |
| ferronis/save-me | 45 tests, 148 assertions, 0 failures/errors | Unchanged source |
| yorzi/rubyllm-workbench | 509 tests, 4,389 assertions, 0 failures/errors, 13 skips | Unchanged source; Node/npm/Bash preparation |

The initial Workbench failures were missing asset-builder executables, rather
than application defects. Its passing unchanged-source result is in the usable
baseline report alongside repaired projects; that filename does not imply every
project needed a patch. These are functionality checks, not performance runs.

## Compiler coverage and the first improvement

The initial source-only audit covers **245 production Ruby files and 1,420
explicit method definitions** under `lib` or `app`/`lib`. None builds as a complete
owned-runtime native unit. The existing owned backend requires closed top-level
class definitions and compiled parents; namespaces, loading, class-body effects,
external superclasses, and other missing features block these sources.

The audit also tries method fragments in a synthetic class using the existing
owned frontend. Initially **349 methods** pass that diagnostic. Extraction does
not preserve the original lexical owner, initialize a real class, resolve its
dependencies, install native methods, or execute application code. Acceptance
therefore establishes frontend coverage only. Rejection counts record the first
blocking construct, not all unsupported constructs in a method. The independent
AST census records all syntax nodes and syntactic call names, including **481
`unless` nodes** and **820 block-bearing call nodes**.

The first corpus-driven compiler change adds `Prism::UnlessNode` to the shared
frontend. It lowers to the existing truthiness branch IR with the two arms
exchanged. It never sends the overridable `!` method, evaluates the predicate
once, and keeps branch effects lazy. Existing native and CRuby-extension backends
use the same IR; no runtime representation or ABI change is required.

Focused verification passes **7,500 differential comparisons** across ten owned
execution controls in optimized and ASan/UBSan builds, against Ruby off/YJIT,
plus **752 CRuby-extension checks** across generic/specialized and off/YJIT modes.
Cases include false/nil versus truthy values, empty/modifier/nested branches,
alias identity, effectful predicates, live method replacement, retained captures,
forced collection, rescue/ensure, and an object whose `!` raises. This is a
compatibility improvement; it is not a measured CPU/memory optimization.

Reauditing the identical source corpus raises isolated frontend acceptance from
**349 to 353 of 1,420 methods**. The 123 initial first rejections at `unless`
mostly reveal another unsupported operation after this change. The largest
remaining first-rejection groups are chilled String literals (248), parameter
forms (174), explicit `return` (121), singleton definitions (114), and bound
exception objects (80). Complete native-file acceptance remains **0 of 245**;
neither audit records an unexpected compiler exception. These counts describe
coverage barriers, not time spent in those constructs.

To check execution rather than extraction, the harness compiles the unchanged
`Hana::Patch#get_path` from its real lexical owner and installs it through the
existing CRuby class loader. Hana's complete original suite passes both with
YJIT disabled and enabled: **132 tests, 133 assertions, four skips** each. Each
run records **123 native entries**, 368 ordinary calls, two lexical calls, and
zero remaining active frames. The method includes two `unless` branches and
retains its original Hash operations, qualified exception classes, and messages.
This establishes one real-library native method integration, not standalone Hana
compilation or a CPU/memory improvement. Its lexical-context support also differs
from the intentionally limited synthetic owned-frontend diagnostic above.

## What should guide the next optimization

TracePoint runs over the original upstream tests provide a separate diagnostic
census. Ruby `:call` locations identify entered method definitions in production
source; C `:c_call` locations identify production call sites. Workbench uses
`test/models` for that census; its full suite is checked separately. Initialization
and test inputs affect counts. Separate per-process reports are collected and
aggregated so Rake's parent cannot overwrite its test child's census. Relative
source paths and the prepared bundle's source root are normalized. Framework
definitions outside the selected source roots are excluded; this is not a census
of all application dispatch. Dynamic attributes/generated methods may have no
explicit AST definition, and a syntactic call name alone never identifies an
implementation. Tracing adds allocations and overhead: process allocation/GC
deltas include dependencies, tests, and the profiler and cannot measure borrowing
savings or dispatch CPU cost.

| Test scope | Ruby method entries in selected source | C calls from selected source |
| --- | ---: | ---: |
| Action Cable Client | 205 | 371 |
| Tus (two processes aggregated) | 1,050 | 2,247 |
| Humanizer | 134 | 389 |
| Hana | 1,095 | 3,535 |
| TTY functional subset | 2,751 | 14,460 |
| Graphlient | 3,518 | 7,467 |
| Save Me | 704 | 4,205 |
| Workbench models subset | 2,295 | 12,578 |

Graphlient's serializer supplied the next region: the census observes 394
entries to `indent`, 183 to `append_node`, and 183 each to `field_args` and
`directive_args` in its original tests. It combines String construction with
included modules, private helpers, keywords, and blocks. Its `indent` method's
first blocker is a chilled String literal; `append_node` first encounters keyword
parameters. The [follow-up experiment](graphlient-literals.md) now preserves the
literal mutability/warning behavior, installs unchanged `indent` through the
CRuby class backend, and passes the original suite in three execution controls
with YJIT off/on. Guarded repetition cuts complete query allocations 8.6–9.9%,
but longer YJIT measurements establish no CPU win over Ruby or consistent RSS
saving. The [module-predicate follow-up](graphlient-predicates.md) accepts three
unchanged module helpers and tests native `reject`/`detect`, but still loses CPU
against indent-only execution; larger keyword/block callers remain ahead. The owned-runtime
coverage audit remains unchanged; these frequencies selected an exercised
candidate, not a demonstrated CPU bottleneck or a promised speedup.

The immediate architectural gate is executing useful regions from real module,
class-loading, and dependency contexts. Expand the compatibility boundary and
verify those regions with original tests before measuring their dispatch and
allocation costs. Subsequently compare separately controlled lookup, borrowing,
and composed implementation proofs with generic execution. Unrelated mutations,
fallback frequency, proof/cache memory, and growing class/selector sets belong in
that experiment. A supported-subset interpreter is not a general Ruby fallback
for currently unsupported application features.

Object-header compression remains a separate memory experiment. It should not
substitute for closing the source-to-execution gap exposed by this corpus.

## Saved evidence

- [Initial dependency builds](results/source-corpus-2026-10-12-build-original.json)
  and [frozen usable builds](results/source-corpus-2026-10-12-build-repaired.json).
- [Initial baselines, including failures](results/source-corpus-2026-10-12-baseline-original.json)
  and [usable CRuby baselines](results/source-corpus-2026-10-12-baseline-usable.json).
- [Audit before `unless`](results/source-corpus-2026-10-12-audit-before.json)
  and [audit after](results/source-corpus-2026-10-12-audit-after.json).
- [Per-process and aggregated call census](results/source-corpus-2026-10-12-profile.json).
- [Original Hana suite with a native method](results/source-corpus-2026-10-12-native-hana.json).
- [Focused `unless` differential and sanitizer verification](results/source-corpus-2026-10-12-unless.json).

Each report retains the fingerprints from its execution. The initial baseline
and audit records precede the repairs and final harness refinements; they remain
historical controls, not results regenerated by silently replacing those inputs.
