# Working on Tumbler

- Read `README.md` and the relevant design document before changing the project.
- Ruby syntax/parsing compatibility is the fixed architectural interface. The user authorizes redesign of any implementation piece: runtime, object representation, collector, dispatch, calling conventions, compiler backend, ORM integration, and server. Current CRuby/LLVM choices and ABI bridges are experimental scaffolding; do not treat their internals as permanent constraints. Evaluate redesigns against the CPU/memory goals and the Ruby/Rails behavior corpus.
- Preserve Ruby semantics, including identity, aliasing, exceptions, method lookup, bindings, and visible mutation. Document any proposed compatibility restriction explicitly.
- Profile observations are optimization hints, not proofs. Specialization needs guards and fallback behavior where assumptions can change.
- Distinguish research proposals, implemented behavior, and measured results. Do not claim Rails compatibility or performance improvements without evidence.
- Keep benchmark runtime versions, flags, input sizes, and execution environment in results. Compare at matched concurrency and latency constraints.
- Use targeted verification. Avoid installing a host toolchain or choosing the compiler implementation language just to run the baseline harness.
- Keep generated results in `benchmarks/results/` and temporary experiments in `work/`.
- Prioritize executable CPU and memory costs over compiler throughput. Expensive build-time analysis is acceptable; measure runtime improvements separately from build time.
