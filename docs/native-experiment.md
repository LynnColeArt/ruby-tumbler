# First native execution experiment

Implemented October 2, 2026. This is a bounded compiler prototype with separate native entry points, not a transparent Ruby or Rails replacement.

## Run it

Requirements: Python 3.10+ and Docker. No host Ruby or LLVM installation is needed.

```sh
python3 tools/native.py image
python3 tools/native.py compile
python3 tools/native.py verify
python3 tools/native.py benchmark
python3 tools/native.py benchmark --jit yjit
```

`image` builds a development image from the recorded Ruby digest. Alpine compiler packages are resolved when that image is built; their repository is not frozen. The build manifest records the actual image ID, Ruby, Prism, Clang, LLVM, and source checksum. Initial verification used CRuby 4.0.7, Prism 1.8.1, and Clang/LLVM 22.1.3 on x86-64 Linux/musl.

Compilation, tests, and measurements run with container networking disabled, a read-only container root, a temporary directory, and a writable project mount. Outputs are created as the invoking host user. The container has a 1 GiB memory limit and a process limit of 128. This is a development environment, not an application packaging format.

For a different source file:

```sh
python3 tools/native.py compile --source examples/arithmetic.rb --output build/native
```

The native methods are exposed under `TumblerNative` after requiring `build/native/tumbler_native.so` from the matching runtime. Ordinary Ruby originals remain available separately for comparison. The extension depends on CRuby and is not a standalone executable.

## What was implemented

- `compiler/tumbler.rb`: Prism frontend, a structured Ruby-aware IR, LLVM IR emission, and build orchestration.
- `compiler/integer_fast_path.rb`: type and effect checks plus unboxed native-region lowering.
- `runtime/native.c`: CRuby dispatch, guarded small-integer arithmetic, truth testing, safepoints, and root cleanup.
- `examples/arithmetic.rb`: ordinary Ruby arithmetic and loop methods, without annotations.
- `tests/native/verify.rb`: differential and boundary checks against CRuby execution of the same source.
- `benchmarks/native.rb`: entry overhead and arithmetic-loop comparison, with alternating execution order.

The pipeline emits `ruby-ir.json`, `methods.ll`, `runtime.c`, linked bitcode, `optimized.ll`, `tumbler_native.so`, and `manifest.json` into the selected build directory. Runtime C is lowered to LLVM bitcode, linked with the method IR, and optimized using LLVM's `default<O3>` pipeline before native linking.

Operator sends stay explicit in the Ruby IR. The conservative bridge uses native arithmetic only when both operands are immediate integers and CRuby reports that the relevant Integer method still has its basic definition and public visibility. In that bridge, each operation rechecks those assumptions. Other operands, redefined operators, and multiplication overflow use public Ruby dispatch. Results beyond Ruby's immediate-integer range are boxed by CRuby rather than wrapped or truncated.

In the conservative body, every live local and intermediate Ruby value occupies an explicitly registered GC root slot. Temporary slots are cleared and reused after their values are consumed; locals remain rooted for the frame lifetime. A read copies the value into a temporary slot so a later assignment in the same expression cannot change its receiver retroactively. Root registration, execution, and cleanup are protected by `rb_ensure`, including exceptional exits. Loop checks invoke Ruby's interrupt handling, allowing cancellation and thread scheduling. Subsequent operations recheck method definitions after callbacks or interrupts.

The faster variant applies only to proven pure regions: exact immediate Integer arguments, consistent and definitely initialized local types, supported built-in operators, and no Ruby calls, allocations, safepoints, or externally visible writes. It checks operator definitions and visibility once on entry, executes unboxed arithmetic with overflow and immediate-range checks, and returns an immediate result. No GC roots need registering along this path.

Overflow, an intermediate result beyond the immediate range, or exhaustion of a shared budget of 1,024 loop-condition checks causes a restart in the conservative body. That restart is safe for these regions because no observable effects occurred before bailout. Other operand types or modified operators enter the conservative body directly. Holding the VM lock and omitting callbacks in the bounded region prevents operator changes between its entry guard and completion. The budget also bounds the loop work without safepoints; longer loops use the interruptible conservative body. This is a limited initial strategy, not the final approach for long-running native loops.

For the `sum_to` example, LLVM can move the budget check to an input bound and vectorize the arithmetic. The initial optimized region handles limits through 1,023; larger values retain correct behavior through the conservative path. A future continuation/deoptimization design can retain native state across safepoints without restarting.

## Supported boundary

The source unit accepts only plain top-level method definitions with required positional parameters. Within them it supports local reads and writes, immediate integer literals, nil and booleans, parentheses, binary `+`, `-`, `*`, `<`, `<=`, `>`, `>=`, and `==`, `if`/`else`, and pre-test `while` loops. Expressions use Ruby truthiness and implicit return behavior. A subsequent [rendering experiment](rendering.md) adds string literals with explicit frozen/mutable policy and interpolation of supported expressions. The [byte-length consumer](bytesize-consumer.md) adds explicit zero-argument `bytesize` sends, with generic Ruby dispatch and a guarded shortcut for terminal queries on virtual Strings. [Scalar propagation](scalar-and-rack.md) now extends virtual lengths through local assignments, arithmetic, comparisons, and bounded scalar branches, and caches immutable literal metadata. That report covers the earlier Ruby Rack wrapper. [Guarded call fusion](call-fusion.md) subsequently adds bounded same-receiver calls, `self`, Array/Hash literals, and explicit `to_s`; it compiles response headers and arrays while leaving routing and body lifetime in Ruby. [Derived byte views](derived-byte-views.md) add explicit two-argument `byteslice` and one-argument `getbyte` sends, with public generic dispatch plus a guarded whole-region window/reduction pass. [Inferred primitive signatures](typed-calls.md) now specialize bounded same-receiver callees for Integer/boolean/nil arguments, carry unboxed results across calls, and share a work budget under transitive method guards. Classes and other arbitrary receiver calls remain unsupported.

Unsupported syntax produces a diagnostic with the source path and line. Heap Integer literals currently require a future constant pool: constructing a fresh Bignum on every call would change literal identity. Arbitrary-size integers passed as arguments or produced by operations already use the CRuby fallback.

The prototype targets 64-bit CRuby 4.0.7. It does not support refinements from an enclosing lexical context, debugger/TracePoint equivalence, Ractor use, or reflective equivalence of the separate native methods. Method owners, source locations, native frames, and backtraces differ. Conservative local roots can extend object lifetimes, so finalizer timing and ObjectSpace observations are not equivalent. Source is compiled as an isolated unit; there is no automatic method installation into an existing application and no invalidation scheme for replacing compiled method bodies. These boundaries prevent claiming general Ruby compatibility.

## Verification

The suite checks fixed boundary values and seeded random arithmetic, promotion beyond the immediate-integer range, multiplication beyond signed 64-bit range, negative inputs, floating-point fallback, strings, custom operators, Ruby truthiness, uninitialized locals, loop results, left-to-right evaluation, and arity errors.

It also exercises operator redefinition, operator aliasing, private/protected visibility, redefinition between operations, nested native calls, repeated exceptions followed by collection, GC stress, compacting collection while intermediate heap results are live, and cancellation of a long-running native loop. Unsupported source forms have diagnostic checks. These are targeted tests, not a full Ruby conformance suite or proof for every extension/runtime behavior.

The integer variant adds differential checks around the loop-budget boundary, shared budgets in nested loops, overflow bailout, boolean and nil results, and rejection of native variants for changing or possibly uninitialized local types. The cancellation test first exhausts the fast-path budget and then interrupts the conservative path.

## Initial measurements

Five samples per implementation and scenario, 2,000 measured invocations per sample, 100 warmup invocations, same Ruby process, alternating Ruby/native order, JITs disabled. The loop computes `sum_to(1000)`. Values below are medians of total elapsed time for the measured invocations, from the recorded local baseline.

| Scenario | CRuby | Native prototype | Native / CRuby elapsed time |
| --- | ---: | ---: | ---: |
| One addition per call | 0.139 ms | 0.631 ms | 4.53x |
| Arithmetic loop per call | 32.683 ms | 96.806 ms | 2.96x |

Both implementations reported zero Ruby object allocations in the measured intervals for these immediate-integer cases. This does not count all C allocator activity, measure RSS, or demonstrate Rails memory savings. The [recorded raw baseline](results/native-baseline.json) is committed with this interpretation; local reruns go to the ignored `benchmarks/results/native.json`. The workload runner records checksums, CPU time, object allocation counters, runtime/JIT settings, environment details, and compiler metadata. The timing numbers above are observations from one environment, not stable performance guarantees.

The conservative body performs method-table checks for each operator and registers roots on entry. The initial result established working native execution and identified overhead; it did not establish a speedup. Moving guards across safepoints or callbacks requires a dependency and invalidation strategy. Heap allocation removal remains the more relevant next experiment for the memory objective.

## Integer-region measurements

The [integer-variant results](results/native-integer-fast-path.json) use the same workload and measurement configuration in a later run. The native region checks method dependencies once, does no root registration, and allows LLVM vectorization. Both JITs were disabled.

| Scenario | CRuby | Native integer variant | Native / CRuby elapsed time |
| --- | ---: | ---: | ---: |
| One addition per call | 0.125 ms | 0.147 ms | 1.18x |
| Arithmetic loop per call | 28.690 ms | 0.168 ms | 0.0059x |

The deliberately simple loop is about 171 times faster than plain CRuby in this run. That result reflects an unusually favorable arithmetic region and vectorization. It is not a Rails, JIT-relative, general Ruby, or memory-performance result. Single-addition entry remains about 18% slower. Long loops and non-integer cases still pay conservative-runtime costs. The tests include values that bail out of the native region and continue correctly.

A separate [YJIT-enabled run](results/native-integer-fast-path-yjit.json) compares both implementations within the same YJIT process. The arithmetic-loop medians were 2.241 ms for the Ruby method and 0.105 ms for the native method, about a 21.4x difference. Single-addition medians were 0.059 ms and 0.088 ms respectively, so native entry was about 49% slower there. Warmup is unchanged; this remains a narrow microbenchmark, not evidence of Rails speedups. The launcher also accepts `--jit zjit`; no ZJIT result has been recorded for this experiment.

Compilation throughput is secondary to executable CPU and memory costs. Subsequent String experiments now remove heap allocations, including [across bounded local assignments](deferred-string-pass.md), entirely for a [guarded byte-length consumer](bytesize-consumer.md), and through [scalar control flow with Rack integration](scalar-and-rack.md). [Caller fusion and nested response graphs](call-fusion.md) now extend those transformations across bounded guarded calls. Remaining targets include broader calls/effects, native entry/guard overhead, precise local root liveness for heap paths, and safely retaining native state across safepoints.

The later [string allocation experiment](string-allocation.md) implements a guarded String chain variant and temporary-root liveness. The arithmetic measurements above remain the recorded results of the earlier revisions.

## Implementation references

- [Prism](https://ruby.github.io/prism/)
- [LLVM IR reference](https://llvm.org/docs/LangRef.html)
- [Ruby GC root registration](https://docs.ruby-lang.org/capi/en/master/db/df8/include_2ruby_2internal_2gc_8h.html)
- [CRuby method lookup and basic-definition checks](https://docs.ruby-lang.org/capi/en/master/de/d63/vm__method_8c_source.html)

The bridge uses CRuby-specific C APIs, including the visibility flags for `rb_method_boundp`. Its runtime pin and visibility regression tests are deliberate; this is not a stable cross-implementation ABI promise.
