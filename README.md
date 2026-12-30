# Ruby Tumbler

Tumbler is an experimental ahead-of-time compiler for Ruby. Its goal is to run existing Rails applications with less CPU time and memory while preserving Ruby behavior. The examples use ordinary Ruby source without type annotations.

## What runs today

- **On CRuby**, Tumbler compiles selected methods into native extensions. In the [Rails experiment](docs/rails-class-path.md), Puma serves an unchanged application with nine compiled controller methods and a compiled Rails tag helper. Guards check assumptions about Ruby method lookup at runtime so execution can fall back to Ruby when those assumptions change.
- **Without a Ruby VM**, Tumbler builds a static Linux executable that includes a [small Rack application and HTTP server](docs/owned-http.md). This runtime supports a subset of Ruby and serves requests on localhost. Compiling a complete Rails application into a standalone executable remains a [longer-term goal](docs/roadmap.md).

## Start here

With Python 3.10+ and Docker, run these commands from the repository root. Docker supplies Ruby and LLVM.

```sh
python3 tools/native.py image
python3 tools/native.py compile
python3 tools/native.py verify
```

This builds the development image, compiles [arithmetic.rb](examples/arithmetic.rb) into a native extension under `build/native`, and checks its behavior against Ruby. To compare CPU time and allocations, run the benchmark with and without YJIT.

```sh
python3 tools/native.py benchmark
python3 tools/native.py benchmark --jit yjit
```

See the [native experiment](docs/native-experiment.md) for the supported Ruby subset and [more examples](#more-examples) for rendering, Rack, and cross-method optimization.

## What the measurements show

The Rails experiments reduce allocations on selected routes. They have yet to show consistent savings in CPU time or process memory.

| Experiment | Result |
| --- | --- |
| [Rails controller and tag helper](docs/rails-steady.md) | Across 135,000 timed HTTP requests, the combined optimizations reduced Ruby allocations by 3.9% compared with ordinary Ruby. CPU results varied and resident memory did not improve. |
| [Rails template with a compiled `link_to` call](docs/template-sinks.md) | The route allocated 7.4% fewer objects but used 8.7% more CPU with YJIT and 5.1% more without it. |
| [Graphlient block forwarding](docs/block-dispatch.md) | Direct forwarding removed one allocation per query compared with the compiled constructor across 3.5 million queries. The change showed no clear CPU or memory benefit and remains opt-in. |

## Experiment reports

<details>
<summary>Architecture, roadmap, and benchmarking</summary>

- [Architecture](docs/architecture.md): compilation boundaries, dynamic Ruby, memory, and deployment.
- [Crystal study](docs/crystal-study.md): useful implementation ideas and compatibility differences.
- [Roadmap](docs/roadmap.md): the experiments that decide whether to build further.
- [Semantic diagnostics proposal](docs/semantic-diagnostics.md): planned after performance optimization; structured evidence for compiler decisions, guard outcomes, and safe fallback, with deterministic human and machine output.
- [Benchmarks](benchmarks/README.md): reproducible CPU, allocation, and process-memory measurements.

</details>

<details>
<summary>Rails requests and dispatch</summary>

- [Steady HTTP measurements](docs/rails-steady.md): longer warmup/load windows, per-thread CPU affinity, complete-route profiles, and a verified nine-probe static-file miss candidate.
- [Ancestry and dispatch controls](docs/rails-boundary.md): remove guard Arrays, preserve dynamic lookup and keyword handling, and compare 37,500 production requests across independent controls.
- [CRuby internals study](docs/cruby-internals.md): inspect the pinned VM, identify a per-tag guard Array, and compare public ancestry predicates and dispatch APIs.
- [Lexical lookup and native entry](docs/rails-entry.md): preserve live constant lookup, share GC ownership across native frames, verify actual marking callbacks, and compare complete production requests.
- [Guarded Rails dispatch](docs/rails-dispatch.md): identify internal lexical-context allocations, replace eligible bridges, preserve visibility/missing-call behavior, and measure 24,000 production HTTP requests.
- [Compiled Rails class path](docs/rails-class-path.md): native controller bodies, guarded tag allocation removal, production assets/Puma/CSRF, and matched CPU/allocation/memory/latency controls.
- [External Rails baseline](docs/rails-baseline.md): the original ordinary-CRuby functionality/coverage audit and request profiles on Ruby 3.4.7 and 4.0.7, before the separate class frontend.

</details>

<details>
<summary>Rendering, strings, and callbacks</summary>

- [Unchanged template region](docs/template-sinks.md): lower a consumed link automatically, preserve each helper/consumer boundary, and measure complete HTTP requests.
- [Producer execution boundaries](docs/template-prefix-costs.md): separate diagnostic bridge/guard observations from application timing and compare native versus Ruby producer prefixes.
- [Rails tag consumer](docs/tag-sinks.md): compose the reviewed producer/consumer, preserve constructor and safety dependencies, and measure escaping and destination lifetimes.
- [Terminal String sink](docs/string-sinks.md): fuse a larger output suffix, preserve commit/alias rules, and measure destination lifetimes.
- [Existing output-buffer consumer](docs/output-buffer.md): preserve raw-buffer identity and original append order, verify aliases/fallback, and measure untouched Rails templates. The native append option remains disabled by default.
- [Returning real String bytes](docs/materialized-continuations.md): materialize one returned String after effects, preserve snapshots, and compare an experimental product renderer against the original Rails ERB.
- [String consumers after effects](docs/string-continuations.md): recheck live inputs after callbacks, preserve original snapshots, and eliminate length-only temporary Strings.
- [Continuations after effects](docs/continuations.md): checkpoint rooted locals after a callback, specialize a pure tail, and fall back without repeating effects. The longer fixture beats YJIT; the short fixture loses.
- [Shared semantic pipeline](docs/semantic-pipeline.md): preserve Ruby calls before lowering, share effect summaries and primitive analysis across frontends, and specialize guarded instance-method graphs.

</details>

<details>
<summary>Ruby libraries, keyword arguments, and blocks</summary>

- [Block delivery and Proc identity](docs/block-dispatch.md): a Ruby entry preserves Proc subclasses and singleton methods that the earlier C capture could normalize. Opt-in public/private forwarding removes one context allocation per query across 3.5 million queries, but YJIT CPU does not improve and RAM savings remain unproven. 3,794 focused and 610 instrumented checks pass, plus original suites and Rails regressions.
- [Native signatures and an unchanged constructor](docs/native-signatures.md): opt-in keyword parameters and real caller-block forwarding pass 1,359 focused and 228 instrumented checks plus original suites. Across 2.1 million complete queries, adding the native constructor regresses YJIT CPU 3.4–9.8% versus selective execution and adds one VM context allocation per query. The placement stays disabled; a separate census identifies the forwarding boundary as the next target.
- [Shared predicate guards](docs/predicate-guards.md): exact builtin-body proofs fix an inherited-Enumerable dispatch bug. Across a 5.6-million-query experiment, combined guard/ID changes use about 8% less CPU than the prior native path with YJIT, bringing medians close to Ruby, with overlapping ranges and no additional allocation or consistent RAM saving. The option stays disabled; 4,590 focused and 698 instrumented checks pass.
- [Original-body binding reuse](docs/graphlient-bindings.md): a weak receiver cache removes repeated module-binding allocations, but regresses small-query CPU and gives no consistent RAM saving across 8.4 million timed queries. It stays disabled. The experiment also fixes unsafe duplication of native GC payloads and passes 5,680 focused checks plus instrumented and upstream regressions.
- [Graphlient module predicates](docs/graphlient-predicates.md): accept unchanged included-module helpers and preserve retained block bindings through original-body fallback. Guarded loops pass the original suites, but selective execution still costs 9–11% more CPU than indent-only execution with YJIT and adds no allocation saving over it. The option stays disabled; the measurements expose guard, context and original-method binding costs.
- [Unchanged Graphlient query generation](docs/graphlient-literals.md): preserve Ruby's chilled literal behavior and optionally remove a guarded repetition temporary. Complete queries allocate 8.6–9.9% fewer objects; longer YJIT runs use about 18% less CPU than generic native but show no CPU win over Ruby or consistent RSS saving. The original suite passes with one unchanged private method compiled; repetition stays opt-in.
- [External source corpus](docs/source-corpus.md): six reproducibly selected Ruby libraries and two Rails apps, explicit CRuby baseline repairs, and a 245-file compiler audit. Shared `unless` support passes 8,252 focused checks; an unchanged Hana method passes its original suite through the native extension. Complete application compilation remains open.

</details>

<details>
<summary>Standalone runtime and HTTP server</summary>

- [Packed short String storage](docs/owned-string-layout.md): optional bounded packing removes eleven separate String-buffer allocator calls per cache-enabled HTTP request and lowers peak RSS by 10–14 KiB, with unchanged managed object counts and no established request CPU gain. A 32,768-String retained graph uses 14.1% less RSS; growing Strings retain extra embedded bytes and show no median RSS saving. The round passes 215,484 differential comparisons and 1,860 protocol checks. Separate storage remains the default.
- [Native Rack network transport](docs/owned-http.md): a static executable serves a compiled Ruby application directly over localhost HTTP/1.1. A follow-up covering 864,000 timed fixture requests saves 15.5% small-response CPU and 33.2% streamed CPU versus the native borrowing baseline, with about 30 managed allocations reduced to 19/request. Cached keys increase peak RSS by 32–68 KiB; vector writes alone save 21.8% streamed CPU with unchanged median RSS. All batches meet the 1 ms p99 budget. A bounded single worker with connection-close; native Rails execution remains ahead.
- [Borrowing across method boundaries](docs/owned-object-forward.md): keep one environment borrowed through guarded forwarding and recursion, then promote before retaining inner calls. Heap and borrowed execution now preserve lazy Proc identity as well as shared captures. Three bounded components use 39–72% less CPU than paired heap controls, remove two allocations per call, and lower peak RSS 16–30 KiB. This round passes 352,064 comparisons, 1,743 Rack cases, and the Rails baseline; the subsequent network milestone measures these lifetimes over HTTP.
- [Automatic borrowing through objects](docs/owned-object-borrow.md): prove current callees cannot retain their blocks, preserve lexical self, and promote shared bindings before unknown calls. Borrowing removes two allocations per call, uses 41–76% less CPU than paired heap controls, and lowers peak RSS 20–60 KiB in three bounded components. This round passes 313,552 differential comparisons, 1,743 Rack checks, and the Rails baseline; general object borrowing remains future work.
- [Guarded object specialization](docs/owned-specialization.md): independently test pure method leaves and small-integer sends after live lookup. Together they use 42% / 48% / 15% less CPU than the native control across three bounded workloads, with unchanged allocation/heap costs and a substantial remaining YJIT gap. This earlier round passes 173,664 differential comparisons; the subsequent borrowing experiment targets allocations.
- [Instances and live receiver dispatch](docs/owned-objects.md): compile multiple classes, inheritance, constructors, instance variables, private calls, and lexical-self closures into the owned heap. Four execution/lookup controls pass 400,030 comparisons across object and earlier suites, plus 5,800 Rack checks and the Rails baseline. Bounded and opt-in; this executable cannot run Rails.
- [Container allocator costs](docs/owned-allocations.md): compare separate, unrestricted inline, and bounded inline buffers in one executable; bounded inline uses 14–16% less CPU on small/failing streaming paths, but growing Hashes cost 5% more CPU and retain extra storage. Opt-in; 198,580 comparisons and 4,060 Rack checks pass. The three-experiment optimization round is complete.
- [Captured-binding lifetimes](docs/owned-bindings.md): select live addressable bindings without snapshotting callback writes; a controlled overlap probe saves 39.5% owned heap, while streaming CPU/RSS do not improve consistently. Opt-in; 502,828 comparisons and 5,800 Rack checks pass.
- [Cheaper native root checkpoints](docs/owned-checkpoints.md): prove immediate values, reuse unchanged copies, and color root storage; executable text shrinks 1.24%, while CPU changes remain within overlapping ranges and managed heap usage is unchanged. Opt-in; 491,388 comparisons and 5,800 Rack checks pass.
- [Native values and live root checkpoints](docs/owned-registers.md): keep shared bindings addressable, place temporary values in native variables, and reclaim dead references before return; a controlled overlap probe cuts peak owned heap 39.5%, while streaming CPU/RSS remain unimproved. Opt-in; 481,488 comparisons and 5,800 Rack checks pass.
- [Native method/block activations](docs/owned-activations.md): specialize reviewed VM instructions into native control flow, preserve roots and unwinding, and isolate block versus method costs; CPU improves 14–17%, with increased code size and RSS.
- [Guarded application blocks](docs/owned-blocks.md): prove synchronous callee use, borrow rooted caller bindings, and promote to heap closures when replacement methods can retain the block; isolate the change from Array iterator expansion.
- [Block delivery and Rack body lifetime](docs/owned-stream.md): compile yield/forwarding and Array iteration, preserve streaming failures and close, and compare frame expansion with heap blocks through a Rack host adapter.
- [Local lambda escape analysis](docs/owned-escape.md): prove direct-only lambdas cannot escape, preserve shared bindings and unwinding, and compare zero-allocation expansion with heap closures.
- [Closures and exception unwinding](docs/owned-closures.md): retain shared lexical bindings, collect escaping/cyclic closures, and preserve partial writes through rescue/ensure; 180,236 differential comparisons including earlier regressions.
- [Actual output bytes and retained buffers](docs/owned-writer.md): preserve destination identity, snapshots and partial writes; compare bytecode, native materialization, and direct fragment writes across fresh, reused, and growing outputs.
- [Response consumption and derived body views](docs/owned-consumption.md): compile a bounded byte-counting consumer, preserve retained chunks and partial errors, and eliminate the response graph when only a scalar escapes; compare native materialization with fusion.
- [Shared containers and response graphs](docs/owned-graphs.md): add Arrays/Hashes, iterative cyclic tracing, retained output graphs, and guarded native response construction; verify response data with a Rack host adapter and independently test inline container storage.
- [Compiler-owned runtime](docs/owned-runtime.md): compile an unchanged bounded Ruby fixture into a static Linux binary; share values and GC between native candidates and an interpreter, cache dependency proofs by mutation revision, and test against CRuby. This branch passes 7,824 differential comparisons and sanitizer checks; it cannot run Rails or general Ruby.

</details>

<details>
<summary>Native compilation and optimization</summary>

- [Native experiment](docs/native-experiment.md): implementation, supported subset, verification, and measured limits.
- [String allocation experiment](docs/string-allocation.md): guarded concatenation, root liveness, and memory/CPU results.
- [Rendering experiment](docs/rendering.md): literal templates, interpolation semantics, and comparisons with CRuby/YJIT.
- [Deferred materialization study](docs/deferred-materialization.md): virtual objects, snapshot barriers, retention costs, and a staged-template opportunity.
- [Deferred String pass](docs/deferred-string-pass.md): implemented fusion across local assignments, guards/fallback, verification, and matched benchmarks.
- [Byte-length consumer](docs/bytesize-consumer.md): eliminate all String construction when a guarded final `bytesize` query needs only the length.
- [Call fusion and response graphs](docs/call-fusion.md): guarded inlining, shared facts, nested response materialization, and dynamic lookup fallback.
- [Scalar and Rack experiment](docs/scalar-and-rack.md): propagate virtual lengths through scalar control flow, cache literal facts, and measure a verified Rack fixture.
- [Inferred signatures and unboxed calls](docs/typed-calls.md): specialize primitive callees, propagate return types, preserve guards/fallback, and measure CPU/code-size tradeoffs.
- [Derived byte views](docs/derived-byte-views.md): allocation-free byte windows, whole-loop range proofs, SIMD, shared reductions, and backend layout/retention controls.

</details>

## More examples

Run the allocation experiment:

```sh
python3 tools/native.py compile --source examples/strings.rb --output build/strings
python3 tools/native.py strings --output build/strings
python3 tools/native.py strings --output build/strings --jit yjit
```

Compile and measure an HTML output template:

```sh
python3 tools/native.py compile --source examples/rendering.rb --output build/rendering
python3 tools/native.py rendering --output build/rendering
python3 tools/native.py rendering --output build/rendering --jit yjit
```

Compile and measure staged rendering consumed only by byte length:

```sh
python3 tools/native.py compile --source experiments/bytesize.rb --output build/bytesize
python3 tools/native.py bytesize --output build/bytesize
python3 tools/native.py bytesize --output build/bytesize --jit yjit
```

Verify and measure the Rack fixture, then isolate literal guard costs:

```sh
python3 tools/native.py rack-image
python3 tools/native.py rack-verify --output build/rack
python3 tools/native.py request --output build/rack
python3 tools/native.py request --output build/rack --jit yjit
python3 tools/native.py literal-guards --output build/literal-guards
python3 tools/native.py literal-guards --output build/literal-guards --jit yjit
```

Build the native development image first. `rack-image` adds the pinned Rack gem in a container; `rack-verify` builds the kernels and checks them through `Rack::Lint`. The literal comparison builds both metadata modes automatically.

Verify and measure caller fusion through a complete response graph:

```sh
python3 tools/native.py calls-verify --output build/call-tests
python3 tools/native.py rack-calls-verify --output build/rack-calls
python3 tools/native.py request-fusion --output build/request-fusion
python3 tools/native.py request-fusion --output build/request-fusion --jit yjit
```

`request-fusion` builds fused/generic variants automatically and measures six controls in rotating order.

Verify and measure derived byte views and loop optimization:

```sh
python3 tools/native.py views-verify --output build/view-tests
python3 tools/native.py views --output build/view-comparison --jit yjit
python3 tools/native.py view-kernels --output build/view-comparison --jit yjit
python3 tools/native.py view-retention --output build/view-comparison
python3 tools/native.py view-layout --output build/view-comparison --jit yjit
```

The first two benchmark actions build generic, scalar, forced-materialization, and native artifacts automatically. Retention uses that matrix; the layout action changes only backend emission of the native optimized IR.

Verify and measure inferred primitive signatures across calls:

```sh
python3 tools/native.py typed-verify --output build/typed-tests
python3 tools/native.py typed --output build/typed-comparison --jit yjit
python3 tools/native.py typed-kernels --output build/typed-comparison --jit yjit
```

The benchmark actions automatically build generic, typed noinline, and typed native artifacts, and compare against manually flattened controls.

Run the baseline with a local Ruby installation:

```sh
python3 tools/baseline.py
```

Or use Docker and the recorded Ruby image digest:

```sh
python3 tools/baseline.py --docker-image "$(cat benchmarks/runtime-image.txt)"
```

The baseline and native harnesses use Python's and Ruby's standard libraries. The Rack fixture also uses the pinned container gem. Machine-readable results go to `benchmarks/results/`, which Git ignores; selected measurements are preserved with reports under `docs/results/`.

## Guiding decisions

1. Preserve observable Ruby behavior. An optimization needs a proof, a guard with a correct fallback, or an explicitly selected deployment restriction.
2. Reuse CRuby for initial compatibility. Build a Ruby-aware intermediate representation before delegating machine-code optimization to LLVM.
3. Prioritize eliminating allocations and intermediate representations. Changing the collector alone will not remove their cost.
4. Compile generated code when its inputs are known, while preserving when the original program creates methods and captures bindings.
5. Measure complete applications. Small compute benchmarks cannot establish Rails throughput or deployment memory savings.
6. Optimize runtime performance and memory first. Longer compilation is acceptable when deeper analysis produces a safer or faster executable.

The final compiler implementation language, collector, server, and native-extension policy remain open decisions. The prototype frontends are written in Ruby, with C bridges and an experimental owned runtime; Python provides local measurement and container launch tools. These experiments do not settle the long-term implementation language.
