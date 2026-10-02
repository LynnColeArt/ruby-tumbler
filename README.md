# Tumbler

An experimental ahead-of-time Ruby application compiler, aimed at running existing Rails applications with less memory and less CPU work.

The proposed output is a native executable containing application code, its required runtime and resources, and an embedded HTTP server. Ruby remains Ruby: no new type annotations, ownership syntax, or silent changes to language behavior.

**Current status:** a bounded compiler experiment can parse plain Ruby methods, produce Ruby-aware IR and LLVM IR, and build a native CRuby extension. Differential tests cover arithmetic, overflow, branches, loops, operator changes, exceptions, and GC roots. There is no Rails compiler or application executable yet. The first conservative native implementation is slower than CRuby on the tested arithmetic workloads.

## Start here

- [Architecture](docs/architecture.md): compilation boundaries, dynamic Ruby, memory, and deployment.
- [Crystal study](docs/crystal-study.md): useful implementation ideas and compatibility differences.
- [Roadmap](docs/roadmap.md): the experiments that decide whether to build further.
- [Benchmarks](benchmarks/README.md): reproducible CPU, allocation, and process-memory measurements.
- [Native experiment](docs/native-experiment.md): implementation, supported subset, verification, and measured limits.

Build and verify the native experiment with Docker:

```sh
python3 tools/native.py image
python3 tools/native.py compile
python3 tools/native.py verify
python3 tools/native.py benchmark
```

Run the baseline with a local Ruby installation:

```sh
python3 tools/baseline.py
```

Or use Docker and the recorded Ruby image digest:

```sh
python3 tools/baseline.py --docker-image "$(cat benchmarks/runtime-image.txt)"
```

The harness uses Python's standard library and Ruby's standard library. It writes machine-readable results to `benchmarks/results/`, which Git ignores.

## Guiding decisions

1. Preserve observable Ruby behavior. An optimization needs a proof, a guard with a correct fallback, or an explicitly selected deployment restriction.
2. Reuse CRuby for initial compatibility. Build a Ruby-aware intermediate representation before delegating machine-code optimization to LLVM.
3. Prioritize eliminating allocations and intermediate representations. Changing the collector alone will not remove their cost.
4. Compile generated code when its inputs are known, while preserving when the original program creates methods and captures bindings.
5. Measure complete applications. Small compute benchmarks cannot establish Rails throughput or deployment memory savings.

The final compiler implementation language, collector, server, and native-extension policy remain open decisions. The prototype frontend is written in Ruby with a C runtime bridge; Python provides the local measurement and container launch tools. This experiment does not settle the long-term implementation language.
