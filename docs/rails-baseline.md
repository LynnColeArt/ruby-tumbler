# A functional external Rails baseline

This report records the earlier baseline and frontend audit. The subsequent
[compiled class-path milestone](rails-class-path.md) adds useful native controller
and tag bodies and production HTTP measurements; the measurements here retain
their original test-environment boundary.

## Decision and outcome

Use a small external Rails app before searching broadly for CRuby inefficiencies.
It gives a behavior oracle, real allocation pressure, and a way to check whether
Tumbler's existing optimization regions cover useful work.

The selected [mfmfuyu/store](https://github.com/mfmfuyu/store) application at
[`32aa59370d4dd010ee2a5e21beea12adfc2bc9c4`](https://github.com/mfmfuyu/store/tree/32aa59370d4dd010ee2a5e21beea12adfc2bc9c4)
is an MIT-licensed Rails 8.1.2 / SQLite store with product CRUD and authentication.
Its declared Ruby is 3.4.7. It works under ordinary local CRuby 3.4.7 and under
Tumbler's current CRuby 4.0.7, running inside disposable Docker containers.
**No application source fixes or dependency updates were needed.** This establishes
the exercised behavior, not every application feature.

Tumbler currently accepts none of its 16 complete application Ruby files. In an
additional method-body audit it accepts five of 29 isolated definitions, all empty
actions. It compiles no useful part of this Rails request path today. There is no
Tumbler-versus-Rails performance result in this report.

## Establish functionality first

Single-contributor examples can contain application bugs, and passing upstream
tests alone is insufficient. This app's product model/controller tests are empty
placeholders. The external request probe fills that gap without modifying source.

Both ordinary Ruby versions pass:

- Upstream suite: **12 tests, 48 assertions, zero failures/errors/skips**.
- External probe: **14 checks** covering list/detail rendering, a missing record,
  unauthenticated writes, failed/successful login, an authenticated form, invalid
  product validation, create/update/delete, SQL-looking literal input, HTML escaping,
  logout and subsequent access denial.

The literal-input check verifies this app's existing behavior; it does not introduce
Tumbler SQL security or establish resistance to every injection technique.
JavaScript/browser behavior, email delivery, uploads, jobs and streaming were not
exercised. The harness preserves the source checkout and lockfile. Future app fixes
must be separate patches with an explicit corrected baseline and regression check.

Evidence: [3.4 upstream suite](results/rails-upstream-app.json),
[4.0 upstream suite](results/rails-upstream-compiler.json),
[3.4 external checks](results/rails-verify-app-off.json),
[4.0 external checks](results/rails-verify-compiler-off.json).

## Request CPU, allocations and memory

Each sample starts a fresh process and database, seeds 100 products, verifies
behavior, and warms both routes with 200 requests. It then measures 1,000 sequential
anonymous requests alternating the 100-row index and one product detail, 500 each.
The complete Rails stack runs through `ActionDispatch::Integration::Session`,
including middleware, routing, database access, helpers, templates and body lifetime.

Four runtime/JIT configurations rotate through four repetitions, each configuration
occupying every order position once: **16 timing samples and 16,000 timed requests**.
The table gives medians across the four samples. CPU/wall are totals for 1,000
requests; p95 is the median of each sample's mixed-route p95.

| Ruby | JIT | CPU ms | Wall ms | Objects/request | Warm RSS MiB | RSS after burst + GC MiB | p95 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 3.4.7 | off | 2092.8 | 2093.1 | 2655.0 | 131.4 | 131.5 | 3.27 |
| 3.4.7 | yjit | 1242.5 | 1242.7 | 2661.5 | 154.7 | 155.2 | 1.99 |
| 4.0.7 | off | 1963.3 | 1963.5 | 2650.5 | 128.1 | 128.0 | 3.00 |
| 4.0.7 | yjit | 1161.1 | 1161.2 | 2658.0 | 153.6 | 154.0 | 1.81 |

YJIT uses about **1.68–1.69x less CPU time** for this warmed workload, with roughly
**24–26 MiB greater post-GC RSS**. Allocation counts remain near 2,650 per request.
Median measured GC time is 123/134 ms on 3.4.7 (off/YJIT) and 90/90 ms on 4.0.7.
The controlled burst leaves little additional post-GC RSS relative to the warmed
process. This points to allocation churn and existing process footprint as separate
memory concerns; it is not evidence of a leak or a Tumbler memory improvement.

The recorded eager application boot interval is approximately 2.0–2.1 seconds
without JIT and 4.6 seconds with YJIT. That interval excludes earlier harness imports
and subsequent database/probe setup, and is not executable cold-start latency.

Important scope: this is the app's **test environment**, with eager loading enabled,
test gems loaded, forgery protection disabled by upstream configuration, top-level
Rails/ActiveRecord loggers redirected to `/dev/null`, and Bootsnap disabled. Existing
framework logging overhead remains. It uses one in-process client, no socket
server and no concurrent load. Request counts include integration-client overhead.
RSS includes the runtime, framework/test gems, SQLite, cached state and YJIT.
ObjectSpace bytes exclude much native memory. The figures establish a reproducible
functional baseline; they are not production RSS or maximum-throughput estimates.

Raw samples: [3.4 off](results/rails-benchmark-app-off.json),
[3.4 YJIT](results/rails-benchmark-app-yjit.json),
[4.0 off](results/rails-benchmark-compiler-off.json),
[4.0 YJIT](results/rails-benchmark-compiler-yjit.json).

## Where the work occurs

Separate StackProf 0.2.28 runs sample CPU over 3,000 mixed requests at 1 ms intervals,
and allocations over 300 requests at one sample per 100 allocations. These
instrumented runs are excluded from the timing table. CPU profiles record 4,364 /
4,057 samples on 3.4 / 4.0; allocation profiles record 7,984 / 7,974 samples.
The large allocation-mode `missed_samples` field includes intentionally skipped
allocations at the selected interval, as verified in the profiler implementation.

Two useful leads appear in both runtime profiles:

| Region | Inclusive CPU samples | Inclusive allocation samples |
| --- | ---: | ---: |
| `ActiveRecord::Relation#exec_queries` | 8.1–8.5% | 20.5% |
| `ActionView::Helpers::UrlHelper#link_to` | 6.8–7.2% | 11.8–12.0% |

These include callees; inclusive shares can overlap and must not be summed as
independent costs. ORM hydration includes row conversion and model attributes;
link construction includes route/option handling, escaping and tag assembly.
Self-sample leaders include SQLite statement stepping, allocation/duplication,
String construction, replacement and tag option assembly. GC accounts for roughly
6–9% of CPU samples. No single result establishes a CRuby bug.

Filesystem, asset/importmap work and logger calls are also visible. Their production
behavior can differ from this test configuration, which is another reason to build
a production server baseline before pursuing them as compiler/runtime targets.
SQL and view notifications are recorded in separate 100-request spans; they overlap
and measure elapsed intervals, not additive CPU shares.

Evidence: [3.4 profile](results/rails-profile-app-yjit.json),
[4.0 profile](results/rails-profile-compiler-yjit.json).
Profiler API and sampling semantics: [StackProf](https://github.com/tmm1/stackprof).

## Compiler coverage and next experiment

The unchanged-file audit rejects classes/modules at the frontend boundary. A
separate audit extracts each verbatim `def`, preserving source line offsets,
without installing it into the original class. The five accepted bodies are empty
password/session/product actions, returning nil. Their useful behavior comes from
Rails callbacks and implicit rendering, which remains outside these bodies.

Nonempty methods hit instance variables, constants/arbitrary receiver sends,
keyword arguments, blocks, boolean operators, exception handling, and predicate
method names. Framework-generated methods, ERB and dependency source are outside
this 29-method denominator. Isolated syntax acceptance proves neither safe class
installation nor optimization coverage. [Coverage evidence](results/rails-coverage-compiler-off.json).

The next meaningful step is class-aware integration and broader Ruby lowering with
CRuby fallback, then a small rendering/URL construction region from this actual
request path. Preserve escaping, helper overrides, callbacks, aliases and output
buffer behavior, and run these same functional checks before measuring any change.
ORM hydration is another allocation lead, but eliding model objects would require
stronger proofs about callbacks, identity and observable attribute access.

### Vectorization follow-up

SIMD is a plausible kernel strategy once the compiler has independent operations
over stable native data. The earlier [byte-view pass](derived-byte-views.md) already
uses this approach for bounded byte reductions. For the Rails fixture, investigate
byte classification/escaping and batched column processing, then compare with the
existing helper path and measure complete requests. Ordinary HTML escaping already
reaches a native ERB implementation in the installed runtime; replacing Ruby syntax
alone therefore establishes no speed gain. These product names are short, so
packing/setup costs may dominate a new SIMD kernel.

Batching must preserve callback/exception order, method overrides, String encoding,
HTML safety and output identity. Plain pointer alias checks do not establish Ruby
purity. LLVM can vectorize reductions and use checked scalar fallback where pointers
overlap; see its [vectorizer documentation](https://llvm.org/docs/Vectorizers.html).
Any batch conversion must also account for its own allocations and memory copying.
No new Rails vectorization has been implemented or measured in this milestone.

First add production asset preparation and a local server baseline. This separates
test harness/dependency footprint from deployment memory and makes matched-load
p95/p99 measurement possible. Use focused CRuby investigation when profiles identify
a repeatable primitive or runtime bottleneck, with a reproducer and separate
before/after measurement. Broad inspection of CRuby has not been undertaken here.

## Reproduction and environment

Commands and dependency policy are in the [fixture README](../experiments/rails/README.md).
The harness is [tools/rails.py](../tools/rails.py). Base Ruby 3.4.7 image registry digest:
`sha256:d279decff1a40535597120bf9546b6c01a5d00298b9a87628f28cf0efd07b02c`.
The compiler base is the existing native image
`sha256:5f9fcfbd6bc4e38213b772aaf38e3f1b4265e366254f4f70f98f2c9f5fd4b47c`.
Final app/compiler measurement images:

- `sha256:b8d860151107797ae92192468849b4508011e68236162828abaeb5fdffa511d2`
- `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`

Rails 8.1.2, SQLite gem 2.9.0, Bundler 2.6.9; exact loaded gem/runtime versions are
recorded in each sample. The lockfile is unchanged. Ruby 4.0 emits Bundler platform
constant warnings with that pinned Bundler; execution still passes.
Host: AMD Ryzen 5 5600X, x86_64 Linux 7.0.0-34-generic, no CPU pinning. Containers
have no network at execution, a read-only root/source/project, 256 MiB `/tmp`,
1 GiB memory limit and 128 PID limit, running as the local unprivileged user.

[Final audit and medians](results/rails-baseline-audit.json) record input/probe identity,
timing sample counts, no app patches, and the recomputed table.
