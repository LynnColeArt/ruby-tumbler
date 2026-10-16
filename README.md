# Tumbler

An experimental ahead-of-time Ruby application compiler, aimed at running existing Rails applications with less memory and less CPU work.

The proposed output is a native executable containing application code, its required runtime and resources, and an embedded HTTP server. Ruby remains Ruby: no new type annotations, ownership syntax, or silent changes to language behavior.

**Current status:** Tumbler installs nine native instance-method bodies into an unchanged Rails controller and compiles a real Rails tag-construction method. Production Puma requests pass authentication, CRUD, escaping, and CSRF checks. Optional ancestry/dispatch controls put the selected path about **3.9% below ordinary Ruby's allocation count**. Longer measurements with verified CPU affinity cover **135,000 timed HTTP requests** and retain that reduction, without a stable CPU win or process-RAM saving. Complete-route profiles identify repeated static-file misses and broader rendering/ORM work as next candidates. See the [steady measurements](docs/rails-steady.md), [boundary experiment](docs/rails-boundary.md), and [class-path milestone](docs/rails-class-path.md) for controls and compatibility limits. The Rails output remains CRuby extensions; a packaged Rails application is future work. A separate bounded runtime branch now includes a native HTTP server, described below.

Inferred primitive signatures propagate across guarded calls, keeping Integer/boolean/nil values unboxed between methods. The loop fixture is 3.47x faster than its original Ruby with YJIT; a longer native comparison shows 1.43–1.44x from callee inlining and performance close to manually flattened native code. Tiny callers remain slower than Ruby/YJIT, allocation counts do not improve, and the extension grows about 23% in this unit. That milestone passes 22,697 checks. See the [typed-call report](docs/typed-calls.md).

[Derived byte views](docs/derived-byte-views.md) eliminate intermediate slice Strings and prove a narrow checksum accumulator safe enough for SIMD. The longer checksum kernel is 3.90–3.96x faster than the scalar compiled control, with no Ruby allocations in its selected region. Escaping String cases did not improve.

Earlier [guarded call fusion](docs/call-fusion.md) shares virtual String facts across methods and materializes nested response graphs at the boundary. It improves the generic compiled caller by 1.35–1.47x with YJIT; complete requests remain close to the earlier native fixture, and the manual Ruby control remains faster. That method adapter is pinned to a tested Linux CRuby library. Derived byte views use public C APIs. There is no packaged Rails application yet.

The [shared semantic pipeline](docs/semantic-pipeline.md) now preserves Ruby calls and lexical constants until analysis and connects class instance methods to guarded unboxed specialization. Its bounded class-loop fixture uses 3.07x less CPU than Ruby with YJIT, with unchanged allocations and a larger extension. The milestone passes 32,205 checks plus the Rails app's 12 tests.

[Terminal continuations](docs/continuations.md) now checkpoint rooted locals after callbacks and fall back without repeating effects. The longer fixture uses 4.17x less CPU than Ruby/YJIT, while the short fixture uses 11% more. Allocation counts are unchanged and RAM does not improve. This milestone passes 17,069 targeted checks plus the Rails app's 12 tests; general heap representations and continuations through later code remain future work.

[String continuations](docs/string-continuations.md) now remove temporary Strings from guarded length/scalar tails after callbacks. Pre-callback snapshots remain real rooted Strings. The large length-only fixture uses 69.94x less CPU than Ruby/YJIT by avoiding byte construction; the snapshot fixture improves by 2.18x and removes one of two String allocations. Large fixtures reduce peak memory pressure, while baseline RSS does not consistently improve. These are component results; 18,568 targeted checks and the Rails app's 12 tests pass.

[String-returning continuations](docs/materialized-continuations.md) now allocate one fresh output String after effects, keeping pre-effect snapshots real and rooted. The large String-returning fixture is 1.46x faster than Ruby/YJIT with three allocations reduced to one. An experimental product renderer matches pristine Rails response bytes across 16,000 timed HTTP requests. It saves about 200 objects/request against its staged compiled control but still uses about 400 more than original ERB, with no demonstrated request-level CPU or RAM win. The milestone passes 27,689 checks plus the Rails app's 12 tests.

[Existing Rails output buffers](docs/output-buffer.md) now support opt-in guarded native literal appends and checked alias installation without rewriting templates. The experiment passes 24,990 differential/boundary checks plus the Rails app's 12 tests, with matching responses across 9,000 timed HTTP requests. Allocations are unchanged; the component loses to ordinary Ruby in both JIT modes, and application CPU/RAM do not consistently improve. The subsequent terminal String sink experiments with a larger plain-String region; interprocedural Rails output regions remain the next target.

[Terminal String sinks](docs/string-sinks.md) now copy virtual fragments directly into an existing plain String after callbacks, removing three temporary Strings and preserving buffer identity and earlier writes. The opt-in prototype passes 22,222 checks plus the Rails regression suite. The growing-page component uses 2.61x less CPU with YJIT and cuts peak RSS about 78%, while fresh destinations use 3.44x less CPU but increase peak RSS about 16%. A manually fused Ruby reference remains faster on tiny/growing rows. This is not yet a Rails template optimization.

[Rails tag consumers](docs/tag-sinks.md) now have an opt-in compiler composition entry that can write a reviewed tag producer directly into the existing OutputBuffer after its Ruby escaping and callbacks. It preserves capture/replacement, guards safety and constructor behavior, and fixes an included-module `initialize`/`super` proof gap. With YJIT, the large component uses 1.81x less CPU and growing output uses 1.39x less, with peak RSS reduced about 53–54%. Small/attribute tags lose to Ruby, and fresh/escaping-heavy cases increase peak RSS. The milestone passes 26,013 checks plus the Rails regression suite. Those were component measurements; the subsequent template experiment below integrates one link call site.

[An unchanged Rails template](docs/template-sinks.md) now has one automatically recognized `link_to` region lowered through guarded helper prefixes into the existing `append=` consumer, with the expression result proven discarded in the complete generated program. The template and controller stay unchanged, escaping and callbacks remain in order, and helper/alias changes fall back without replay. Guarded ordinary dispatch removes CRuby method-binding allocations introduced by the compiler. Across 9,000 timed HTTP requests, the route allocates **7.4% fewer objects** but uses **8.7% more CPU with YJIT** and **5.1% more without**, with no consistent RAM or latency improvement. The experiment passes 7,970 checks plus the upstream suite; deployment remains opt-in.

[Producer execution boundaries](docs/template-prefix-costs.md) now have a Ruby-prefix control that removes six producer bridges while preserving live lexical lookup, interpolation conversion, and the existing sink proofs. It passes **8,018 checks** and the upstream suites. Across **16,000 matched timed HTTP requests**, the allocation saving remains **7.4%**, but the alternate prefix uses **10.2% more CPU with YJIT** and **9.1% more without** than original Ruby, and its median CPU also exceeds the previous compiled path. Diagnostic improvements did not predict application profitability; the alternate stays opt-in and native-prefix plans remain the default within the template experiment.

## Start here

- [Block delivery and Proc identity](docs/block-dispatch.md): a Ruby entry preserves Proc subclasses and singleton methods that the earlier C capture could normalize. Opt-in public/private forwarding removes one context allocation per query across 3.5 million queries, but YJIT CPU does not improve and RAM savings remain unproven. 3,794 focused and 610 instrumented checks pass, plus original suites and Rails regressions.
- [Native signatures and an unchanged constructor](docs/native-signatures.md): opt-in keyword parameters and real caller-block forwarding pass 1,359 focused and 228 instrumented checks plus original suites. Across 2.1 million complete queries, adding the native constructor regresses YJIT CPU 3.4–9.8% versus selective execution and adds one VM context allocation per query. The placement stays disabled; a separate census identifies the forwarding boundary as the next target.
- [Shared predicate guards](docs/predicate-guards.md): exact builtin-body proofs fix an inherited-Enumerable dispatch bug. Across a 5.6-million-query experiment, combined guard/ID changes use about 8% less CPU than the prior native path with YJIT, bringing medians close to Ruby, with overlapping ranges and no additional allocation or consistent RAM saving. The option stays disabled; 4,590 focused and 698 instrumented checks pass.
- [Original-body binding reuse](docs/graphlient-bindings.md): a weak receiver cache removes repeated module-binding allocations, but regresses small-query CPU and gives no consistent RAM saving across 8.4 million timed queries. It stays disabled. The experiment also fixes unsafe duplication of native GC payloads and passes 5,680 focused checks plus instrumented and upstream regressions.
- [Graphlient module predicates](docs/graphlient-predicates.md): accept unchanged included-module helpers and preserve retained block bindings through original-body fallback. Guarded loops pass the original suites, but selective execution still costs 9–11% more CPU than indent-only execution with YJIT and adds no allocation saving over it. The option stays disabled; the measurements expose guard, context and original-method binding costs.
- [Unchanged Graphlient query generation](docs/graphlient-literals.md): preserve Ruby's chilled literal behavior and optionally remove a guarded repetition temporary. Complete queries allocate 8.6–9.9% fewer objects; longer YJIT runs use about 18% less CPU than generic native but show no CPU win over Ruby or consistent RSS saving. The original suite passes with one unchanged private method compiled; repetition stays opt-in.
- [External source corpus](docs/source-corpus.md): six reproducibly selected Ruby libraries and two Rails apps, explicit CRuby baseline repairs, and a 245-file compiler audit. Shared `unless` support passes 8,252 focused checks; an unchanged Hana method passes its original suite through the native extension. Complete application compilation remains open.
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
- [Unchanged template region](docs/template-sinks.md): lower a consumed link automatically, preserve each helper/consumer boundary, and measure complete HTTP requests.
- [Producer execution boundaries](docs/template-prefix-costs.md): separate diagnostic bridge/guard observations from application timing and compare native versus Ruby producer prefixes.
- [Rails tag consumer](docs/tag-sinks.md): compose the reviewed producer/consumer, preserve constructor and safety dependencies, and measure escaping and destination lifetimes.
- [Terminal String sink](docs/string-sinks.md): fuse a larger output suffix, preserve commit/alias rules, and measure destination lifetimes.
- [Existing output-buffer consumer](docs/output-buffer.md): preserve raw-buffer identity and original append order, verify aliases/fallback, and measure untouched Rails templates. The native append option remains disabled by default.
- [Returning real String bytes](docs/materialized-continuations.md): materialize one returned String after effects, preserve snapshots, and compare an experimental product renderer against the original Rails ERB.
- [String consumers after effects](docs/string-continuations.md): recheck live inputs after callbacks, preserve original snapshots, and eliminate length-only temporary Strings.
- [Continuations after effects](docs/continuations.md): checkpoint rooted locals after a callback, specialize a pure tail, and fall back without repeating effects. The longer fixture beats YJIT; the short fixture loses.
- [Shared semantic pipeline](docs/semantic-pipeline.md): preserve Ruby calls before lowering, share effect summaries and primitive analysis across frontends, and specialize guarded instance-method graphs.
- [Steady HTTP measurements](docs/rails-steady.md): longer warmup/load windows, per-thread CPU affinity, complete-route profiles, and a verified nine-probe static-file miss candidate.
- [Ancestry and dispatch controls](docs/rails-boundary.md): remove guard Arrays, preserve dynamic lookup and keyword handling, and compare 37,500 production requests across independent controls.
- [CRuby internals study](docs/cruby-internals.md): inspect the pinned VM, identify a per-tag guard Array, and compare public ancestry predicates and dispatch APIs.
- [Lexical lookup and native entry](docs/rails-entry.md): preserve live constant lookup, share GC ownership across native frames, verify actual marking callbacks, and compare complete production requests.
- [Guarded Rails dispatch](docs/rails-dispatch.md): identify internal lexical-context allocations, replace eligible bridges, preserve visibility/missing-call behavior, and measure 24,000 production HTTP requests.
- [Compiled Rails class path](docs/rails-class-path.md): native controller bodies, guarded tag allocation removal, production assets/Puma/CSRF, and matched CPU/allocation/memory/latency controls.
- [External Rails baseline](docs/rails-baseline.md): the original ordinary-CRuby functionality/coverage audit and request profiles on Ruby 3.4.7 and 4.0.7, before the separate class frontend.
- [Inferred signatures and unboxed calls](docs/typed-calls.md): specialize primitive callees, propagate return types, preserve guards/fallback, and measure CPU/code-size tradeoffs.
- [Derived byte views](docs/derived-byte-views.md): allocation-free byte windows, whole-loop range proofs, SIMD, shared reductions, and backend layout/retention controls.
- [Architecture](docs/architecture.md): compilation boundaries, dynamic Ruby, memory, and deployment.
- [Crystal study](docs/crystal-study.md): useful implementation ideas and compatibility differences.
- [Roadmap](docs/roadmap.md): the experiments that decide whether to build further.
- [Semantic diagnostics proposal](docs/semantic-diagnostics.md): planned after performance optimization; structured evidence for compiler decisions, guard outcomes, and safe fallback, with deterministic human and machine output.
- [Benchmarks](benchmarks/README.md): reproducible CPU, allocation, and process-memory measurements.
- [Native experiment](docs/native-experiment.md): implementation, supported subset, verification, and measured limits.
- [String allocation experiment](docs/string-allocation.md): guarded concatenation, root liveness, and memory/CPU results.
- [Rendering experiment](docs/rendering.md): literal templates, interpolation semantics, and comparisons with CRuby/YJIT.
- [Deferred materialization study](docs/deferred-materialization.md): virtual objects, snapshot barriers, retention costs, and a staged-template opportunity.
- [Deferred String pass](docs/deferred-string-pass.md): implemented fusion across local assignments, guards/fallback, verification, and matched benchmarks.
- [Byte-length consumer](docs/bytesize-consumer.md): eliminate all String construction when a guarded final `bytesize` query needs only the length.
- [Call fusion and response graphs](docs/call-fusion.md): guarded inlining, shared facts, nested response materialization, and dynamic lookup fallback.
- [Scalar and Rack experiment](docs/scalar-and-rack.md): propagate virtual lengths through scalar control flow, cache literal facts, and measure a verified Rack fixture.

Build and verify the native experiment with Docker:

```sh
python3 tools/native.py image
python3 tools/native.py compile
python3 tools/native.py verify
python3 tools/native.py benchmark
```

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
