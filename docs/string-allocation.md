# String allocation experiment

Implemented October 2, 2026. This experiment removes intermediate String allocations while preserving the tested behavior of ordinary Ruby source. It uses the existing bounded compiler and CRuby runtime; it is not Rails support or an application packaging milestone.

## Source and execution

```ruby
def assemble(prefix, value, suffix)
  prefix + value + suffix
end
```

The compiler recognizes a whole expression consisting of a left-associated `+` chain over read-only parameters. No intermediate result escapes, and reading the operands has no evaluation-time effects. The initial pattern supports 3–16 parts, including repeated aliases. Right-associated expressions, assignments inside the chain, and other method bodies remain on the existing execution paths.

At runtime, fusion requires exact String objects, no singleton classes, a public built-in String `+`, the same non-dummy encoding on every part, and valid input code ranges. Ineligible cases use the original operator order and Ruby dispatch. This includes subclasses, coercions through `to_str`, modified operators, mixed encodings, and invalid byte sequences that could become valid when joined.

The runtime checks lengths for overflow, allocates the final String once, copies each input once, and sets the encoding and code range. Input values are kept in explicit volatile stack slots across allocation and protected with Ruby's GC guard API; input data pointers are obtained after allocation, since compaction could move embedded String data. Inputs are untouched, and each output is fresh and mutable, matching the tested String `+` behavior. There are no user dispatches or explicit safepoints between guard validation and copying on this path.

The existing prototype restrictions still apply: there is no transparent method replacement, debugger/TracePoint equivalence, enclosing refinement support, or Ractor support. Removing allocations changes allocation-tracing and ObjectSpace observations and can change GC/finalizer timing. The optimization does not claim to preserve those observations or allocation-failure timing.

## Temporary-root liveness

The conservative LLVM emitter now tracks temporary ownership structurally. After an operand or discarded expression is consumed, its root is cleared to nil and its slot can be reused. The result is rooted before its operands are released. Locals remain separate roots, and local reads still take snapshots to preserve left-to-right evaluation when a later operand assigns to the same variable.

Branches share a result root and release their branch temporaries. Loop predicates and discarded body results release their temporaries before the next iteration. Registered roots still use `rb_ensure` cleanup on return, exceptions, and interruption. This reduces roots according to maximum simultaneous expression liveness rather than the total number of expression nodes; local-variable liveness across the control-flow graph is future work.

For `assemble`, the generic frame decreases from eight roots to six. For the four-part example, it decreases from eleven to seven. The fused path avoids registering those generic roots entirely.

## Reproduce

```sh
python3 tools/native.py image
python3 tools/native.py compile --source examples/strings.rb --output build/strings
python3 tools/native.py verify
python3 tools/native.py strings --output build/strings
python3 tools/native.py strings --output build/strings --jit yjit
```

The benchmark runs three fresh processes per implementation and scenario, alternating implementation order. Both implementations load the native extension to keep the runtime footprint comparable. Each process warms 1,000 calls, runs a full GC, and measures 50,000 calls. Inputs are held and reused. Timing includes invocation, concatenation, and a byte-length checksum; it excludes container startup and profiling.

The small case returns 14 bytes from parts of 3, 7, and 4 bytes. The medium case returns 1,216 bytes from parts of 128, 1,024, and 64 bytes. These are deliberately narrow workloads, not Rails rendering benchmarks.

Allocated String storage is measured in a separate 1,000-call diagnostic pass with allocation tracing enabled and GC disabled. Newly allocated Strings are identified by allocation generation, then measured with `ObjectSpace.memsize_of`. This includes String object storage and owned buffers; it excludes allocator overhead, tracing metadata, and other C allocations. The diagnostic pass is outside CPU timing and all RSS snapshots.

## Recorded results

CRuby 4.0.7, Prism 1.8.1, Clang/LLVM 22.1.3, x86-64 Linux/musl, Docker with a 1 GiB memory limit. Raw data, host details, image identity, runtime flags, source checksum, and compiler manifest are committed in the [JIT-disabled report](results/string-allocation-off.json) and [YJIT report](results/string-allocation-yjit.json).

Median elapsed time over 50,000 calls:

| Runtime | Case | Ruby source | Native variant | Speedup |
| --- | --- | ---: | ---: | ---: |
| JIT disabled | Small | 11.410 ms | 9.098 ms | 1.25x |
| JIT disabled | Medium | 114.629 ms | 60.737 ms | 1.89x |
| YJIT enabled | Small | 11.032 ms | 9.696 ms | 1.14x |
| YJIT enabled | Medium | 105.112 ms | 60.073 ms | 1.75x |

The timed pass allocated approximately 100,000 objects in Ruby and 50,000 natively, plus the same small measurement overhead. The separate diagnostic pass found exactly 2,000 versus 1,000 String objects:

| Case | Ruby String storage per call | Native storage per call | Reduction |
| --- | ---: | ---: | ---: |
| Small | 80 bytes | 40 bytes | 50.00% |
| Medium | 2,450 bytes | 1,257 bytes | 48.69% |

Median GC counts decreased from 19 to 9 in every tested configuration. With YJIT, median GC time in the medium case decreased from 28.195 ms to 15.097 ms. CPU time also decreased in the recorded samples.

Resident process memory did not show a consistent material reduction. Peak RSS differences were small, and the native small/YJIT case was slightly higher. RSS after a full GC returned near each process's baseline. These results establish lower allocation volume and collector work for this pattern, not lower Rails RAM usage or general Ruby speedups. YJIT did not substantially improve this allocation-heavy benchmark; arithmetic and other workloads have different profiles.

## Verification and next work

The combined suite checks arithmetic and heap paths against Ruby, including encoding and byte properties, invalid encoding sequences, encoding compatibility errors, empty and large strings, embedded null bytes, frozen inputs, aliases, fresh output identity, storage independence, instance variables, subclasses, singleton methods, operator visibility/redefinition, and coercion that mutates a later argument. GC stress and automatic/forced compaction exercise both fused and generic paths, including live intermediate heap results. A separate allocation assertion verifies that at least one allocation per three-part call is removed.

A subsequent [rendering experiment](rendering.md) implements literal/interpolated templates with a guarded proof for read-only pieces. These measurements describe the earlier parameter-only revision. Next, expand effect/escape analysis beyond whole-expression patterns and add local-root liveness across control flow. Native loops need continuation state across safepoints. Application memory measurements should follow on a sustained Rack/Rails workload with representative caches, concurrency, and serialization.

## API references

- [Ruby String allocation and concatenation APIs](https://docs.ruby-lang.org/capi/en/master/d8/d68/include_2ruby_2internal_2intern_2string_8h.html)
- [Encoding-aware String APIs](https://docs.ruby-lang.org/capi/en/master/d8/d7c/include_2ruby_2internal_2encoding_2string_8h.html)
- [Code-range mixing](https://docs.ruby-lang.org/capi/en/master/df/d43/coderange_8h.html)
