# CRuby baseline

The [module-predicate experiment](../docs/graphlient-predicates.md) extends
Graphlient through original-body delegates and guarded native `reject`/`detect`.
Run `python3 tools/graphlient_predicates.py build`, `verify`, `benchmark`, and
`benchmark --placement selective`. Both matrices compare Ruby, indent-only,
delegated module methods and native loops, with five fresh samples, 10,000
warmups, verified CPU affinity and complete output checks. CPU loses to
indent-only execution; no additional allocation/RSS gain is established.

The [Graphlient experiment](../docs/graphlient-literals.md) compares complete
unchanged query construction with original Ruby, generic native `indent`, and
guarded literal repetition. After external-corpus dependency preparation, run
`python3 tools/graphlient.py build`, `verify`, and `benchmark`. The longer YJIT
control uses `benchmark --jit yjit --scale 5 --warmup 10000 --report-suffix steady`.
Each matrix rotates five fresh-process samples on CPU 4, compares every timed
output, and records CPU, allocations, GC and RSS. This is query generation,
without network execution; fewer allocations have not established a CPU win
over Ruby/YJIT or a consistent process-memory saving.

The [steady HTTP experiment](../docs/rails-steady.md) reuses the tested boundary
binaries with longer warmup/load windows and verified server/client CPU affinity.
Run `python3 tools/rails_steady.py verify`, three `benchmark` configurations
(`--jit yjit --concurrency 1`, `--jit off --concurrency 1`, `--jit yjit --concurrency 4`),
then `profile`, `python3 tools/rails_static_lookup.py`, and
`python3 tools/rails_steady_audit.py`. Timings use 2,000 warmups,
5,000 requests at 250/s, three balanced repetitions, and no profiler. Eight
separate diagnostics profile complete index/detail routes. Default CPUs 4 and 5
are different physical cores on the recorded host; select suitable cores on
another host. Affinity is not exclusive core ownership.

The [boundary experiment](../docs/rails-boundary.md) implements two independently
controlled candidates and measures them through production HTTP. Use
`python3 tools/rails_boundary.py build`, `semantic-check`, `upstream-test`,
`verify`, and `benchmark` (five balanced repetitions), followed by a fresh `build`
and `python3 tools/rails_boundary_audit.py`. See the report for the three matrices,
source/binary checks, allocation reduction, and limits on CPU interpretation.

The [CRuby internals study](../docs/cruby-internals.md) adds isolated public-API
timings and untimed counts from existing compiled Rails tags. Run
`python3 tools/cruby_internals.py source`, `build`, `api --jit yjit`,
`api --jit off`, and `tags`, then `python3 tools/cruby_internals_audit.py`.
These measurements identify runtime boundaries; they add no HTTP speedup claim.

The [external Rails baseline](../docs/rails-baseline.md) uses a pinned, unchanged
Rails 8.1.2 store app and its original lockfile. See
[the fixture commands](../experiments/rails/README.md) for local Docker setup,
ordinary CRuby functionality checks, a balanced Ruby/JIT matrix, and separate
CPU/allocation profiles. It measures sequential in-process Rails requests in the
test environment; it is not Tumbler compilation or production server throughput.

These micro-workloads establish a measurement tool. They do not measure Tumbler, Rails compatibility, or a compiler speedup.

```sh
python3 tools/baseline.py --iterations 20000 --warmup 1000 --repeats 3
python3 tools/baseline.py --docker-image "$(cat benchmarks/runtime-image.txt)"
python3 tools/baseline.py --case serialization --output benchmarks/results/serialization.json
```

Requirements: Python 3.10+ and either Ruby with the JSON standard library, or Docker. The pinned Docker image was pulled as `ruby:4.0.7-alpine`; results include the actual Ruby description and architecture. Docker runs have networking disabled, a read-only project mount, a read-only root filesystem, a 512 MiB memory limit, and a process limit. Those limits are part of the recorded environment, not recommended Rails limits.

Each repetition starts a separate process, performs warmup, requests a full GC, and measures the workload. JSON serialization of the measurement report and Docker startup are outside workload timing. Every workload returns a deterministic checksum; the runner checks that repeated outputs agree.

| Metric | Meaning |
| --- | --- |
| `wall_ns` | Monotonic elapsed workload time. |
| `cpu_ns` | CPU time consumed by the Ruby process during the workload. |
| `allocated_objects` | Change in Ruby's cumulative object allocation counter, not allocated bytes. |
| `gc_count` | Number of collections during the measured interval. |
| `gc_time_ns` | GC time delta if the runtime exposes it. |
| `rss_before_bytes`, `rss_after_bytes` | Linux resident process memory around the measured interval, including runtime and libraries. |
| `peak_rss_bytes` | Linux process high-water resident memory, including startup and warmup. It is not an interval-only peak. |
| `heap_live_slots_after` | Live Ruby heap slots after the interval, without forcing another GC. This is not retained-byte measurement. |

RSS metrics are `null` when `/proc/self/status` is unavailable. Measurement itself allocates a small amount of Ruby data; allocation counts include instrumentation within the interval. The harness favors transparent raw data over claiming zero-overhead instrumentation.

Cases:

- `serialization`: JSON generation from a reusable record into temporary strings.
- `array_pipeline`: selection, mapping, and reduction over a reusable array, producing intermediate arrays.
- `generated_accessor`: repeated calls to accessors installed through `class_eval` from fixed strings before warmup. It does not time code generation or prove support for arbitrary `eval`.

The output includes every raw sample and per-case medians, versions, platform information, arguments, and container restrictions. Run repeated comparisons on the same machine under similar load. Keep runtime flags and input sizes identical. Do not compare a container result with a host result as though the environments were interchangeable. Do not interpret a microbenchmark RSS number as Rails memory usage.

Default output is ignored by Git. Save selected experiment results with a written interpretation when they become project evidence.

## Native output-building comparisons

The bounded native compiler has separate allocation and rendering benchmarks:

```sh
python3 tools/native.py compile --source examples/strings.rb --output build/strings
python3 tools/native.py strings --output build/strings
python3 tools/native.py compile --source examples/rendering.rb --output build/rendering
python3 tools/native.py rendering --output build/rendering
python3 tools/native.py rendering --output build/rendering --jit yjit
```

Both wrappers use `benchmarks/output.rb` for identical measurement/profiling logic. Each sample loads the Ruby originals and native extension, warms 1,000 calls, and measures 50,000 calls in a fresh process. Three samples per implementation/scenario alternate Ruby/native order. A separate 1,000-call allocation-tracing pass measures newly allocated String objects and `ObjectSpace.memsize_of` storage outside timing and RSS measurements.

Rendering compares both a concatenation template and an equivalent interpolation template against compilation of their unchanged source. The small output is 96 bytes and the medium output is 1,298 bytes; inputs are already escaped HTML fragments. This excludes escaping, template-engine execution, requests, and Rails. The interpolation case helps distinguish compiler savings from an algorithm that ordinary Ruby already performs efficiently. Local reports go to `benchmarks/results/rendering-{off,yjit}.json`; selected results and limits are in [the rendering report](../docs/rendering.md).

## Deferred materialization study

```sh
python3 tools/native.py compile --source experiments/materialization.rb --output build/materialization
python3 tools/native.py materialization-check --output build/materialization
python3 tools/native.py materialization --output build/materialization
python3 tools/native.py materialization --output build/materialization --jit yjit
```

The harness compares `staged_page` with a hand-written `flat_page` control under both Ruby and the native compiler. Scenarios `small`/`medium` use the staged method; `flat_small`/`flat_medium` use the control, which is equivalent only in the measured plain-String domain. The original study measured a conservative staged method; current runs exercise the implemented cross-assignment pass on that same unchanged source. Samples reuse the output benchmark's measurement logic, with outputs of 26/1,168 bytes and inputs of 3/7 or 128/1,024 bytes. Historical and implemented-pass reports have separate filenames under `docs/results/`.

The separate semantic study tests byte/encoding/frozen/class properties on pure inputs, both compiled variants, and counterexamples to naive flattening. It also demonstrates weak-reference liveness for an 8 MiB source retained by a hypothetical slice descriptor versus an eager tiny slice. That last case measures reachability and object storage, not process RSS. Findings and proposed compiler rules are in [the study report](../docs/deferred-materialization.md); implemented behavior, verification, and new measurements are in [the pass report](../docs/deferred-string-pass.md).

## Byte-length consumer

```sh
python3 tools/native.py compile --source experiments/bytesize.rb --output build/bytesize
python3 tools/native.py bytesize --output build/bytesize
python3 tools/native.py bytesize --output build/bytesize --jit yjit
```

The same output harness measures staged/flat methods that return `bytesize` and a staged String-returning control queried from the caller. The latter's native form materializes one String; native length consumers allocate none. Scenarios `small`, `medium`, and `large` use the staged query; `flat_*` uses one interpolation; `materialize_*` uses the String-returning control. Each has three alternating fresh-process samples, 50,000 calls, and a separate 1,000-call allocation profile.

Inputs are 3/7, 128/1,024, and 8,192/65,536 bytes, producing would-be Strings of 26, 1,168, and 73,744 bytes. `output_bytes` records that would-be size; `result_kind` distinguishes Integer and String results. Inputs are reused and warmed, including cached encoding code ranges. Checksums agree across all forms. These synthetic repeated-construction cases do not measure requests or general Ruby speedups. Local reports are `benchmarks/results/bytesize-{off,yjit}.json`; selected evidence and interpretation are in [the consumer report](../docs/bytesize-consumer.md).

## Rack request fixture

```sh
python3 tools/native.py rack-image
python3 tools/native.py rack-verify --output build/rack
python3 tools/native.py request --output build/rack
python3 tools/native.py request --output build/rack --jit yjit
```

Build the native image first. `Dockerfile.rack` adds Rack 3.2.7 in a container. Verification compiles the three request kernels and checks Ruby/native/manual responses through `Rack::Lint`; the benchmark uses that artifact without lint overhead. Ruby owns routing, headers, response objects, and body lifetime. This is an in-process hybrid fixture, not a compiled Rack application or HTTP server.

Five scenarios cover small/medium GET and HEAD plus alternating medium GET/HEAD. Each has three samples per implementation with rotating order, 1,000 warmups, and 50,000 complete operations in fresh processes. Every operation constructs a new environment hash and duplicates input String wrappers, calls the application, reads headers, enumerates the body, and closes it. `dup` may share backing buffers and cached code ranges. Each operation includes matched clock instrumentation for p50/p95/p99; these are in-process percentiles, not network latency or maximum sustainable throughput.

The manual Ruby control uses a flat interpolation for GET and input byte lengths for HEAD, sharing the computed result with cost calculation. Its equivalence is limited to the measured plain-String inputs. Native compilation uses the original kernels unchanged and still makes two kernel calls per request. Separate 1,000-operation allocation tracing measures the full fixture outside timing and RSS. Reports record CPU, GC time/count, object counts, String storage, RSS/peak, versions, flags, and checksums. Local results are `benchmarks/results/request-{off,yjit}.json`; selected measurements and compatibility limits are in [the scalar and Rack report](../docs/scalar-and-rack.md).

## Immutable literal guard comparison

```sh
python3 tools/native.py literal-guards --output build/literal-guards
python3 tools/native.py literal-guards --output build/literal-guards --jit yjit
```

The action compiles `experiments/request_kernels.rb` into cached/dynamic variants automatically. The internal flag `TUMBLER_DISABLE_LITERAL_CACHE=1` changes literal metadata lookup at entry; both variants still initialize the metadata pool. This isolates reuse of immutable facts, not boot work or metadata storage. The manifest records the choice.

The shared output harness measures allocation-free length/cost kernels with medium warmed inputs, 3,000,000 calls, three fresh processes per mode, alternating order, and a separate 1,000-call String allocation profile. Method/class dependencies and dynamic inputs remain checked in both modes. Matching checksums and zero String allocations prevent attributing differences to a changed result or materialization strategy. Local reports are `benchmarks/results/literal-guards-{off,yjit}.json`; the [combined report](../docs/scalar-and-rack.md) interprets the focused results separately from noisier whole-request timings.

## Guarded call fusion and response graphs

```sh
python3 tools/native.py calls-verify --output build/call-tests
python3 tools/native.py rack-calls-verify --output build/rack-calls
python3 tools/native.py request-fusion --output build/request-fusion
python3 tools/native.py request-fusion --output build/request-fusion --jit yjit
```

The action joins the unchanged kernel/caller source and automatically builds fused and generic artifacts; `TUMBLER_DISABLE_CALL_FUSION=1` disables only the caller pass. It compares earlier Ruby/native wrappers, the manual Ruby algorithm control, the joined caller in Ruby, and generic/fused compilation of that exact caller. Routing and body lifetime remain Ruby; headers and response arrays lie inside the new compiled boundary.

Five scenarios, six implementations, six fresh-process repetitions, and rotating order produce 180 samples per JIT setting, with every implementation in each position once. Workloads, 50,000 timed requests, 1,000 warmups, fresh wrappers, concurrency one, matched clocks, separate 1,000-operation String profiling, and transport match the earlier request fixture. Checksums cover status, headers, and consumed bytes. Image/runtime/compiler flags and source hashes are recorded. `Rack::Lint` runs during verification rather than timing.

Reports go to `benchmarks/results/request-fusion-{off,yjit}.json`; selected evidence and the intermediate-packet boundary lesson are in [the call-fusion report](../docs/call-fusion.md). Fusion's generic-caller CPU improvement is distinct from older allocation removal: full request counts match the earlier native kernels, and request timings remain close. There is no network or Rails throughput claim.


## Derived byte views and whole-loop controls

```sh
python3 tools/native.py views-verify --output build/view-tests
python3 tools/native.py views --output build/view-comparison
python3 tools/native.py views --output build/view-comparison --jit yjit
python3 tools/native.py view-kernels --output build/view-comparison
python3 tools/native.py view-kernels --output build/view-comparison --jit yjit
python3 tools/native.py view-retention --output build/view-comparison
python3 tools/native.py view-layout --output build/view-comparison --jit yjit
```

`views` automatically compiles identical source into generic/scalar/forced-materialization/native variants, then compares them with original Ruby and a manual `String#sum` control. Eight cases span 32-byte/1 KiB/64 KiB windows, length queries over small/8 MiB sources, repeated scans, and escaping Strings. Six rotating fresh-process repetitions produce 288 samples per JIT setting. Inputs are reused warmed binary Strings; the timed loop includes neither fresh wrappers nor requests. Values/checksums, CPU/GC, object counts, a separate 1,000-call String profile, RSS/peak/after-GC, flags, and manifests are recorded.

`view-kernels` uses 16,384 calls over 64 KiB windows to avoid drawing SIMD conclusions from tiny timing intervals: 32 samples per JIT setting compare scalar, forced materialization, native, and manual controls. `view-retention` compares actual retained object storage after frames end and GC compacts, using mutable/frozen 8 MiB sources; this metric is not RSS. `view-layout` re-emits identical optimized IR with a backend alignment flag and makes 16 balanced fresh-process comparisons. It is a diagnostic; compiler defaults remain unchanged.

The forced-materialization control creates each window after pure computation using CRuby's substring policy. It does not recreate eager allocation timing. Scalar control disables vectorization and interleaving, while other optimization remains active. A detailed [report](../docs/derived-byte-views.md) separates allocation elimination, SIMD, repeated-scan elimination, code placement, and escape costs. Selected measurements live under `docs/results/`; new runs remain ignored under `benchmarks/results/`.


## Inferred signatures and unboxed calls

```sh
python3 tools/native.py typed-verify --output build/typed-tests
python3 tools/native.py typed --output build/typed-comparison
python3 tools/native.py typed --output build/typed-comparison --jit yjit
python3 tools/native.py typed-kernels --output build/typed-comparison
python3 tools/native.py typed-kernels --output build/typed-comparison --jit yjit
```

Both benchmark actions build identical source into generic/typed-noinline/typed-native artifacts. The generic flag disables only the new call pass, leaving local integer fast paths active. The noinline flag prevents callee inlining while other optimization remains active. Manually flattened Ruby/native controls distinguish specialization from the algorithmic advantage of removing source-level helper calls.

The main matrix has four cases, six implementations, six rotating fresh-process repetitions: 144 samples per JIT setting. Chain/branch batches have 1,000,000 calls, while folds have 20,000/4,000 calls with 32/512 iterations. A longer native-only comparison has 200,000 calls at 512 iterations, three implementations, six repetitions, and 18 samples per JIT setting. Each sample warms 1,000 calls; all interfaces use `Method#call` and reused arguments. Timing excludes compilation/container startup/reporting. There is no HTTP or application load.

Reports record checksums, CPU/GC/object counters, process RSS/peak/after-GC, extension bytes, manifests, runtime flags, and environments. All tested kernels already use immediate Ruby values and allocate no heap objects; their timed intervals include 15 fixed instrumentation objects. The [typed-call report](../docs/typed-calls.md) explains the positive loop result, slower tiny callers, code-size increase, and runtime-adapter limits. Selected measurements live under `docs/results/`; reruns remain ignored under `benchmarks/results/`.

## Production Rails class path

The [lexical/entry experiment](../docs/rails-entry.md) adds independently controlled
constant execution and frame rooting to that HTTP contract. Use
`python3 tools/rails_entry.py build`, `semantic-check`, `upstream-test`, `verify`,
`benchmark`, and `isolate`; `python3 tools/root_probe.py` supplies a separate
untimed marking-callback diagnostic. The report gives the complete command
sequence, limits, the retained additional matrix, and the audit workflow.

The subsequent [dispatch experiment](../docs/rails-dispatch.md) uses the same
production HTTP contract and compares ordinary Ruby, context/fused compilation,
direct/generic compilation, and direct/fused compilation in balanced order.
`python3 tools/rails_dispatch.py build`, `semantic-check`, `upstream-test`,
`isolate`, `verify`, and `benchmark` reproduce that experiment; the report gives
the full command sequence. `python3 tools/rails_dispatch_audit.py` checks current
hashes, rebuilt binaries, active paths, functionality, and order before preserving
evidence. The allocation census is separate from timing and counts internal VM
objects with collection briefly disabled.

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

Use the pinned fixture/images in `experiments/rails/README.md`. The four controls
are unchanged Ruby, compiled product-controller bodies, that controller plus a
generic compiled tag method, and the same with guarded SafeBuffer fusion. Each
matrix has 16 fresh-process samples with balanced rotating order; each sample
passes 14 production functionality checks and warms 200 requests before timing
500 alternating index/detail requests at offered 250 RPS. Client concurrency is
one or four; Puma uses a maximum of four threads. Production assets are prepared
before timing, and the database snapshot has 100 products.

Server CPU and memory exclude the separate-process HTTP client. Scheduled latency
includes dispatch lateness; service latency is also saved. Process memory, Ruby
object storage, allocations and GC are separate metrics. JIT settings, image ID,
source/lock hashes, compiled manifests/binary bytes and hashes, host, request
counts and content hashes accompany raw results. This experiment uses local TCP
and short load bursts, not a throughput ceiling or long-running retention test.
Selected results are preserved under `docs/results/`; the
[class-path report](../docs/rails-class-path.md) records gains and regressions.
