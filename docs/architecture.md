# Architecture proposal

This is a design hypothesis, not an implemented compiler. The initial target is an explicitly versioned Ruby/Rails combination on Linux; compatibility claims must name the versions, gems, and features tested.

## Fixed interface and redesign freedom

The user's architectural constraint is: "We have the freedom to totally redesign
any piece of the system we need to, as long as language parsing stays compatible."
Ruby source remains accepted without new ownership syntax or required type
annotations. The parser implementation itself can change if its accepted syntax
and interpretation remain compatible with the declared Ruby version.

Runtime execution, object layouts, allocation, collection, method dispatch,
calling conventions, compiler backend, ORM integration, and the server are all
open to redesign. The current CRuby extension architecture provides a reference
and experimental integration surface. Retaining its C API, heap layout, global
VM lock, or individual bridge calls is not a permanent architectural requirement.
The Ruby/Rails behavior corpus continues to evaluate whether a replacement runs
the intended applications. Proposed behavioral or native-gem compatibility
restrictions must be stated explicitly.

One candidate is an execution runtime shared by compiled code and generic Ruby
execution. It could own method/constant dependency versions, use direct native
calling conventions between compiled methods, keep inferred values unboxed,
and provide precise roots and continuations for callbacks. Generic execution
would share the same object and exception machinery, reducing crossings between
independent execution systems. A compatible parser and generic executor would
still handle dynamic source when that capability is required. That general
architecture remains proposed; the bounded implementation below explores part
of it without establishing full compatibility or application performance gains.

The [compiler-owned runtime experiment](owned-runtime.md) now implements a small
version of that seam: one shared tagged ABI and nonmoving heap, a generic bytecode
interpreter, inferred native scalar calls, virtual String consumers, direct tagged
returns, and cached method/operator proofs keyed to runtime-owned mutation.
The [container extension](owned-graphs.md) adds shared Arrays/Hashes, iterative
cyclic tracing, retained outputs, and native response construction with exact
roots. Inline initial cells are an independent opt-in representation experiment.
The [body-consumption experiment](owned-consumption.md) adds a guarded native
byte-counting loop over retained Arrays and fuses pure producers with terminal
scalar consumers. Derived fragment lengths eliminate response containers and
body Strings only when their identities cannot escape; returned graphs remain
real. The [output-writer extension](owned-writer.md) now copies actual fragments
into an existing mutable String, preserving its identity and committing writes
in chunk order. Input/destination aliasing retains materialized snapshots;
fallback checks precede effects, and errors/cancellation preserve committed
prefixes without replay. Tracked geometric String capacity supports reuse but
can retain spare bytes after clearing. General effect/escape inference and
network byte delivery remain open.
The [closure/unwind extension](owned-closures.md) adds lexical binding cells,
escaping and nested lambdas, cyclic environment tracing, and reviewed
rescue/else/ensure handling across native writes. Only captured locals are boxed;
handler stacks use static capacity bounds. Pure native callees remain guarded
after effects. [Local escape analysis](owned-escape.md) now expands proven
direct-only lambda calls into rooted caller bytecode, removes their closure/cell
allocations, and preserves logical call depth and handler boundaries. Original
heap bytecode remains an independent control and the path for unproven cases.
The fixture produces a static executable without CRuby. General modules, nonlocal block control flow, exception objects, dynamic source,
and Rails execution remain outside this bounded prototype. The subsequent
[object milestone](owned-objects.md) adds bounded classes and instances.

The [streaming body extension](owned-stream.md) adds positional blocks, lexical
yield, named block forwarding, and guarded Array#each block expansion. A native
callback retains managed values and acknowledges each delivered chunk before
enumeration advances. Compiled close/ensure releases source storage on normal
completion and failure; a Ruby body adapter checks this seam through Rack lint.
The [object milestone](owned-objects.md) now adds real instances, inherited
receiver lookup, constructors, private methods, ivars, and lexical receiver
capture using the same collector. Mutation revisions guard an optional
class/selector lookup cache; VM and native activations remain independent
controls. Native Rack networking is the next application boundary.

The [producer-boundary measurements](template-prefix-costs.md) make a runtime
boundary experiment a reasonable next candidate alongside larger rendering
regions. Prototype a bounded dispatch/invalidation and calling-convention seam,
measure its complete cost against ordinary CRuby, and verify mutations and
fallback before expanding it. A collector or object-layout redesign can be
evaluated independently; the freedom to redesign does not require replacing
every subsystem in one experiment.

## Compilation pipeline

```text
Ruby source + locked gems + application resources
                  |
       parse and discover reachable code
                  |
     Ruby-aware IR, with source provenance
                  |
  type/effect/escape analysis + specialization
                  |
           LLVM IR -> native code
                  |
    link with compatibility runtime + server
                  |
           application executable
```

Prism is a candidate parser. CRuby instruction sequences are another useful input for a first experiment, particularly for code Ruby has generated. They describe VM operations; serializing an instruction sequence does not produce native machine code. Ruby version details must be pinned.

Keep method lookup, object identity, exceptional control flow, allocation, and potential class mutation explicit in the Ruby-aware IR. Lowering everything immediately to opaque C runtime calls would hide the facts needed to eliminate work. LLVM is the proposed native backend; it does not supply Ruby semantics.

The [shared semantic pipeline](semantic-pipeline.md) now implements the first
slice of that order for both experimental frontends. Ruby sends and lexical
constants survive until analysis; guarded primitive call graphs use unboxed
interfaces, and the generic backend retains live Ruby bridges. Conservative
effect summaries are emitted alongside the existing primitive proofs. Other
representation passes still use compatibility projections. General lifetime
analysis remains proposed work. A subsequent [bounded continuation](continuations.md)
now checkpoints rooted locals after effects and falls back at a terminal pure
suffix. [String consumers](string-continuations.md) reuse virtual construction
plans after callbacks while retaining real pre-effect snapshots. General heap
representations and continuations through later code remain
proposed work.

[String materialization continuations](materialized-continuations.md) now allocate
one fresh returned String after all rejection checks. Original snapshots and
input roots survive the allocation. The experimental Rails product renderer
preserves original response bytes; its helper/conversion costs are measured
against pristine ERB as well as the same staged renderer's disabled control.

The initial native experiments use a pinned CRuby runtime for unknown operations, object allocation, exceptions, and GC integration. Native code must participate in root tracking and safepoints. This is a compatibility bridge, with real memory and concurrency limits: retaining CRuby also retains its object model and, initially, its global VM lock. An embedded server alone does not make Ruby execution parallel. Future experiments may replace this execution boundary under the redesign freedom above.

## Generated code and dynamic behavior

Different forms of dynamism need different treatment:

| Operation | Proposed treatment |
| --- | --- |
| Literal or provably known `eval` source | Compile the known source; preserve binding, exceptions, visibility, and execution timing. |
| Framework method generation with known inputs | Lower or capture the generator and its products, retaining the original installation point. |
| Method replacement, class reopening, or runtime lookup | Track dependencies; invalidate or guard specialized calls and enter a generic fallback when needed. |
| Source supplied after deployment | A compatible runtime must still parse and execute it, or an explicitly selected sealed build must reject that capability. |

Executing a Rails boot and recording the resulting methods is a discovery aid. It does not prove that every runtime path has been seen. Build-time execution must not accidentally freeze secrets, database connections, time-dependent values, tenant configuration, or arbitrary initializer effects into an artifact. Rails eager loading provides information, not proof that future method tables cannot change.

Two potential deployment modes have different contracts:

- **Compatible:** retain a dynamic execution fallback for behavior the compiler cannot resolve.
- **Sealed:** accept only applications whose allowed code-loading and code-generation operations can be resolved or constrained, with clear diagnostics for unresolved operations.

Sealed mode could reduce runtime code-generation attack surface. Compilation does not prevent SQL injection, command injection, unsafe deserialization, or other misuse of input. No security claim follows simply from producing a binary.

## Memory strategy

Optimize the work before replacing the collector:

1. Inline and specialize where dependencies can be proven or guarded.
2. Eliminate unused objects and intermediate arrays and strings.
3. Replace nonescaping objects with scalar fields or stack storage where observable behavior permits it.
4. Use compact, unboxed representations inside proven native regions; box at Ruby boundaries when necessary.
5. Stream serialization into output buffers and bound buffer growth.
6. Keep unknown or escaping objects on a tracing heap initially.

The [deferred materialization study](deferred-materialization.md) separates delaying a Ruby object allocation from preserving the original byte-snapshot point, and demonstrates a retained-input cost that allocation counters miss. A [bounded pass](deferred-string-pass.md) now tracks virtual String constructions across straight-line local assignments and materializes one returned String. Its [byte-length consumer](bytesize-consumer.md) can return the checked length without allocating any String. The [scalar extension](scalar-and-rack.md) propagates these lengths through local assignments, arithmetic, comparisons, and bounded scalar branches, returning an immediate result. It also caches frozen literal metadata while checking mutable input/class/method dependencies on entry. Exact-input, encoding, operator/consumer, original-construction, and overflow checks select a pure region; otherwise execution enters the conservative body before effects. [Guarded call fusion](call-fusion.md) now shares these facts across bounded same-receiver calls and materializes nested response graphs, retaining dynamic method dependencies and the original generic body. Its pinned private-symbol adapter is an experiment, not the proposed portable runtime interface. [Terminal String continuations](string-continuations.md) now retain real pre-effect String snapshots and specialize length/scalar tails after callbacks. Independent snapshot buffers, path-specific String state, control-flow-sensitive escapes, and nonterminal continuations remain proposed work.

[Derived byte views](derived-byte-views.md) now track bounded slices as source/start/length facts, fold nested windows, and recognize pure byte-reduction loops. A range proof permits narrow SIMD accumulation and reuses repeated scans. Scalar consumers allocate nothing; escaping aliases materialize once as owned Ruby Strings. Input/class/method/bounds guards select the original generic body before effects. Actual escape-copy and retention controls constrain the memory policy: the tested CRuby slices already own their bytes, and forcing copies did not improve CPU. This pass uses public C APIs and is separate from the private lookup adapter.

[Inferred signatures and unboxed calls](typed-calls.md) now propagate Integer/boolean/nil facts through bounded same-receiver call graphs. Entry guards validate primitive inputs, built-in operators, and transitive method identities; typed callees share one work budget and propagate failure to the root before effects. LLVM can inline the unboxed interfaces. This is guarded candidate specialization with strict return types, rather than general union/shape inference. Its CPU gains come with code-size and metadata costs; these immediate-value fixtures do not reduce heap allocations.

Object identity, reflection, finalizers, mutable aliases, and native extensions can make an otherwise attractive representation change invalid. Ruby integers also require overflow paths to preserve arbitrary-precision behavior. Strings carry encoding and mutation semantics.

Zig's allocator discipline is useful inside the implementation: make allocation purpose and lifetime explicit, and use arenas for compiler scratch data and runtime buffers with established lifetimes. Request completion is not a sufficient lifetime proof for all Ruby objects. Caches, jobs, closures, streaming responses, and upgraded connections can retain objects beyond a request.

Rust's ownership and alias reasoning is useful as an inferred compiler fact. Tumbler should not require the Ruby developer to express borrow rules. Uncertain lifetimes remain managed; a profile that happens to show no escape is insufficient.

A later runtime could use precise stack maps and a different tracing collector. Collector replacement requires a policy for native gems, raw object references, pinning, barriers, and finalizers. Measure allocation removal and retained memory first. Reference counting alone would not handle Ruby object cycles.

## ORM intermediary

Keep query structure, identifiers, and parameter values separate in an IR before SQL serialization. Preserve source information about where values enter queries. Arel and ActiveRecord already provide useful structured paths and parameter binding; investigate their actual lowering before adding a competing layer.

Compiler transformations must preserve adapter semantics, transaction boundaries, callbacks, prepared statements, and connection ownership. Parameters bind values; identifiers and operators need separate structural handling. An arbitrary interpolated SQL string has already lost the distinction between intended syntax and input, so a later parser cannot reliably reconstruct it. SQL strings that cannot be analyzed must remain explicit compatibility boundaries.

## Binary and server

Bundling is a separate engineering milestone from native optimization. Include application resources and supported dependencies, with target-specific linking and native-gem decisions. A single deployable artifact does not imply one artifact works on every OS, or that databases, secrets, writable state, and certificates cease to be external concerns.

An embedded server should implement Rack semantics and bounded resource use, including slow clients, streaming, cancellation, keep-alive, and shutdown. Begin with a small compatible application. Select the networking implementation after profiling and interoperability tests.

## Reference points

- [Prism](https://ruby.github.io/prism/)
- [CRuby instruction sequences](https://docs.ruby-lang.org/en/4.0/RubyVM/InstructionSequence.html)
- [Ruby C extension GC integration](https://docs.ruby-lang.org/en/4.0/extension_rdoc.html)
- [Ruby eval and bindings](https://docs.ruby-lang.org/en/4.0/Kernel.html#method-i-eval)
- [Rails constant loading and reloading](https://guides.rubyonrails.org/autoloading_and_reloading_constants.html)
- [ActiveRecord conditions and parameterization](https://guides.rubyonrails.org/active_record_querying.html#conditions)
- [Sorbet's experimental AOT compiler](https://sorbet.org/blog/2021/07/30/open-sourcing-sorbet-compiler)
