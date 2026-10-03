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
