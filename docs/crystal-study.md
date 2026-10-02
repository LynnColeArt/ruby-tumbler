# Crystal: what Tumbler can borrow

Source review recorded October 2, 2026. Reviewed Crystal commit `95750f1992f146e95b00974603a77b2c1b4d8282` and its version 1.21 documentation. This review contains no performance measurements.

Crystal demonstrates a Ruby-like language compiled through LLVM with inferred types, specialized methods, native data layouts, a garbage collector, and a standard-library HTTP server. Its language contract differs from Ruby's. It is evidence for useful implementation techniques, not evidence that unchanged Rails can already compile this way.

| Observed implementation | Tumbler lesson | Constraint |
| --- | --- | --- |
| Typed method instantiation caches by definition and argument information. | Specialize frequent call shapes and reuse variants. | Ruby method definitions can change; dependencies need guards or invalidation. |
| Ruby-like semantic analysis precedes LLVM generation. | Keep language information available before native lowering. | Ruby's dynamic operations require more conservative analysis and fallbacks. |
| Release builds run LLVM optimization passes. | Apply native optimization after Ruby-aware transformations. | LLVM cannot infer semantics hidden inside opaque runtime calls. |
| Known types map to concrete LLVM layouts. | Use unboxed native data inside proven regions. | Ruby identity, mutation, reflection, and arbitrary-precision integers can prevent direct substitution. |
| Pointer-containing and pointer-free allocations are distinguished. | Carry pointer metadata into memory management. | `malloc_atomic` here means the collector does not scan contents, not atomic synchronization. |
| Closures have explicit context layouts. | Analyze captures and environment lifetimes. | Escaping closures cannot be freed merely because a request ended. |
| HTTP responses write through buffered IO. | Avoid creating unnecessary whole-response strings. | Rack streaming and connection lifetimes still need compatibility work. |

## Source evidence

All links below pin the reviewed source revision:

- [Method instantiation and cache keys](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/compiler/crystal/semantic/call.cr#L364)
- [Semantic analysis stages](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/compiler/crystal/semantic.cr)
- [Compiler configuration and LLVM pass execution](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/compiler/crystal/compiler.cr)
- [Pointer classification](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/compiler/crystal/codegen/types.cr#L48)
- [LLVM type layouts](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/compiler/crystal/codegen/llvm_typer.cr)
- [Closure allocation](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/compiler/crystal/codegen/codegen.cr#L2147)
- [Default collector selection](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/gc.cr#L219) and [Boehm allocation](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/gc/boehm.cr#L194)
- [HTTP server](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/http/server.cr), [request processing](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/http/server/request_processor.cr), and [response IO](https://github.com/crystal-lang/crystal/blob/95750f1992f146e95b00974603a77b2c1b4d8282/src/http/server/response.cr)

## Where the analogy stops

Crystal's [Ruby comparison](https://crystal-lang.org/reference/1.21/crystal_for_rubyists/index.html#reflection-and-dynamic-evaluation) documents missing dynamic evaluation and reflection features and other behavior differences. Its [type inference](https://crystal-lang.org/reference/1.21/syntax_and_semantics/type_inference.html) has rules and boundaries; it does not establish that arbitrary Ruby types can always be inferred without restrictions.

Crystal's [macros](https://crystal-lang.org/reference/1.21/syntax_and_semantics/macros/index.html) generate code at compile time. Ruby's runtime `eval`, bindings, method generation, and class reopening require separate treatment. Crystal's [performance advice](https://crystal-lang.org/reference/1.21/guides/performance.html) also includes developer choices such as value types and IO-based construction; those improvements do not all happen automatically.

Crystal's [static-linking guide](https://crystal-lang.org/reference/1.21/guides/static_linking.html) describes dependency and platform constraints. Its [concurrency model](https://crystal-lang.org/reference/1.21/guides/concurrency.html) is another useful reference, but adopting fibers does not remove CRuby's VM lock.

The strongest starting point is a CRuby-compatible compiler experiment with Crystal-inspired specialization, layout analysis, and buffered output. Forking Crystal and adding a parser for Ruby would leave the hardest runtime compatibility work unresolved.
