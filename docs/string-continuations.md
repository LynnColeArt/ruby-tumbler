# Virtual String consumers after effects

Implemented October 4, 2026. Class methods can now specialize a terminal String
construction and scalar consumer after callbacks. The successful suffix keeps
temporary Strings virtual and returns an immediate value. If a guard or checked
arithmetic fails, the original suffix executes in the same rooted frame, without
repeating the callback. Ruby source syntax is unchanged.

## Two distinct lifetimes

```ruby
def live(callback, left, right)
  callback.call(left)
  header = "[#{left}]"
  body = "(#{right})"
  output = header + body
  length = output.bytesize
  length * 2
end
```

The callback executes through the generic Ruby bridge. At its return, the compiler
reads `left` and `right` from rooted locals and checks their **current** classes,
encodings, code ranges, and lengths. It checks the public built-in String `+` and
`bytesize` definitions and Integer `*`. The bounded suffix then computes the
checked scalar result without creating its three Strings, copying their bytes,
or allocating a Ruby descriptor. Input mutation inside the callback is visible.

```ruby
def snapshot(callback, input, suffix)
  saved = "[#{input}]"
  callback.call(input)
  output = saved + suffix
  output.bytesize
end
```

Here `saved` is created at its original point and remains rooted across the
callback. If the callback changes `input`, the already-created `saved` retains
its original bytes. The suffix can eliminate `output`, but **cannot replace
`saved` with a view of the now-mutated input**. This implementation retains a real
Ruby String for that snapshot. It does not carry a borrowed virtual byte view
through an unknown effect, nor implement independent snapshot buffers or a new
heap representation. That distinction is a necessary lifetime boundary.

## Shared analysis and failure

`SemanticPipeline` projects explicit zero-argument `bytesize` sends as candidates
for the existing `ScalarStrings` analyzer. Generic lowering retains the original
send and dispatch behavior. `Continuation` reuses the bounded String/scalar plan
alongside its existing Integer and inferred-call plans. The manifest and semantic
report record the split, live inputs, constructions, queries, and scalar graph.
Runtime statistics add `continuation_strings` successes.

String facts are validated after the prefix. Exact plain Strings without singleton
classes, a shared nondummy encoding, and valid/ASCII code ranges are required.
Every original construction is checked, including dead constructions. Overflow
of a scalar computation rejects the speculative result. Unknown conversion,
subclasses, overrides, changed visibility, incompatible encodings, and other
unsupported cases execute the generic suffix. No speculative writes update the
checkpoint's locals, and no callback, allocation, or explicit safepoint occurs
in the successful region. Code-range validation can scan cold input bytes.

The class literal pool now initializes the same frozen-literal length/encoding/
code-range metadata used by kernel String plans. Mutable input facts are never
cached across callbacks. The `uncached` diagnostic build reads literal metadata
dynamically and verifies equivalent behavior.

Only terminal regions are supported: success returns immediately, so suffix-local
assignments need no publication into later Ruby code. Limits remain 32 candidate
cuts, 16 live inputs, 64 statements/atoms/constructions, 16 pieces per construction,
128 scalar nodes, and 16 branches. String construction or assignment in branch
arms, arbitrary sends, and escaping String results remain outside this String
specialization. They can still execute generically. Existing class-frontend,
reflection/tracing, Fiber/Ractor, runtime, and GC restrictions still apply.
ObjectSpace/allocation tracing, finalizer timing, and allocation-failure timing
are outside the optimized behavior contract, as in the earlier String passes.

## Verification

**18,568 targeted checks**, plus the Rails app's **12 tests / 48 assertions**, pass:

- 7,004 new String checkpoint checks across six builds and five fresh-process
  method-dependency probes per build.
- 8,666 previous scalar checkpoint/control/lookup/bounds checks with fresh units.
- 2,898 shared semantic, class dispatch/constants/roots, and Rails regressions.

The six builds are native, continuations disabled (`nopost`), shared specialization
disabled (`generic`), invalid private lookup identity (`mismatch`), per-slot root
registration (`registered`), and dynamic literal metadata (`uncached`). The String
path uses public guards and remains available in the mismatch build.

Coverage includes random bytes and five encodings, callback mutation/re-encoding/
singleton changes, aliases and rebinding, pre-effect snapshots, custom conversion,
subclasses, discarded invalid constructions, arithmetic overflow, escaping result
identity, prefix exceptions/throw, and GC stress/compaction. A weak reference proves
that a String held in the native frame survives a collecting callback. Dependency
probes first establish specialization, then change String methods or Integer `*`
**inside the compiled callback**, and check fallback and exactly one prefix call.
Independent allocation assertions establish three-to-zero temporary Strings for
`live`, and two-to-one for `snapshot`, retaining the original snapshot allocation.
Production HTTP response hashes and authentication/CRUD/escaping/CSRF behavior
remain equivalent to unchanged Ruby. There is no new Rails performance claim.

## Matched CPU and memory measurements

Three fresh-process repetitions rotate unchanged Ruby, `nopost`, and native for
each workload. Every call executes the same no-op callback. Small `live` inputs
are eight bytes each, with 500,000 timed calls; large `live` and `snapshot` inputs
are 8,192 bytes each, with 100,000 calls. Warmup is 2,000 calls. Strings are reused
and their code ranges warmed. CPU affinity is verified as CPU 4, shared with the
host; concurrency is one. No Rails, rendering engine, escaping, database, or HTTP
transport is included.

Median process CPU seconds:

| JIT | Workload | Ruby | `nopost` | Native | Ruby / native |
| --- | --- | ---: | ---: | ---: | ---: |
| YJIT | Small live | 0.1737 | 0.2551 | 0.1243 | 1.40x |
| YJIT | Large live | 1.5230 | 1.4147 | 0.0218 | 69.94x |
| YJIT | Snapshot | 1.2605 | 1.3014 | 0.5784 | 2.18x |
| Off | Small live | 0.1768 | 0.2623 | 0.1243 | 1.42x |
| Off | Large live | 1.5120 | 1.3791 | 0.0246 | 61.35x |
| Off | Snapshot | 1.3104 | 1.3594 | 0.5759 | 2.28x |

The large live ratio reflects eliminating repeated byte construction whose only
consumer needs a length. It is not a general Ruby speedup. Small YJIT native CPU
samples span 0.1208–0.2050 seconds; one exceeds all three Ruby samples. Large live
spans 0.0216–0.0226, and snapshot 0.5778–0.6068. The small-path result is noisier
than the larger savings and should not be presented as a stable application win.

Ruby and `nopost` allocate three objects/call for `live`, versus zero for native;
`snapshot` goes from two to one. All timing samples include 11 instrumentation
objects. Native live removes the temporary output buffers; snapshot retains its
prefix String and buffer. This does not measure every C allocation or allocator
overhead.

| YJIT workload | Post-GC RSS KiB, Ruby / `nopost` / native | Peak RSS KiB, Ruby / `nopost` / native |
| --- | --- | --- |
| Small live | 15,700 / 15,844 / 15,960 | 15,784 / 15,844 / 15,960 |
| Large live | 16,112 / 16,208 / 15,944 | 85,172 / 101,732 / 15,944 |
| Snapshot | 15,872 / 16,096 / 16,248 | 89,140 / 108,160 / 80,344 |

JIT-off post-GC medians are 15,132/15,360/15,488 (small),
15,380/15,544/15,296 (large), and 15,600/15,520/15,788 (snapshot) KiB.
Corresponding peaks are 15,188/15,360/15,488, 84,364/100,792/15,296, and
88,692/107,736/79,724 KiB. Peaks include startup/warmup. Removing temporary bytes
reduces peak pressure in these large synthetic cases; baseline RSS does not show
a consistent saving. The extension grows from 37,704 bytes for `nopost` to 43,416
for native (15.1%).

Evidence: [String verification](results/string-continuation-verify.json),
[scalar checkpoint regressions](results/string-continuation-scalar-regression-verify.json),
[class/Rails regressions](results/string-continuation-regression-verify.json),
[summary](results/string-continuation-summary.json),
[YJIT samples](results/string-continuation-benchmark-yjit.json), and
[JIT-off samples](results/string-continuation-benchmark-off.json).

## Reproduction and next boundary

Use the prepared fixture and pinned image from the previous milestone:
CRuby 4.0.7 revision `229531a6cfbf07e3caef30dbac24a2a3f3fed482`, Prism 1.8.1,
LLVM/Clang 22.1.3, Rails 8.1.2, SQLite 2.9.0, Puma 7.1.0;
image `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
Reports retain source/binary hashes, flags, runtime and affinity. Fresh output
directories preserve historical measured artifacts.

```sh
python3 tools/string_continuations.py build
python3 tools/string_continuations.py verify
python3 tools/continuations.py build --output build/string-continuation/scalar-regression --report-prefix string-continuation-scalar-regression
python3 tools/continuations.py verify --output build/string-continuation/scalar-regression --report-prefix string-continuation-scalar-regression
python3 tools/semantic.py build --output build/string-continuation/regression --report-prefix string-continuation-regression
python3 tools/semantic.py verify --output build/string-continuation/regression --report-prefix string-continuation-regression
python3 tools/string_continuations.py benchmark --jit yjit --cpu 4
python3 tools/string_continuations.py benchmark --jit off --cpu 4
```

The next useful boundary is an effect-aware rendering or serialization consumer
with several queries sharing one snapshot. Removing a snapshot itself requires
proving the original bytes remain available despite aliases and callbacks.
General mutable heap facts and regions followed by more Ruby code remain future
work; their lifetime and output-local commit rules cannot be inferred from these
length-only results.

The subsequent [String materialization milestone](materialized-continuations.md)
returns real output bytes and compares a staged product renderer with pristine
Rails ERB. It preserves the original snapshots and checks allocations against
CPU, latency, RSS, and peak memory.
