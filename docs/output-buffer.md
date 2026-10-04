# Appending to Rails' existing output buffer

Experimental, opt-in implementation on October 4, 2026. Following
[String-returning continuations](materialized-continuations.md), this experiment
compiles an existing Rails append method without rewriting the application's ERB
or introducing a product-row renderer. It preserves each original append, the
raw buffer's identity, and Rails' escaping path.

The component experiment does **not** beat ordinary Ruby, with or without YJIT,
and does not remove allocations. Keep the native append option disabled by
default. A successful guard and correct output are insufficient performance gates.

## Existing consumer rather than a returned row

Rails 8.1.2's Erubi handler emits literal text through `safe_append=` and ordinary
expressions through `append=`. `ActionView::OutputBuffer#safe_concat` is:

```ruby
def safe_concat(value)
  @raw_buffer << value
  self
end
alias :safe_append= :safe_concat
```

The original product-index ERB already appends its fixed row formatting directly
to that raw String. It does not create the artificial helper/conversion/output/
safety boundaries used by the earlier staged renderer. This experiment leaves the
product template, link generation, SafeBuffer handling, and escaping in Ruby.
Only `safe_concat` and its existing literal-append alias are installed natively.
Controller and tag methods remain ordinary Ruby in these HTTP controls.

## Bounded structural recognition and commit

`compiler/string_append.rb` recognizes the semantic IR for exactly
`@buffer << value; self`: one required parameter, an instance-variable receiver,
one local argument, and no additional operations. It does not assume every Rails
append has this shape or infer a permanently static type for the method.

The fast entry requires a mutable exact plain String buffer, an exact plain
String input, and the public built-in String `<<`. Subclasses, singleton classes,
frozen buffers, arbitrary conversions, and changed/private definitions fail the
guard before mutation. The guarded path uses public `rb_str_concat`, retaining
CRuby's encoding checks, self-alias handling, and byte-storage management. Buffer
and input remain pinned across allocation; no raw pointers survive allocation in
our helper. The original `self` is returned.

Once the append primitive starts, there is no speculative restart. An exception
propagates, rather than executing an append a second time. Each original append
remains a separate visible effect; no buffer reference is cached across callbacks.
This is a mutation consumer experiment, not multi-append fusion or an arena.

## Original Ruby body as fallback

The loader validates source hashes, pinned ABI, owner, and VM body before install.
For this opt-in entry it also passes the original UnboundMethod to the runtime.
A captured core `bind_call` Method remains rooted and executes the original Ruby
body whenever the native guard rejects. Changing application-level binding hooks
does not redirect this internal executor. Existing three-argument native installers
remain supported; append units use a manifest-selected four-argument installer.

The initial C-API-only prototype diverged from the warmed original Ruby body for
an empty append to a frozen UTF-16LE buffer. The final implementation conservatively
delegates every frozen buffer to the original body, and verifies both JIT modes.
This report does not assign a root cause or generalize that observation into a
CRuby bug. Preserving the observed original execution is the relevant gate.

The `generic` measurement mode is a **native-entry / original-Ruby-body control**,
not a generic LLVM append. It always calls the same captured Ruby body. This
isolates the guarded direct append from its native entry and fallback machinery;
ordinary untouched Ruby remains the performance baseline.

## Checked alias installation

Rails' templates invoke `safe_append=`, an alias that otherwise retains the old
Ruby body after replacing `safe_concat`. A build can now explicitly request a
literal `alias` declaration found in the source, targeting a compiled method.
The loader checks the alias's actual owner/body against that target's expected
VM body before replacing definitions. A stale or rebound alias rejects installation.
Runtime installation uses `rb_define_alias`; original visibility is restored for
both the method and alias. Automatic installation of arbitrary aliases is outside
this experiment.

The opt-in build flags are `TUMBLER_STRING_APPEND=1`,
`TUMBLER_CLASS_ALIASES=safe_append=:safe_concat`, and the selected
`ActionView::OutputBuffer#safe_concat` body. `TUMBLER_STRING_APPEND_CONTROL=1`
selects the captured-body entry when the fast-path flag is off. Existing compiler
flags and compatibility restrictions remain, including frame/reflection/tracing
and Fiber/Ractor boundaries. The new fast path uses public APIs and does not need
the private ELF method-entry adapter.

## Verification

There are **22,008 focused checks** across native and captured-body controls with
YJIT enabled and disabled. They cover bytes and encodings, invalid strings,
frozen buffers, frozen wrappers with mutable raw storage, input/raw aliasing,
String subclasses and singleton receivers, integer/nonstring inputs, conversions
that mutate/collect/raise/throw, method replacement and visibility, alias visibility
and stale alias rejection, native allocation, GC stress/compaction, and interleaved
thread conversions executed exactly once.

The shared class/compiler/Rails regression matrix adds **2,898 checks**. Complete
HTTP verification adds **84 checks**, with untouched-response hashes matching in
all three modes under each JIT configuration: **24,990 differential/boundary
checks** in total. The upstream application's **12 tests / 48 assertions** pass
with the native output buffer, and also in the shared regression run.

Counters show **216 successful literal appends per verified index request**, with
zero native guard fallbacks. The captured-body control executes the corresponding
216 original bodies. HTML-expression appends remain in Ruby, so this is not an
escaping fast path or compilation of the full template.

## Component CPU and memory

Each fresh process warms 2,000 iterations, then measures one million iterations
of two short literal appends and a raw-buffer clear. Every iteration checks the
actual bytes. Three rotating repetitions cover all mode positions, on verified
CPU 4, shared with the host. Rails is loaded but no routing/database/escaping or
HTTP work is timed. YJIT is configured before Rails initialization and verified
afterward; the CLI flag alone cannot prevent Rails from enabling it at boot.

Median process CPU seconds for two million appends:

| JIT | Ordinary Ruby | Captured-body control | Native append | Ruby / native |
| --- | ---: | ---: | ---: | ---: |
| YJIT | 0.1438 | 0.2984 | 0.2116 | 0.68x |
| Off | 0.1806 | 0.3524 | 0.2199 | 0.82x |

Native uses about **47% more CPU than Ruby/YJIT** and **22% more than Ruby without
JIT**. It uses about 29%/38% less CPU than the captured-body control, which is
already slower than ordinary Ruby. These are bounded component comparisons.
Entry, guards, and primitive selection remain possible costs; this benchmark
does not isolate their individual contributions.

Every timing sample allocates six instrumentation objects, with no per-append
allocation reduction. YJIT median post-GC RSS/peak RSS KiB are
126,616/126,624 for Ruby, 126,844/126,844 for the control, and 126,768/126,768 for
native. JIT-off values are 114,272/114,280, 114,364/114,452, and 114,396/114,400.
The extension is 28,888 bytes for the captured-body control and 29,880 for native
(3.4% larger). No component RAM saving is established; peaks include boot/warmup.

## Complete HTTP measurements

The production Puma comparison covers **9,000 timed requests**, plus 9,000 warmup
requests. At each concurrency, three fresh-process repetitions rotate the three
modes through every order position. Each sample warms 500 index requests and
times 500, at an aggregate offered rate of 50 requests/second. The index has 100
products. Server affinity is verified as CPU 4 and client affinity CPU 5, on
different physical cores shared with the host. One or four workers are client
concurrency ceilings; this load does not establish saturated throughput or parallel
Ruby execution. Profilers and allocation tracing are absent during timing.

All samples pass the 14 authentication/CRUD/escaping/CSRF checks and have equal
normalized full-response hashes. Each native timing window records exactly
108,000 successful appends, with zero fallback or original-body calls. The
captured-body control calls the original Ruby body 108,000 times instead.

Medians per 500-request timing window:

| Clients | Mode | CPU seconds | Objects/request | p95 scheduled latency ms | Post-GC RSS KiB | Peak RSS KiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | Original Ruby | 1.0637 | 4,125.4 | 3.346 | 151,272 | 155,984 |
| 1 | Captured-body control | 0.9920 | 4,125.1 | 3.252 | 151,364 | 156,128 |
| 1 | Native append | 0.9958 | 4,125.4 | 3.490 | 151,220 | 156,032 |
| 4 | Original Ruby | 1.1295 | 4,125.5 | 3.902 | 151,320 | 156,152 |
| 4 | Captured-body control | 1.2540 | 4,125.6 | 4.545 | 151,672 | 156,352 |
| 4 | Native append | 1.2352 | 4,125.6 | 4.807 | 151,612 | 156,540 |

Allocations remain approximately 4,125 objects/request in every mode. Native CPU
is 6.4% below original Ruby at one client but 9.4% above it at four. Against the
captured-body control, native uses 0.4% more CPU at one client and 1.5% less at
four. Thus the one-client difference does not isolate a benefit from the direct
append. There is **no stable request-level CPU improvement**.

One-client CPU ranges are 0.9683–1.1619 seconds for Ruby, 0.9422–1.0097 for the
control, and 0.9917–1.2051 for native. Four-client ranges are 0.9784–1.1628,
1.1528–1.3025, and 1.1552–1.3818. Shared-host interference and latency variation
remain explicit limitations. Small median differences are not deployment gains.

Neither concurrency establishes RAM savings. One-client RSS is essentially level;
four-client native/control RSS is higher than Ruby, and much of that difference
already exists before timing. Pre-window median RSS is 150,956/150,948/150,952 KiB
for Ruby/control/native at one client and 150,848/151,196/151,208 at four. Peaks
include boot and warmup. This experiment does not reduce String object creation or
byte copying, and its memory evidence does not support a deployment memory claim.

Evidence: [focused/HTTP YJIT checks](results/output-buffer-verify-yjit-c1.json),
[JIT-off checks](results/output-buffer-verify-off-c1.json),
[shared regressions](results/output-buffer-regression-verify.json),
[upstream tests](results/output-buffer-upstream-yjit-c1.json),
[component YJIT](results/output-buffer-component-yjit-c1.json),
[component JIT-off](results/output-buffer-component-off-c1.json),
[one-client HTTP](results/output-buffer-benchmark-yjit-c1.json), and
[four-client HTTP](results/output-buffer-benchmark-yjit-c4.json).

## Decision and next experiment

Retain this as an opt-in experiment and compatibility-tested mutation boundary.
Per-append native wrappers are not supported as a performance improvement by the
component evidence. The original ERB already avoids the temporary row Strings
that made the earlier staged helper expensive.

Next investigate larger template/output-consumer regions that can remove
transitions or redundant representations together. Preserve the first formatting
append before an effectful link callback, recheck live buffer/lookup state after
effects, and commit later writes in original order. No fusion across a callback
is justified by a profile alone. Buffer lifetime and SafeBuffer state need explicit
proofs before eliminating conversion, escaping, or materialization work.

## Reproduction

Use the existing pinned image
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`:
CRuby 4.0.7 revision `229531a6cfbf07e3caef30dbac24a2a3f3fed482`, Prism 1.8.1,
LLVM/Clang 22.1.3, Rails 8.1.2, and Puma 7.1.0. The store fixture remains at
`32aa59370d4dd010ee2a5e21beea12adfc2bc9c4`. The unchanged Rails buffers source
has SHA-256 `3273ae55826b56e2e86e0d71fbb2dea8faa2a2eb468951714760a55e501abe70`.
Reports retain prepared-app, lock, compiler, source, and binary hashes.

```sh
python3 tools/output_buffer.py build
python3 tools/output_buffer.py verify --jit yjit
python3 tools/output_buffer.py verify --jit off
python3 tools/output_buffer.py upstream
python3 tools/output_buffer.py component --jit yjit --iterations 1000000
python3 tools/output_buffer.py component --jit off --iterations 1000000
python3 tools/output_buffer.py benchmark --jit yjit --requests 500 --warmup 500 --rate 50 --concurrency 1
python3 tools/output_buffer.py benchmark --jit yjit --requests 500 --warmup 500 --rate 50 --concurrency 4
python3 tools/semantic.py build --output build/output-buffer/regression --report-prefix output-buffer-regression
python3 tools/semantic.py verify --output build/output-buffer/regression --report-prefix output-buffer-regression
```

Builds use `build/output-buffer/`, preserving earlier measured units. Prepared
applications execute in disposable `/tmp` copies, without changing the original
checkout, prepared app, lockfile, or template.

The subsequent [terminal String sink](string-sinks.md) implements a larger
plain-String suffix that removes temporary fragments and commits once into an
existing destination. It measures growing/fresh buffers separately; Rails
SafeBuffer and OutputBuffer integration remain future work.
