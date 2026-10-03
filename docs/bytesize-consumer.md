# Byte length without constructing a String

Implemented October 2, 2026. A final `bytesize` call can now consume a virtual String directly. Tumbler preserves the Ruby source's construction checks but returns a checked byte-length sum without allocating a String or copying output bytes. This extends the [deferred String pass](deferred-string-pass.md), which still materializes one String when the caller needs its contents.

## Source and compilation

```ruby
def staged_bytesize(title_html, text_html)
  header = "<h1>#{title_html}</h1>"
  body = "<p>#{text_html}</p>"
  output = header + body
  output.bytesize
end
```

The method above is compiled as written. The frontend represents an explicit, zero-argument `bytesize` send as its own Ruby-aware IR operation; it does not assume the receiver is a String or that the method returns an Integer. LLVM's generic body evaluates and roots the receiver, performs public Ruby method dispatch, and roots the returned value. Overrides, arbitrary return values, exceptions, visibility, and `method_missing` remain observable there.

This initial virtual String analysis recognizes `bytesize` only as the final expression of a bounded pure region. Its receiver must be a fresh construction. This permits the staged example, aliases of a constructed fragment, a single interpolation such as `"[#{value}]".bytesize`, and `(left + right).bytesize`. A mutable literal can also qualify. Bare parameter and frozen-literal queries stay generic because there is no fresh allocation to eliminate. At this revision, intermediate queries, assigning the query result to a local, branches, and loops compiled conservatively. A subsequent [scalar pass](scalar-and-rack.md) now handles assigned/intermediate lengths, arithmetic, comparisons, and bounded scalar branches. The measurements below remain the earlier revision's results.

The existing limits remain: at most 16 flattened pieces per construction, 64 construction nodes, 64 statements, and 64 atoms before pruning unused raw bindings. Single-expression length consumers need at least one construction; String-returning regions retain the previous minimum of two. `ruby-ir.json` and the manifest now identify each plan's `consumer` as `bytesize` or `string`.

## Proof and fallback

The length path retains all existing exact-class, encoding, code-range, length-overflow, and relevant String `+` guards. It additionally checks that String#bytesize is the public built-in definition. Inputs must be exact Strings with no singleton class, share a nondummy encoding, and have valid or ASCII code ranges. The conservative restrictions reject some valid Ruby inputs and execute the original body instead.

All original construction checkpoints remain, including discarded fragments. Asking only for the length does not make an invalid encoding join, conversion failure, or operator effect disappear. Interpolation's capacity reserve and each construction's checked sum still participate in eligibility. When any guard fails, entry fallback runs before observable effects. Custom conversions consequently retain the earlier fragments' byte snapshots, run once, and can change the method definition subsequently used by the consumer.

After successful guards, the materializer sums the final pieces and returns `LONG2NUM(total)`. Normal results are immediate Integers, with no String, buffer, or descriptor allocation. Larger results use Ruby's Integer boxing rather than truncating. Inputs remain pinned across possible boxing; near-`LONG_MAX` physical Strings and heap Integer length results are not exercised by this measurement. The length path does not introduce a callback or explicit safepoint inside the proven region.

Cold encoding/code-range validation may scan input bytes. The benchmark warms and reuses inputs, so their code ranges are cached during timing. Its nearly constant native times across output sizes demonstrate avoiding output construction under those conditions; they do not establish constant work for new, unvalidated input Strings.

The prototype's compatibility restrictions remain: separate native entry points, no transparent method replacement, refinements, tracing/debugger equivalence, Ractor support, or equivalence of ObjectSpace/finalizer/allocation-failure timing. `length` and `size` are not substituted for `bytesize`; characters and encoded bytes are different quantities.

## Verification

The native suite passes **11,342 differential and boundary checks**. New coverage compares ordinary Ruby with compilation on empty Strings, multibyte text, NULs, long inputs, non-Strings, random bytes in seven encodings, local aliases/rebinding, dead constructions, mutable literals, and conservative control-flow/query boundaries. It exercises singleton/subclass methods, arbitrary receiver dispatch and returns, `method_missing`, errors, global String method replacement, private/protected visibility, and redefinition during conversion. Snapshot-sensitive conversions and GC stress/compaction are included.

Independent allocation assertions check both the staged method's three-to-zero reduction and the flat interpolation's one-to-zero reduction before global method changes disable specialization. All existing String-returning and arithmetic tests still pass.

## Matched measurements

The new source file `experiments/bytesize.rb` supplies the same methods to Ruby and the compiler. Source SHA-256: `8ff506621c39b1537634dfc5c92af039d055575b53a45a334f6bace2e1c4a303`. The harness measures three forms:

- `small` / `medium` / `large`: the staged method above, returning its byte length.
- `flat_*`: one interpolation followed by `bytesize`, an allocation-efficient Ruby control within the measured pure input domain.
- `materialize_*`: the staged construction returned as a String, followed by `bytesize` in the caller. Its native variant uses the existing one-String pass, isolating the additional benefit of eliminating that final output.

Each case has three fresh processes per implementation, alternating order, 1,000 warmups, full GC before timing, and 50,000 measured calls. Separate 1,000-call allocation tracing measures String counts/storage outside timing and RSS measurements. Inputs are reused and already escaped; no template engine, escaping, request, Rails, or database work is included. The checksum is the expected byte length multiplied by the call count. `output_bytes` records the String's would-be size; `result_kind` distinguishes Integer results from materialized Strings.

The environment is CRuby 4.0.7, Prism 1.8.1, Clang/LLVM 22.1.3, x86-64 Linux/musl on an AMD Ryzen 5 5600X. Docker networking is disabled, with a read-only root filesystem, 1 GiB memory limit, and 128-process limit. Image ID: `sha256:5f9fcfbd6bc4e38213b772aaf38e3f1b4265e366254f4f70f98f2c9f5fd4b47c`. Raw [JIT-disabled](results/bytesize-off.json) and [YJIT](results/bytesize-yjit.json) reports contain all 108 samples, versions, flags, inputs, and environment. UTC timestamps are October 3; local time was October 2. The host was not CPU-pinned; small timings vary across samples.

Median elapsed milliseconds for 50,000 calls:

| JIT | Would-be String bytes | Staged Ruby | Native length | Speedup | Native materialized control | Flat Ruby | Native flat length |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Off | 26 | 16.826 | 7.914 | 2.13x | 11.251 | 10.496 | 6.181 |
| Off | 1,168 | 100.528 | 8.038 | 12.51x | 61.420 | 57.184 | 6.167 |
| Off | 73,744 | 3,978.902 | 7.334 | 542.52x | 1,810.514 | 1,783.455 | 6.103 |
| YJIT | 26 | 14.535 | 8.116 | 1.79x | 11.582 | 9.283 | 7.188 |
| YJIT | 1,168 | 106.654 | 8.182 | 13.04x | 58.567 | 57.532 | 6.518 |
| YJIT | 73,744 | 3,976.875 | 8.455 | 470.34x | 1,809.033 | 1,737.964 | 6.572 |

Inputs are 3/7, 128/1,024, and 8,192/65,536 bytes respectively. Removing the final String improves on native materialization by 1.43x, 7.16x, and 213.95x with YJIT. These are construction-only microbenchmarks: the large ratios arise because the optimized method avoids building repeated large outputs whose only consumer asks for their length. They do not describe general Ruby execution or Rails speedups. Native flat length is faster than native staged length, reflecting fewer atoms and original construction checks.

Both JIT configurations record the same storage reductions:

| Would-be String bytes | Staged Ruby String storage/call | Native materialized storage/call | Native length storage/call |
| --- | ---: | ---: | ---: |
| 26 | 160 bytes | 80 bytes | 0 |
| 1,168 | 2,602 bytes | 1,209 bytes | 0 |
| 73,744 | 147,613 bytes | 73,785 bytes | 0 |

Staged Ruby allocates three Strings per call, the flat Ruby and native materialized controls one, and both native length forms zero. Native length records only 15 instrumentation allocations over 50,000 calls and zero collections; staged Ruby records 150,015 objects and 19/19/219 collections. CPU measurements closely follow elapsed time. String storage counts objects and owned buffers, not allocator overhead or every C allocation.

The larger loop also avoids measured process-memory pressure: YJIT staged Ruby's peak RSS median is 87,347,200 bytes versus 16,658,432 for native length. Small-case peaks are essentially alike: 16,482,304 versus 16,506,880. Peaks include startup and warmup and are sampled before allocation tracing. Different process baselines and this narrowly synthetic workload prevent an application RAM claim. The compiler still retains CRuby and its baseline footprint.

## Next boundary

The subsequent [scalar and Rack experiment](scalar-and-rack.md) implements virtual byte lengths through local scalar arithmetic and branches, with explicit value types, method dependencies, overflow checks, and preserved failure checkpoints. Its report contains newer verification and request measurements. Unknown consumers and callbacks still require materialization or entry fallback. More general partial optimization needs snapshot state and a continuation once observable effects have run.

Reproduce:

```sh
python3 tools/native.py verify
python3 tools/native.py compile --source experiments/bytesize.rb --output build/bytesize
python3 tools/native.py bytesize --output build/bytesize
python3 tools/native.py bytesize --output build/bytesize --jit yjit
```
