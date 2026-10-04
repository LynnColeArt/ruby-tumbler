# A compiled path through a production Rails app

Tumbler now installs native instance-method bodies into a real Rails controller,
then executes the unchanged application's requests through a production Puma
server. The second compiled region is Rails' `TagBuilder#content_tag_string`.
A guarded transformation constructs the returned SafeBuffer directly, removing
an intermediate String and its terminal Ruby call bridge.

This completes the native class-path and production measurement milestone.
The subsequent [dispatch experiment](rails-dispatch.md) reduces the bridge's
allocation cost; the figures in this report remain the original milestone's
context-bridge measurements.
It does **not** establish an application performance or memory win. With YJIT at
one client, the fused path uses **9.5% more CPU** and **10.4% more allocations**
than ordinary Ruby. Fusion saves about **109 allocations/request (3.54%)** versus
the generic compiled control, but its guards and execution bridge still cost more
than the work removed. No process-memory saving was measured.

## The compiled boundary

The fixture remains the MIT-licensed [mfmfuyu/store](https://github.com/mfmfuyu/store)
at [32aa59370d4dd010ee2a5e21beea12adfc2bc9c4](https://github.com/mfmfuyu/store/tree/32aa59370d4dd010ee2a5e21beea12adfc2bc9c4),
Rails 8.1.2, SQLite 2.9.0. The earlier [ordinary Ruby baseline](rails-baseline.md)
established functionality on its declared Ruby 3.4.7 and on compiler Ruby 4.0.7.
The new compilation comparison uses only the pinned CRuby 4.0.7 runtime.
No application fixes or dependency lockfile changes were needed.

`ProductsController` has nine native methods: `index`, `show`, `new`, `create`,
`edit`, `update`, `destroy`, `set_product`, and `product_params`. Seven have useful
bodies; `show` and `edit` are empty. The original Rails DSL, inheritance, callbacks,
authentication, models, queries, template compilation, and unselected methods
still execute in CRuby. Private callbacks keep their original visibility.
There is no requirement to rewrite the application source.

The separate class frontend adds instance-variable access, lexical constants,
symbols, optional immediate positional defaults, short-circuit operand semantics,
ordinary receiver calls, and keyword calls. LLVM emits native control flow and
uses the existing registered-root/ensure-cleanup runtime. Actual receiver and
argument evaluation happen in source order. Ruby call-site Procs, evaluated in
the original lexical namespace and executed with the real receiver as `self`,
preserve dynamic dispatch, keywords, private literal-self calls, and protected
receiver context. Core binding primitives are captured at extension load.

Unsupported bodies remain Ruby and receive diagnostics. Blocks, `yield`,
`super`, rescue/ensure syntax, keyword/rest method parameters, keyword splats,
safe navigation, assignment sends, non-ASCII/NUL symbols, frame-dependent calls
such as `block_given?`, and unsupported syntax are outside this class frontend.
Indirect `send` calls and frame-local regexp introspection also remain Ruby.
It does not yet apply the earlier unboxed-call or SIMD passes to arbitrary Rails
methods. Call sites retain a conservative representation rather than inferring
that framework objects have primitive types.

The loader checks source SHA-256, runtime ABI, method owner, and exact VM body
before installing anything. Replaced/stale selected methods are rejected; a
native unit can be loaded only once per process. The selected native methods can
subsequently be replaced with ordinary Ruby definitions. Reloading requires a
fresh process in this prototype.
Installation assumes the original parsed class/lexical definitions were loaded
normally. Copied method bodies with a different lexical binding, or dynamically
generated definitions that spoof the original source location, are outside this
installation contract; VM-body equality alone does not prove a captured binding.

## A guarded allocation transformation

Rails' original tag method computes options, optionally escapes content, looks
up `PRE_CONTENT_STRINGS[name]`, interpolates a plain String, and calls `.html_safe`.
The fused version executes those same operations and String conversions in the
same order, then creates one SafeBuffer and appends the converted pieces with
CRuby's encoding-aware buffer APIs.

Fusion requires the reviewed Rails 8.1.2 `output_safety.rb` source digest and exact
loaded bodies for `String#html_safe` and `SafeBuffer#initialize`. Matching a
custom method to its own file is insufficient. Runtime guards check current
method identities, visibility, constructor/allocator behavior, and constant
bindings. String's ancestors are inspected to detect lexical constant shadows,
including pending autoloads, without triggering an autoload during the guard.
That conservative ancestor check itself allocates an Array, and its cost is
included in the measurements.

If a guard fails after conversions, the compiler constructs the ordinary String
and dispatches the original terminal call. It does not restart preceding effects.
The optional method-entry adapter uses the earlier pinned ELF build-ID/anchor
check; a mismatched library disables fusion. The same checked ELF also supplies
`rb_public_const_defined_from` for constant visibility. An independent private-
constant regression caught that `rb_const_defined_from` accepts private entries,
despite the installed header's description. The visibility-aware implementation
is distinct in [upstream CRuby](https://github.com/ruby/ruby/blob/master/variable.c);
the selected runtime's behavior is verified directly by the regression.
Generic class execution uses public
CRuby APIs. This remains a private-adapter experiment requiring supported runtime
integration before a portable compiler can depend on it.

## Verification

The focused semantic suite passes **506 checks**: 191 class checks, 313 tag
comparisons/guard cases, and two ELF-mismatch checks. It checks identity, mutation,
frozen receivers, lexical
constant replacement, keywords versus positional Hashes, visibility, argument
order, short-circuit values, unsupported Ruby fallback, runtime replacement,
compacting GC, and interruptible native loops. Tag differential cases cover nil,
booleans, integers, hostile text, Unicode, SafeBuffers, binary and incompatible
encodings, attributes, and escaping on/off. Guard regressions exercise overrides
at initial installation and after it, constructors, constant replacement/shadows,
private constants, prepended methods, and autoload callbacks that change dispatch.
A deliberately wrong ELF build ID verifies the conservative path. Every mutation
runs in a fork of the same valid parent, so an earlier invalidated method snapshot
cannot mask a later guard failure. GC stress and a post-compaction call explicitly
verify that fusion remains active.

The upstream Rails suite passes **12 tests / 48 assertions**, with zero failures
or errors, with the compiled controller and tag method installed. Production HTTP checks cover list/detail, missing records, write
authentication, failed/successful login, invalid validation, CRUD, SQL-looking
literal storage, escaped HTML, logout, and real CSRF rejection/token acceptance.
Index/detail pages have identical SHA-256 across modes after normalizing random
CSRF token values. These are bounded checks, not complete Rails compatibility.

## Production measurement contract

Assets are precompiled once, before any timing. Each fresh container copies an
isolated prepared production snapshot with one user and 100 products. Bootsnap is
disabled; development/test gems are excluded from the loaded application. The
server uses ordinary Puma, a container-local TCP listener, HTTP/1.1 keep-alive,
and four maximum server threads. The Ruby HTTP client runs in a separate process;
server process CPU and memory exclude the client.

Each sample first performs 14 functional checks, then 200 warmup requests and a
GC. The timed workload is 500 alternating 100-row index/detail requests, offered
at 250 requests/second. Four fresh-process repetitions rotate Ruby, controller,
generic tag, and fused tag modes so each occupies each position once. Three
matrices compare YJIT at client concurrency one and four, and JIT-off at one.
There is no CPU pinning. CPU, allocations, GC, RSS/high-water RSS, after-GC memory,
service latency, scheduled latency, and dispatch lateness are recorded.

Scheduled latency includes waiting for a client slot and dispatch lateness.
This short load burst is not a maximum sustainable throughput or long-duration
retention result. Memory counters use Linux process RSS and Ruby ObjectSpace
separately; neither allocation counts nor an idle RSS sample prove deployment
memory savings. The previous in-process test-environment baseline has a different
measurement boundary and must not be compared numerically to these HTTP samples.

## Measured results

The final matrices have **48 timing samples and 24,000 timed requests**. Every
sample passes the 14 production checks before timing. All modes agree on the
normalized page hashes. Four repetitions are small, and CPU ranges overlap for
several controls; medians here are descriptive, not confidence intervals.

The host is an AMD Ryzen 5 5600X on Linux 7.0.0-38-generic, x86-64, without CPU
pinning. The image pins CRuby 4.0.7, Rails 8.1.2, Puma 7.1.0, SQLite 2.9.0,
Prism 1.8.1, and LLVM/Clang 22.1.3. The final compiler reproduces all three measured
extension binaries byte-for-byte. Full image/library hashes and source provenance
are retained in the raw reports and [audit](results/rails-class-audit.json).

CPU is server process milliseconds per 500 requests; objects are per request;
RSS is after the final explicit GC. Latency columns are scheduled p95/p99 in
milliseconds, including dispatch lateness. Each cell is the median across four
fresh-process samples.

### YJIT, one client

| Mode | CPU ms | Objects/request | RSS MiB | p95 ms | p99 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| ruby | 841.4 | 2683.3 | 140.6 | 9.87 | 16.35 |
| controller | 849.7 | 2686.3 | 140.8 | 11.64 | 18.26 |
| generic | 899.2 | 3071.8 | 140.6 | 12.84 | 19.00 |
| fused | 921.3 | 2963.0 | 141.1 | 13.57 | 19.40 |

### JIT off, one client

| Mode | CPU ms | Objects/request | RSS MiB | p95 ms | p99 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| ruby | 1202.9 | 2679.2 | 115.6 | 9.93 | 20.08 |
| controller | 1198.0 | 2682.3 | 115.5 | 9.62 | 19.12 |
| generic | 1292.2 | 3067.8 | 115.7 | 13.60 | 23.66 |
| fused | 1318.4 | 2958.7 | 115.7 | 13.01 | 23.14 |

### YJIT, four clients

| Mode | CPU ms | Objects/request | RSS MiB | p95 ms | p99 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| ruby | 874.4 | 2683.4 | 141.0 | 10.20 | 18.22 |
| controller | 878.7 | 2686.5 | 141.2 | 12.31 | 24.62 |
| generic | 959.7 | 3072.0 | 141.2 | 12.28 | 22.16 |
| fused | 973.5 | 2962.9 | 141.4 | 12.85 | 21.46 |

`controller` installs the nine product-controller bodies; `generic` also installs
the tag body; `fused` changes only that tag's guarded output construction.
Each fused 500-request batch records exactly **27,250 fusions and zero fallbacks**.
The ancestor guard allocates one Array per tag, offsetting part of the three
objects avoided by removing the intermediate String and terminal context bridge.
Full-request allocation savings versus generic compilation are consequently about
two objects per tag, or 109 per mixed request.

Fusion's median CPU is 1.4–2.5% higher than the generic compiled control across
these matrices. Compiling only the controller stays close to ordinary Ruby, with
small changes in either direction. There is no reliable application speedup.
After-GC RSS stays around 141 MiB with YJIT and 116 MiB without it; the compiled
modes do not demonstrate a reduction. Peak RSS and Ruby object bytes, GC counts,
service latency, and dispatch lateness remain separate fields in the raw results.
The offered load is delivered at approximately 250 RPS; it is not a measured
throughput ceiling.

The controller extension is 29,520 bytes, the generic tag extension 24,536 bytes,
and the fused tag extension 29,792 bytes: 5,256 bytes (21.4%) larger than its
identical generic control. Original Ruby code, runtime, gems, call-site Procs,
and setup metadata are still part of the running application.

Selected evidence: [YJIT / one client](results/rails-production-benchmark-yjit-c1.json),
[JIT off / one client](results/rails-production-benchmark-off-c1.json),
[YJIT / four clients](results/rails-production-benchmark-yjit-c4.json),
[production verification](results/rails-production-verify-yjit-c1.json),
[focused semantics](results/rails-class-semantics.json),
[upstream suite](results/rails-class-upstream.json), and
[identical rebuild](results/rails-class-rebuild.json).

## Compatibility limits and remaining work

This prototype changes method reflection: native arity/parameters,
`source_location`, backtraces, and tracing are not transparent. Refinements,
TracePoint, Ractors, Fiber suspension across native frames, ObjectSpace/allocation
timing, and GC finalizer observations
are outside its declared contract. The supported ABI is 64-bit Linux/musl CRuby
4.0.7 with the recorded library; there is no full Ruby compatibility claim.
Fusion also assumes dependency constants are not deprecated and warning callbacks
do not mutate lookup; warning timing still needs a separate proof/fallback policy.

There is still no application executable, packaged runtime, compiled ORM, or
Tumbler embedded server. Puma and CRuby provide the current compatibility host.
The earlier SIMD result applies to proven numeric/byte kernels, not these Rails
requests. Compiler setup and code size remain costs alongside runtime overhead.

The next optimization should remove conservative Proc/context bridges where
receiver, visibility, keyword, and effect proofs permit direct runtime calls,
then carry those summaries across the tag construction region. Measure that
against this unchanged Ruby control before expanding native coverage or starting
a broad CRuby rewrite. The existing source/runtime guards are the correctness
boundary, not evidence that more generic native code will be faster.

## Reproduce

Prepare the pinned fixture/images using [the baseline instructions](../experiments/rails/README.md),
then run:

```sh
python3 tools/rails_milestone.py build
python3 tools/rails_milestone.py prepare
python3 tools/rails_milestone.py semantic-check
python3 tools/rails_milestone.py upstream-test
python3 tools/rails_milestone.py verify
python3 tools/rails_milestone.py benchmark --jit yjit --concurrency 1 --repeat 4
python3 tools/rails_milestone.py benchmark --jit off --concurrency 1 --repeat 4
python3 tools/rails_milestone.py benchmark --jit yjit --concurrency 4 --repeat 4
```

Ruby, Rails, Prism, LLVM, and native compilation remain inside Docker. New raw
results are ignored under `benchmarks/results/`; selected evidence accompanies
this report under `docs/results/`.
