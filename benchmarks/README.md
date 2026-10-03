# CRuby baseline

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
