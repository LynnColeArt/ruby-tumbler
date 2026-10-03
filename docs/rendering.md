# Native Ruby rendering experiment

Implemented October 2, 2026. The compiler now accepts string literals and interpolation in its existing bounded Ruby grammar and compiles an ordinary HTML output template. This is output assembly inside a native CRuby extension, not a Rails view engine or standalone application.

## Source and optimization

`examples/rendering.rb` contains two equivalent templates:

```ruby
# frozen_string_literal: true

def render_card(title_html, body_html, footer_html)
  '<article class="card"><h2>' + title_html + '</h2><div class="body">' + body_html + '</div><footer>' + footer_html + '</footer></article>'
end

def interpolate_card(title_html, body_html, footer_html)
  "<article class=\"card\"><h2>#{title_html}</h2><div class=\"body\">#{body_html}</div><footer>#{footer_html}</footer></article>"
end
```

The original template pass analyzes each unchanged method. Its fusion requires a whole expression made only of literal text and read-only parameter references, with no escaping intermediate result. For `+`, only left-associated chains qualify. It supports 3–16 pieces and proves these inputs have no evaluation-time effects. A subsequent [deferred String pass](deferred-string-pass.md) handles bounded straight-line local assignments; arbitrary effects and general escape analysis remain conservative.

Runtime guards require exact String inputs, no singleton classes, the same non-dummy encoding, and valid code ranges. A `+` template also requires the public built-in String operator. Interpolation is independent of that operator and may bypass conversion after the String guards, matching Ruby's treatment of String inputs. A failed guard returns to the original expression order and dispatch without having converted any input. The fused path computes total length, allocates a fresh mutable output, and copies every piece once. These example inputs have already been HTML-escaped by the caller; the compiler has not implemented escaping or validated HTML safety.

## Literal and interpolation semantics

The frontend records literal bytes and effective encoding in a pool, including embedded null bytes, non-UTF-8 source encodings, and Unicode escape encoding overrides. Generated C uses fixed-width octal byte escapes. Pool entries are CRuby-interned Strings rooted for the extension's lifetime. Frozen literals return their interned object, preserving tested identity across calls, occurrences, and the original Ruby source. Mutable literals duplicate pool entries on each evaluation and cannot mutate the pool.

Ordinary literals currently require Ruby's existing `frozen_string_literal: true` or `false` directive. The pinned runtime's default chilled-literal behavior is rejected with a source diagnostic rather than silently changed. This is a prototype compatibility restriction, not a proposed language requirement. Dynamic interpolation remains mutable with either explicit policy; interpolation supports up to 64 pieces. Instance/global-variable interpolation and other syntax outside the bounded grammar remain unsupported.

The conservative interpolation path evaluates and converts pieces from left to right using CRuby's string-conversion API. It retains every converted String until all conversions finish, then joins them using encoding-aware buffer append operations. A later `to_s` can mutate an earlier String, or trigger collection and compaction; those effects must occur before joining. Non-String conversion results use CRuby's object-string fallback. String inputs bypass `to_s`, including overridden String conversions. Conversion failures and encoding failures preserve the tested order.

A single dynamic piece uses the source-encoded empty prefix emitted by CRuby. Multiple pieces begin with the first piece's encoding instead. The buffer path preserves code-range state and US-ASCII promotion; clearing or copying encoding caches differently caused observable `valid_encoding?` mismatches during development and is covered by regression cases.

Generated LLVM method bodies now have hidden linkage. Several compiled source units can load in one process without their numbered internal symbols binding to another extension's methods. Native methods still install in the shared `TumblerNative` test module; application namespaces and automatic method replacement remain future work.

The existing prototype limits apply: separate native entry points, no enclosing refinements, TracePoint/debugger equivalence, Ractor support, or reflection/backtrace equivalence. Allocation tracing, ObjectSpace observations, finalizer timing, and allocation-failure timing can differ when allocations are removed. Pooling constants has persistent runtime storage costs; a lower allocation rate does not itself establish lower application RAM.

## Reproduce and verification

```sh
python3 tools/native.py image
python3 tools/native.py compile --source examples/rendering.rb --output build/rendering
python3 tools/native.py verify
python3 tools/native.py rendering --output build/rendering
python3 tools/native.py rendering --output build/rendering --jit yjit
```

The combined suite passes **6,596 differential and boundary checks**. Added cases cover literals, frozen identity, fresh mutable storage, null bytes, Unicode escapes, ISO-8859-1 source, heredocs, empty/static interpolation, mixed and invalid encodings, private/missing/failed/non-String conversions, mutation of earlier pieces during conversion, conversion order before encoding errors, aliases, subclasses/singletons, loops, branch results, exceptions, GC stress and compaction, modified/private operators, loading several compiled files, and unsupported-source diagnostics. Allocation assertions independently verify the expected removal of five intermediates per concatenation-render call.

## Measured results

CRuby 4.0.7, Prism 1.8.1, Clang/LLVM 22.1.3, x86-64 Linux/musl. Three fresh processes per implementation/scenario alternate execution order; both implementations load the originals and native extension. Each process warms 1,000 calls, performs a full GC, and measures 50,000 calls with reused inputs and a byte-length checksum. Docker startup and the separate allocation profiling pass are excluded. Raw samples, runtime flags, host details, image identity, source checksum, and compiler manifests are recorded in the [JIT-disabled report](results/rendering-off.json) and [YJIT report](results/rendering-yjit.json).

Inputs have byte lengths 3/7/4 (small) and 128/1,024/64 (medium). Outputs are 96 and 1,298 bytes. Median total elapsed time:

| Runtime | Source pattern | Output | Ruby | Native | Ruby/native ratio |
| --- | --- | ---: | ---: | ---: | ---: |
| JIT disabled | Concatenation | Small | 21.527 ms | 11.320 ms | 1.90x |
| JIT disabled | Concatenation | Medium | 192.400 ms | 59.573 ms | 3.23x |
| YJIT | Concatenation | Small | 20.077 ms | 11.695 ms | 1.72x |
| YJIT | Concatenation | Medium | 191.125 ms | 63.527 ms | 3.01x |
| JIT disabled | Interpolation | Small | 12.637 ms | 10.370 ms | 1.22x |
| JIT disabled | Interpolation | Medium | 60.015 ms | 58.698 ms | 1.02x |
| YJIT | Interpolation | Small | 11.663 ms | 10.785 ms | 1.08x |
| YJIT | Interpolation | Medium | 57.341 ms | 58.139 ms | 0.99x |

Concatenation allocates six String results per Ruby call and one natively. The timed interval reports 300,016 versus 50,016 allocated objects, including instrumentation. A separate 1,000-call diagnostic pass with allocation tracing and GC disabled measures newly allocated String objects and their `ObjectSpace.memsize_of` storage, including owned buffers but excluding allocator/tracing overhead and other C allocations:

| Pattern | Size | Ruby String storage/call | Native storage/call | Reduction |
| --- | --- | ---: | ---: | ---: |
| Concatenation | Small | 800 bytes | 160 bytes | 80.00% |
| Concatenation | Medium | 5,797 bytes | 1,339 bytes | 76.90% |
| Interpolation | Small | 160 bytes | 160 bytes | 0.00% |
| Interpolation | Medium | 1,340 bytes | 1,339 bytes | 0.07% |

For concatenation, median GC counts fall from 21 to 5 (small) and 38 to 9 (medium) with either runtime configuration. YJIT medium GC time falls from 50.588 ms to 14.366 ms. CPU-time medians also decrease. For interpolation, both implementations allocate one String per call and have identical GC counts. The larger interpolation case is approximately tied; its YJIT native median is 1.4% slower. The one-byte storage difference is capacity bookkeeping, not a meaningful memory improvement.

RSS remains mostly runtime/heap footprint: YJIT medium concatenation peak RSS is 22.89 MiB in Ruby and 22.38 MiB natively; after full GC it is 16.31 and 15.79 MiB. Baselines differ, and these short runs do not establish retained-memory or sustained Rails RAM savings. Interpolation RSS is nearly identical.

The result demonstrates compiler removal of intermediate Strings from ordinary concatenation code. It also shows the limit: allocation-efficient Ruby interpolation already performs the same output construction well. Future work must measure gains beyond transformations that a Ruby source rewrite already achieves.

## Next experiment

The subsequent [deferred String pass](deferred-string-pass.md) implements private staged-fragment fusion across bounded local assignments and measures both the unchanged Ruby source and an allocation-efficient Ruby control. Snapshot-sensitive conversions use entry fallback. A [byte-length consumer](bytesize-consumer.md) now avoids the final String too. Future work includes scalar propagation, richer effect/escape analysis, and a minimal Rack request path to measure sustained allocation pressure, latency, CPU, and memory before claiming application-level benefits.

## Implementation references

- [CRuby String conversion and concatenation source](https://github.com/ruby/ruby/blob/master/string.c): reference for conversion order, encoding promotion, and code-range behavior. The implementation uses APIs from the pinned local runtime headers and differential tests; the current source branch is not an ABI guarantee for CRuby 4.0.7.
- [Ruby String C API](https://docs.ruby-lang.org/capi/en/master/d8/d68/include_2ruby_2internal_2intern_2string_8h.html): interning, duplication, conversion, and buffer append operations.
- [LLVM linkage reference](https://llvm.org/docs/LangRef.html#linkage-types): visibility of generated method bodies.
