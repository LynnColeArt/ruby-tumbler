# Steady production HTTP measurements

This milestone measures the existing base and combined native paths for longer,
with explicit CPU placement, and profiles the complete index and detail routes.
It changes the experiment harness, not the compiler or the measured binaries.
The two boundary optimizations remain opt-in. The output remains selected CRuby
extensions, not an application executable.

The longer runs reproduce **3.9% fewer Ruby allocations** in combined mode, with
**no stable CPU win and no RSS saving**. YJIT CPU medians lose to ordinary Ruby in
both concurrency configurations; interpreter CPU improves modestly, while its
latency tails and RSS worsen. Complete-route profiles identify redundant
static-file miss work and broader index-rendering/ORM allocations as candidates.
Neither candidate is implemented here.

## Production results

Medians of three fresh processes per mode follow. CPU is server process CPU over
5,000 requests; the range includes every sample. Latency is measured from each
request's scheduled deadline, including dispatch lateness.

| JIT / clients | Mode | CPU ms / 5,000 (range) | Objects / request | After-GC RSS MiB | Scheduled p95 / p99 ms |
| --- | --- | ---: | ---: | ---: | ---: |
| YJIT / 1 | Ruby | 8583 (7157–10255) | 2683.14 | 137.97 | 4.51 / 6.09 |
| YJIT / 1 | Base | 8728 (8168–10351) | 2632.63 | 138.63 | 4.34 / 7.50 |
| YJIT / 1 | Combined | 8880 (8186–13552) | 2578.13 | 138.81 | 5.04 / 20.39 |
| OFF / 1 | Ruby | 14077 (13274–15124) | 2679.08 | 117.47 | 8.97 / 24.77 |
| OFF / 1 | Base | 14981 (13565–15676) | 2628.63 | 117.71 | 14.65 / 30.30 |
| OFF / 1 | Combined | 13664 (12856–14664) | 2574.15 | 123.12 | 22.87 / 37.37 |
| YJIT / 4 | Ruby | 7645 (7229–8369) | 2683.08 | 138.21 | 3.65 / 4.74 |
| YJIT / 4 | Base | 8519 (8212–8635) | 2632.62 | 139.23 | 4.12 / 5.68 |
| YJIT / 4 | Combined | 8270 (7666–8842) | 2578.07 | 139.13 | 3.94 / 5.91 |

Combined CPU versus Ruby is **+3.46%, −2.94%, +8.17%** for YJIT/1, off/1,
YJIT/4. Compared with native base it is +1.74%, −8.80%, −2.92%. Within-rotation
combined/Ruby CPU changes are +3.46/+14.38/+32.16%, −9.66/+4.17/−3.15%, and
+5.65/+8.17/+6.04%, respectively. Ratios of medians therefore hide considerable
variation. Three rotations on a shared host cannot establish a stable general
CPU gain; both YJIT configurations lose in all three paired comparisons. The
interpreter result is a CPU/latency/memory tradeoff, not an unqualified win.

In the noisy third YJIT/1 rotation, recorded one-minute host load rose above 12
and observed server frequency fell from around 4.65 to 4.36 GHz. Affinity stayed
correct. This correlates with worse CPU/latency; it does not isolate the cause.
Every sample remains in the table and raw evidence. The four-client configuration
still uses one physical server core and does not measure multicore scaling.
A fixed warmup count also does not prove that every JIT site has reached a plateau.

Combined removes **54.48–54.56 objects/request** versus native base and
**3.914–3.917%** versus Ruby. Every native batch fuses all 272,500 tags without
fallback, enters 272,500 native root frames, and makes 545,000 lexical Proc calls
and 1,090,000 direct calls. Combined records zero ancestor Arrays, zero keyword-API
tag calls, and zero context calls; its direct shadow and ordinary-call counters
match the expected totals. No native frames remain active. Base retains the
272,500 ancestors Arrays and 1,090,000 keyword-API calls as explicit controls.
These counts demonstrate that the intended paths ran, not that they save CPU.

After-GC RSS is 0.84, 5.65, and 0.93 MiB higher than Ruby in combined medians.
The interpreter combined median collects less often while retaining more RSS.
Fewer short-lived objects do not establish less reserved heap or native memory.
Peak RSS and Ruby object-storage measurements remain in the audit.

The new matrix repeats 378 functionality checks, smoke runs 42, and route profiles
112, with matching normalized index/detail response hashes. The isolated static
lookup diagnostic adds eight checks. Two original unpinned default modes (Ruby
and combined) add 28 functionality checks, with 200 warmups / 20 load requests,
no affinity hooks or profiler, and identical normalized pages. Their incidental
CPU values are excluded from comparisons. Original compiler/runtime semantic evidence
is carried forward only after matching sources, manifests, and measured binaries.

## Method and provenance

The runtime, Rails store commit, lockfile, and four controller/tag binaries are
identical to the [boundary milestone](rails-boundary.md). The runner checks binary
hashes against that milestone's audit. Its previous 3,030 focused checks and
12 tests / 48 assertions are semantic provenance, not newly executed tests.
The audit checks the unchanged compiler, runtime, fixtures, and fixture binaries.

Each fresh production Puma process repeats the 14 authentication, CSRF, CRUD,
validation, escaping, literal-storage, logout, and missing-record checks, warms
2,000 alternating requests, forces a full GC, then measures 5,000 requests at an
offered 250 requests/s. This gives about 20 seconds of load per sample. Ruby,
native base, and combined rotate through every position over three repetitions.
YJIT/concurrency 1, interpreter/concurrency 1, and YJIT/concurrency 4 give
27 samples / 135,000 timed requests, plus 54,000 warmup requests. Raw outliers
remain in the reports. This measures a fixed offered load, not maximum throughput.

The server runs on logical CPU 4 and the separate HTTP client on CPU 5. On this
Ryzen 5 5600X those are different physical cores, with SMT siblings 10 and 11.
Docker allows CPUs 4 and 5; Linux affinity further restricts every server thread
to 4 and every client thread to 5. New threads inherit the mask. Every worker's
mask and all live thread masks at window start/end are checked. Frequency,
host CPU ticks, load averages, and thread context-switch counters are retained.
Both cores use the existing performance governor. Core ownership is shared with
the host, so this is affinity control, not an isolated or fixed-frequency machine.

Sources, prepared application/assets/database, extension metadata, and binaries
are hashed before each matrix and rechecked after each sample. The image is
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`:
CRuby 4.0.7 revision `229531a6cfbf07e3caef30dbac24a2a3f3fed482`, Rails 8.1.2,
SQLite3 gem 2.9.0, Puma 7.1.0, Prism 1.8.1, LLVM/Clang 22.1.3, x86_64 Linux musl.
The unchanged MIT store is `mfmfuyu/store` at
`32aa59370d4dd010ee2a5e21beea12adfc2bc9c4`, with 100 seeded products.
Bootsnap is disabled; production assets are prepared. Containers have no external
network, a read-only project/root filesystem, writable temporary app copy,
1 GiB memory limit, and 128-task limit. The client uses container-local TCP and
HTTP/1.1 keep-alive. Server CPU is process CPU across its threads; scheduled
latency includes late dispatch. Service latency and dispatch lateness are also
retained. RSS is process resident memory, not Ruby object storage; peak RSS
includes boot and warmup.

## Separate route profiles

Eight fresh diagnostics cover Ruby/combined × index/detail × CPU/object modes
with YJIT and one client worker. Each warms 2,000 requests of the selected route,
then profiles 2,000 requests at the same offered load. These include Puma,
middleware, routing, ORM, helpers, ERB, and response lifetime. StackProf 0.2.28 is
loaded before Bundler only in diagnostics; timing samples assert it is absent.

CPU sampling uses a 1,000 microsecond interval and postponed VM jobs. The latter
avoids collecting YJIT stacks directly in the signal handler. Object sampling
records every 1,000th allocation; its `missed_samples` includes intentionally
unsampled allocations and must not be read as CPU sample loss. Frame self samples
are additive, while inclusive totals overlap. These meanings follow the pinned
[StackProf README](https://github.com/tmm1/stackprof/blob/v0.2.28/README.md) and
[sampler source](https://github.com/tmm1/stackprof/blob/v0.2.28/ext/stackprof/stackprof.c).
All frame aggregates, edges, lines, GC counts, and missed counts are preserved.
Profiles guide the next experiment; they do not prove a speedup or an invariant.
Native internals are visible only at the Ruby/native frame boundary, so this
sampler does not isolate individual C helpers. Diagnostic CPU, allocations, and
memory include profiler overhead and are excluded from performance comparisons.

## What the profiles point to

The table reports one diagnostic per route/mode. CPU percentages are inclusive
frame shares; object percentages are either inclusive link shares or exclusive
allocation-site shares as labeled. Inclusive columns overlap and must not be
summed. Sampling overhead and changing host conditions prevent using differences
between these traces as a performance estimate.

| Route / mode | FileHandler attempt, inclusive CPU | link_to, inclusive CPU | link_to, inclusive objects | SQLite step, self objects | LazyAttributeSet init, self objects |
| --- | ---: | ---: | ---: | ---: | ---: |
| Index / Ruby | 5.18% | 11.91% | 14.76% | 9.81% | 5.14% |
| Index / Combined | 25.04% | 15.16% | 10.43% | 10.09% | 5.16% |
| Detail / Ruby | 1.81% | 0.26% | 1.57% | 0.44% | 0.20% |
| Detail / Combined | 0.41% | 2.07% | 1.30% | 0.49% | 0.20% |

CPU traces retain 2,463–4,656 samples, with 1.04–1.68% missed samples as reported
by the sampler. Object traces retain 2,470–8,250 samples. The compiled tag body's
inclusive share on index is 9.11% CPU / 8.19% objects; Ruby's is 10.06% / 13.03%.
This shows that most work lies outside the selected body. It does not isolate
C helper costs or establish a causal saving from the difference between traces.

The largest surprising leaf in the combined index CPU trace is `File.file?`
(18.28% self samples). Retained call edges lead through
`FileHandler#file_readable?`, `try_precompressed_files`, and `try_files`.
Ruby index records 3.67% at the same leaf, and detail records less than 1%.
That large variation is a reason to verify the opportunity with a separate control.

An untimed probe against the exact image's `ActionDispatch::FileHandler` confirms
**nine `File.file?` checks per missing `/products` or `/products/1` lookup**:
three candidate paths (`path`, `path.html`, `path/index.html`), each with Brotli,
gzip, and uncompressed variants. `/icon.png` succeeds after one check, and a
missing explicit `.css` path tries three. The diagnostic instruments File.file?
and validates candidate order and outcomes; it is not a full HTTP syscall count
or a performance comparison. Its pinned library hash and complete path lists
are in [the probe](results/rails-steady-static-lookup.json).

The next experiment should independently measure static misses with normal asset
serving retained. For a future executable containing immutable packaged assets,
a compiled asset manifest could prove a candidate absent and avoid repeated disk
lookups. Mutable public paths need the original lookup or sound invalidation.
Preserve static-file precedence, extension/index fallback, compression negotiation,
GET/HEAD/conditional responses, path normalization, and live middleware changes.
Do not turn off the static server and attribute that configuration change to the
compiler. There is no static-miss optimization implemented in this milestone.

For compiler CPU/allocations, widen the boundary to the index loop's
`product_path → link_to → tag options → output-buffer append`. The index has
104 selected tags/request; detail has five. The link caller still contributes
10.43% of combined index allocation samples. A guarded specialization that fuses
intermediate URL/attribute/tag fragments into the final buffer could remove
objects and Ruby/native transitions across the caller, with method-replacement,
escape, encoding, callback order, and buffer mutation fallback tests.
This is a proposed experiment, not an accepted lowering or a proved type/effect rule.

SQLite row extraction and ActiveModel attribute-set construction together account
for about 15% of index allocation samples, versus less than 1% on detail. Derived
row views may eventually help, but skipping model materialization needs proofs
about callbacks, identity, lazy casts, aliases, and escape. Defer that broader
change until the cheaper static-miss and rendering controls are measured.

## Reproduction

Prepare/build the pinned artifacts as described in the boundary report, then:

```sh
python3 tools/rails_steady.py verify
python3 tools/rails_steady.py benchmark --jit yjit --concurrency 1
python3 tools/rails_steady.py benchmark --jit off --concurrency 1
python3 tools/rails_steady.py benchmark --jit yjit --concurrency 4
python3 tools/rails_steady.py profile
python3 tools/rails_static_lookup.py
python3 tools/rails_steady_audit.py
```

The default physical-core selection is specific to this host. On another host,
set `--server-cpu` and `--client-cpu`; the runner requires different physical
cores. Alternative request/warmup/rate controls support calibration. The selected
audit deliberately requires the recorded 5,000/2,000/250 timing configuration.
Long-run checkpoints under `benchmarks/results/` distinguish incomplete reports.
Preliminary calibration reports, including the restart to enable postponed
profiling, are retained there separately and excluded from the selected matrix.

Selected raw timing matrices, complete profile aggregates, smoke report, static
lookup probe, and audit are retained under `docs/results/rails-steady-*.json`.
The audit includes source, prepared input, metadata, binary, and evidence hashes.
