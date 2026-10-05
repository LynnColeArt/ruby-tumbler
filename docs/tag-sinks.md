# Consuming a Rails tag without a returned SafeBuffer

Implemented October 4, 2026, following [terminal String sinks](string-sinks.md).
The compiler can now compose one reviewed Rails producer and consumer:

```ruby
output << builder.content_tag_string(name, content, options, escape)
```

Its explicit experimental native entry is:

```ruby
TumblerClassNative.append_tag(output, builder, name, content, options, escape)
```

This entry is compiler plumbing for a future call-site pass. It does not rewrite
ERB or `link_to`, compile their full call graphs, or install a new public Rails
helper. The original producer remains installed with its usual returning behavior.
No application syntax or template is changed by the experiment.

## Source and live dependency proofs

`TagSink` accepts only the pinned Rails 8.1.2 TagBuilder source, the sole selected
`content_tag_string` body, and its terminal interpolation followed by `.html_safe`.
It clones that lowered producer IR into an alternate native body with one hidden,
rooted destination input. Attribute generation, `present?`, HTML escaping,
constant lookup, and interpolation conversions execute through the existing
compiler bridges in their original order. The alternate body replaces only the
final materialization and consuming append.

The loader validates the current OutputBuffer `<<`, SafeBuffer `to_s`, and
SafeBuffer `html_safe?` against the reviewed file hashes and VM bodies. Matching
an arbitrary override to its own source never proves it canonical. Existing
String `html_safe` and SafeBuffer construction proofs remain required too. A live
lookup check from SafeBuffer's actual next ancestor also proves its initializer's
`super` call still reaches the core String initializer. This public C API sees
included ICLASS nodes, unlike Ruby's superclass view. The experiment exposed and
fixes this missing dependency in the prior SafeBuffer-returning fusion as well.
The manifest and semantic report record the composition and checkpoint.

Before entering the alternate producer, native checks the current public
producer method and exact builder class against its installed, captured entry.
An entry mismatch invokes the current public producer followed by the current
public output append. It preserves omitted versus explicit `escape` arguments.
Once the prefix has run, it is never replayed. Redefining the producer during
conversion does not replace the body already active in that invocation.

After all interpolation conversions, the runtime rechecks the safety/constructor
and constant dependencies, public OutputBuffer append, public SafeBuffer `to_s`
and `html_safe?`, and the public built-in `nil?` predicates used by those methods.
The output must have the exact reviewed OutputBuffer class. Only then does it
read the current `@raw_buffer`, so callback replacement and Rails capture select
the destination actually used by the original consumer.

The raw buffer must be an exact mutable UTF-8 String with valid/ASCII bytes and
public built-in `<<`. Input pieces must be exact plain Strings or exact original
SafeBuffers, with valid UTF-8 or ASCII-only US-ASCII bytes. The producer starts
with UTF-8 `<`, so these joins retain UTF-8. Unsafe input SafeBuffer state does
not certify bytes: the producer's original escaping has already executed.
A piece identical to the raw buffer rejects fusion to retain snapshot semantics.
Other encodings, broken bytes, subclasses, singleton classes, or changed lookup
use materialization and ordinary output dispatch.

The direct path checks the original interpolation's reserve/length and final
append length before preparing storage. It shares the existing commit primitive
with plain String sinks: retain adequate capacity, grow geometrically otherwise,
then copy pieces and publish length/code range without Ruby callbacks or GC.
Pointers are acquired after preparation. No fallback is possible after storage
preparation starts; allocation errors propagate with rooted-frame cleanup.
Frozen wrappers are allowed when their raw String is mutable, as in Ruby.

A failed suffix guard calls the existing String/SafeBuffer producer materializer
and invokes the live output append exactly once. Custom safety predicates,
constructors, conversions, append return values, exceptions, and private-method
failures remain observable. This reuses the rooted frame and already converted
pieces. No virtual SafeBuffer or marker object escapes into Ruby.

## Scope and limitations

`TUMBLER_TAG_SINK=1` requests the reviewed alternate body and fused consumer.
`TUMBLER_TAG_SINK_CONTROL=1` requests the same alternate entry but always
materializes the SafeBuffer before ordinary append. Both require
`TUMBLER_SAFE_INTERPOLATION=1` and the sole pinned producer selection. Flags are
opt-in; normal compiler/loader callers retain their earlier installer ABI.
The experiment still needs the pinned private method-entry adapter. A mismatched
runtime identity disables fusion and uses current public dispatch.

The direct path handles at most 16 converted pieces. It supports the reviewed
OutputBuffer consumer, not StreamingBuffer's block callbacks or arbitrary output
wrappers. Noncanonical consumers fall back. General caller-frame reflection,
refinements, TracePoint/debugger equivalence, Ractors, Fiber suspension across
native frames, ObjectSpace/allocation tracing, finalizer scheduling, and
allocation-failure timing remain outside the prototype contract.

The complete `link_to` / `content_tag` / Erubi chain needs further proofs before
this entry can replace an existing template call site. In particular, overridden
helpers can observe a returned tag object or perform work afterward. There is no
HTTP performance or application RAM claim from this component milestone.

## Verification

Native, materializing control, and unavailable-lookup modes run the same checks
with YJIT on and off. Initial output/safety overrides are tested before loading.
Differential cases cover real Rails escaping, unsafe/trusted SafeBuffers, names,
attributes, random bytes/encodings, callback order, buffer replacement, aliasing,
freezing, singleton/subclass wrappers, capture, GC stress and compaction, throws,
and changes to producer/consumer/safety/constructor/constants during conversion.
Mutation sides run in independent forked children so prior invalidations cannot
mask another guard. A producer change during its active body is tested separately
from a change before entry. Allocation checks isolate a consumed tag result.

There are **3,790 new tag checks**, **10,744 plain-sink regressions**,
**8,580 String/scalar/kernel regressions**, and **2,899 shared class/Rails checks**:
**26,013 checks**, plus the upstream app's **12 tests / 48 assertions**. The old
plain String and String-returning behavior still passes after extracting the
shared commit primitive. Existing functional HTTP responses match in the shared
regression; the new composition is not used by those routes.

## Component measurements

The benchmark loads ActionView/ActiveSupport 8.1.2 directly, without booting an
application, database, template, Rack stack, or HTTP server. Three fresh-process
rotations compare original Ruby, the materializing compiled control, and native.
Each sample warms 2,000 calls and times 100,000 calls at concurrency one, with
verified CPU affinity 4 on a shared host. Every sample verifies output bytes and
native counters. Code ranges are warmed. No profiler runs during timing.

Small/attributes content is 16 bytes; the escaping-heavy case uses 8,192 bytes
of repeated `<>&"`, requiring a real escaped String. Other cases use 8,192 bytes.
Small/large, attributes, and escaping-heavy cases clear the raw destination per
call; pinned CRuby discards its backing storage on clear. Growing appends 100 tags
before clearing. Fresh creates an OutputBuffer and its raw String each call.
Escaping remains enabled in all cases. Its result stays real; the library can
reuse an unchanged input, so the plain-content cases allocate no escaped copy.
The escaping-heavy case retains its allocated escaped snapshot. The attributes
case generates href/class attributes through the ordinary Ruby producer prefix.

GC counts are captured around timing; RSS is read after a full collection and
peak RSS includes boot/warmup. All modes retain the same live content and expected
output. Reduced allocation counts do not by themselves prove lower resident
memory. Full individual samples, source/ABI/flags, hashes and controls accompany
the measurements.

Median process CPU seconds for 100,000 calls, with YJIT:

| Case | Original Ruby | Compiled control | Native sink | Ruby/native ratio |
|---|---:|---:|---:|---:|
| Small | 0.0792 | 0.1240 | 0.1133 | 0.70x |
| Large | 0.9448 | 1.0662 | 0.5212 | 1.81x |
| Growing | 1.3418 | 1.5416 | 0.9625 | 1.39x |
| Fresh | 1.2662 | 1.7721 | 1.0274 | 1.23x |
| Attributes | 0.3729 | 0.4458 | 0.4692 | 0.79x |
| Escaping-heavy | 7.8793 | 10.7251 | 6.1805 | 1.27x |

The same comparison with YJIT disabled:

| Case | Original Ruby | Compiled control | Native sink | Ruby/native ratio |
|---|---:|---:|---:|---:|
| Small | 0.1205 | 0.1576 | 0.1360 | 0.89x |
| Large | 1.0359 | 1.1414 | 0.5397 | 1.92x |
| Growing | 1.4548 | 1.5372 | 0.9405 | 1.55x |
| Fresh | 1.4035 | 1.6120 | 1.0380 | 1.35x |
| Attributes | 0.5746 | 0.6707 | 0.6146 | 0.93x |
| Escaping-heavy | 10.7667 | 10.9882 | 6.1747 | 1.74x |

A ratio above one means less CPU for native. With YJIT, small tags use **43% more
CPU**, and the attributes case uses **26% more**. The attributes case also loses
to the compiled control. The large/growing wins justify pursuing a larger caller
region, rather than enabling this entry for every tag. Escaping-heavy Ruby samples
span 7.86–10.61 seconds with YJIT and 8.69–10.85 without; native spans 6.17–6.42
and 6.09–6.20 respectively. Three shared-host repetitions establish component
evidence, not a precise application speedup prediction.

Median allocated objects across the timed calls are identical in both JIT modes:

| Case | Original Ruby | Compiled control | Native sink |
|---|---:|---:|---:|
| Small / large / growing | 300,011 | 100,011 | 11 |
| Fresh | 500,012 | 300,012 | 200,012 |
| Attributes | 1,600,011 | 1,400,011 | 1,300,011 |
| Escaping-heavy | 500,011 | 300,011 | 200,011 |

The 11/12 objects include measurement overhead. Plain-content reuse cases remove
all per-tag Ruby allocations in this region; fresh destinations and actual
escaping retain their real objects. This does not eliminate backing-storage
allocation. Reused plain-content cases trigger no GC during native timing.
The escaping-heavy case still triggers 112 minor / 3 major collections, versus
194 / 5 for original Ruby with YJIT and 228 / 2 without.

Median process peak RSS in MiB, original Ruby → native:

| Case | YJIT | JIT disabled |
|---|---:|---:|
| Small | 43.43 → 42.37 | 41.23 → 39.12 |
| Large | 92.83 → 42.47 | 90.69 → 39.37 |
| Growing | 93.93 → 44.17 | 92.12 → 40.88 |
| Fresh | 97.56 → 102.66 | 95.42 → 100.49 |
| Attributes | 43.01 → 43.82 | 40.77 → 41.00 |
| Escaping-heavy | 140.57 → 148.63 | 128.54 → 145.72 |

Large/growing peak RSS falls about **53–57%**, but fresh destinations increase
about **5%** in both modes. Escaping-heavy peak RSS increases **6% with YJIT** and
**13% without**, despite fewer objects and less CPU. Post-collection resident
memory remains close to the original and does not show a consistent saving.
Allocator/collection behavior and destination lifetime need further work.
The native extension is 46,008 bytes versus the materializing control's 43,568
bytes, an increase of about 6% for this unit.

Evidence: [YJIT samples](results/tag-sink-benchmark-yjit.json),
[JIT-disabled samples](results/tag-sink-benchmark-off.json),
[tag verification with YJIT](results/tag-sink-verify-yjit.json),
[tag verification without JIT](results/tag-sink-verify-off.json),
[plain-sink regressions with YJIT](results/tag-sink-string-regression-verify-yjit.json),
[plain-sink regressions without JIT](results/tag-sink-string-regression-verify-off.json),
[String/scalar/kernel regressions](results/tag-sink-string-regression-regression-yjit.json),
and [shared class/Rails regression](results/tag-sink-regression-verify.json).

## Next boundary

The useful next target is the complete caller region: prove which tag/link results
cannot escape, retain all helper callbacks and visible writes, and amortize guards
without assuming methods stay unchanged across effects. Small-tag guard and entry
costs need a profitability decision before automatic call-site selection. The
fresh-destination memory behavior also remains part of the acceptance evidence.
Semantic diagnostics stay after the performance work.

The subsequent [unchanged-template experiment](template-sinks.md) now lowers one
consumed `link_to` expression through reviewed Ruby helper prefixes into the actual
Erubi `append=` consumer. It retains callback boundaries and opt-in deployment;
complete-route profitability is measured separately from these component results.

## Reproduction

The pinned image is
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`, with
CRuby 4.0.7 revision `229531a6cfbf07e3caef30dbac24a2a3f3fed482`, Prism 1.8.1,
LLVM/Clang 22.1.3, Rails 8.1.2 and x86_64-musl. All regression units use new build
roots; historical measured binaries remain untouched.

```sh
python3 tools/tag_sinks.py build
python3 tools/tag_sinks.py verify --jit yjit
python3 tools/tag_sinks.py verify --jit off
python3 tools/tag_sinks.py benchmark --jit yjit --cpu 4
python3 tools/tag_sinks.py benchmark --jit off --cpu 4
python3 tools/string_sinks.py build --output build/tag-sink/string-regression --report-prefix tag-sink-string-regression
python3 tools/string_sinks.py verify --jit yjit --output build/tag-sink/string-regression --report-prefix tag-sink-string-regression
python3 tools/string_sinks.py verify --jit off --output build/tag-sink/string-regression --report-prefix tag-sink-string-regression
python3 tools/string_sinks.py regression --jit yjit --output build/tag-sink/string-regression --report-prefix tag-sink-string-regression
python3 tools/semantic.py build --output build/tag-sink/regression --report-prefix tag-sink-regression
python3 tools/semantic.py verify --output build/tag-sink/regression --report-prefix tag-sink-regression
```
