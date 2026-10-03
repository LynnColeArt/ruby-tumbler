# Derived byte views and whole-loop optimization

Implemented and measured October 3, 2026. Tumbler now compiles a bounded byte-slice/checksum region without creating the intermediate Ruby String. Proving the checksum's maximum value lets LLVM use a narrower accumulator and vectorize the loop. The longer kernel is 3.90–3.96x faster than compilation of the same source with vectorization disabled. Returning a String still requires materialization and did not improve in these measurements.

These are native CRuby extension kernels over reused inputs. They do not establish Rails compatibility, HTTP throughput, or application memory savings.

## The experiment

The input is ordinary Ruby, unchanged between the original and compiled variants:

```ruby
def window_sum(source, offset, count)
  window = source.byteslice(offset, count)
  length = window.bytesize
  index = 0
  total = 0
  while index < length
    total = total + window.getbyte(index)
    index = index + 1
  end
  total
end
```

`compiler/byte_views.rb` recognizes this complete computation rather than optimizing each send independently. It tracks a window's source, normalized start, length, and logical identity. These facts become native scalar locals; there is no heap-allocated view descriptor. Nested slices refer to the same underlying source with composed offsets, while retaining each original bounds checkpoint.

```mermaid
flowchart LR
  A[Unchanged Ruby] --> B[Guard types and method dependencies]
  B --> C[Window facts and whole-loop proof]
  C --> D[Unboxed byte reduction]
  D --> E[Immediate Integer result]
  C --> F[Escaping window]
  F --> G[Owned Ruby String]
  B --> H[Original generic body on guard failure]
```

The frontend adds explicit two-argument `byteslice` and one-argument `getbyte` sends. Their conservative implementations use ordinary public Ruby dispatch, including arbitrary receiver types. Other arities, ranges, splats, blocks, safe navigation, and arbitrary receiver calls remain outside this frontend subset.

Six fixtures exercise length-only queries, checksums, nested views, escaping aliases, escaping copies, and two identical checksum loops. The latter has two logical scans but one derived scan in the compiler plan and generated code. Aliases of one slice materialize once; independently created equal slices retain distinct identities.

## The Fortran lesson that paid off

The key facts are established before lowering:

- Exact String inputs and built-in public `byteslice`, `bytesize`, and `getbyte` methods.
- Immediate Integer offsets/counts and built-in public Integer operators.
- A canonical loop with zero initial index and sum, unit index increment, an exact view-length bound, and no other effects.
- A maximum scan length of 65,536 bytes. Each byte is in 0..255, so every sum prefix is at most 16,711,680, below 2^24.

That final proof permits a **32-bit accumulator**, even though Ruby's immediate Integer and the native return value are wider. Our initial 64-bit accumulator did not produce the same SIMD reduction with this backend. Narrowing it produced four-lane integer reductions in optimized LLVM IR, followed by SSE2 byte unpacking and `paddd` instructions in machine code. No Ruby syntax annotation, architecture-specific intrinsic, `-march=native`, or relaxed arithmetic flag was needed.

This is the useful lesson from numerical compilers: preserve enough meaning to prove dependencies, value ranges, and lifetimes, then present a whole computation to the backend. Merely translating Ruby's individual operations to native calls leaves dispatch, boxing, and intermediate allocation in the hot loop. Fortran is not inherently faster than all hand-written assembly; the transferable advantage is the analysis and transformations available when the compiler knows more about the computation.

A second identical scan over the same logical window reuses the first result. This is bounded common-subexpression elimination, not a runtime cache or a database materialized view. There is no invalidation machinery because a selected region cannot mutate the bytes or execute a callback.

## Behavior and boundaries

All guards, bounds checks, checked arithmetic, and pure scans precede output allocation. A failed assumption enters the original generic body before observable program effects. This avoids restarting a callback or replaying mutations. Unknown calls make the whole view pass ineligible, so slicing before a later mutating callback retains the original snapshot behavior through the generic body.

Negative offsets and indices are normalized, valid slice lengths are clamped, and empty valid slices work. A slice returning nil, negative count, out-of-range `getbyte`, Bignum argument, coercion object, subclass, singleton method, or changed method dependency selects generic execution. Even an unused invalid slice conservatively falls back. Checked scalar `+`, `-`, and `*` preserve intermediate overflow checkpoints rather than silently wrapping.

Scans longer than 65,536 bytes use the generic interruptible loop. The selected bounded scan holds CRuby's VM lock and contains no Ruby call, allocation, or safepoint. This is a bounded prototype strategy; native continuations across safepoints remain future work. Recognition also bounds top-level statements to 64, derived windows to 64, scalar nodes to 128, and arrays to 64. Unrecognized loops keep their original behavior.

Escaping windows receive owned bytes with the source encoding. Output aliases retain identity; separate windows remain independently mutable. Sources and live outputs are pinned through allocation using CRuby GC conventions, and input pointers are acquired after allocations that could trigger collection. Verification includes GC stress, compaction, encoding validity, coercion order, mutations, visibility changes, and both scan-bound edges.

A control exposed an encoding bug during development: `rb_str_subseq` inherits metadata suited to character substrings, but a byte slice can split a UTF-8 code point. Clearing the control's code-range metadata makes validity derive from the resulting bytes. The owned-copy implementation likewise starts with unknown validity. This fix is covered by byte-cut encoding cases.

This pass uses public CRuby C APIs and does not require the earlier call-fusion experiment's private ELF method adapter. It still shares the prototype's existing limits: separate native entry points, isolated source units, no tracing/refinement/Ractor equivalence, differing reflection/backtraces, and no finalizer timing or ObjectSpace allocation equivalence. Allocation failure and GC scheduling can occur at different points after eliminating objects. There is no general Ruby compatibility claim.

## Controls and measurement

Four compilations of the identical source isolate the changes:

| Variant | Difference |
| --- | --- |
| `generic` | `TUMBLER_DISABLE_BYTE_VIEWS=1`: retain conservative dispatch and materialization. |
| `scalar` | Derived views active; `TUMBLER_DISABLE_VIEW_VECTORIZE=1` disables loop vectorization and interleaving. Other optimization remains active. |
| `materialized` | `TUMBLER_MATERIALIZE_BYTE_VIEWS=1` forces each window to become a String using CRuby's substring storage policy. SIMD remains active. |
| `native` | Derived views and SIMD active; only escaping windows materialize. |

The forced-materialization control allocates **after pure computation**, before return. It isolates allocation/storage costs but does not recreate the original eager allocation timing. Both materialization policies pass differential checks; they are experimental switches, not user language features.

The `ruby` baseline executes the original source. The `manual` Ruby control replaces the loop with `source.byteslice(offset, count).sum(0)`, multiplying once for the repeated scan. That control is equivalent only in the measured pure input domain; it demonstrates what an existing Ruby C implementation can already do. Original/native operations use `Method#call`, while the manual control uses a Proc, leaving a small call-interface difference.

The main matrix has eight scenarios, six implementations, six fresh-process repetitions, and rotating order: **288 samples per JIT setting**. Each implementation occupies each order position once. All checksums agree. Inputs are reused, warmed, mutable ASCII-8BIT strings containing repeating bytes 0..255. The harness does not create fresh input wrappers inside each operation.

Many wide native cases in the main matrix take only 1–3 ms, so a longer focused matrix measures 16,384 invocations of a 65,536-byte scan: 1 GiB of physical byte reads for the compiled kernel. It has two cases, four implementations, and four rotating repetitions: **32 samples per JIT setting**. Each sample warms 100 calls. Timing excludes Docker startup, compilation, JSON output, and allocation tracing.

The harness records wall/CPU time, GC time/count, object allocations, separately traced String storage, RSS before/after, peak RSS, and RSS after collection. String profiling uses 1,000 calls with GC disabled, outside timing/RSS. Storage includes String objects and their owned buffers, not every C allocation or allocator overhead. The measured interval includes a fixed 15 instrumentation objects; allocation-free kernels report exactly 15 rather than zero for that entire interval.

## Results

The main YJIT matrix below reports medians in milliseconds for each scenario's complete measured call batch. Counts differ between rows; compare within a row. All variants use the same input, runtime flags, and call count.

| Scenario / calls | Original Ruby | Generic | Scalar views | Forced materialization | Native views | Manual Ruby |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Length, 32 bytes / 500,000 | 67.100 | 275.087 | 56.056 | 91.557 | 55.839 | 61.916 |
| Checksum, 32 bytes / 100,000 | 22.238 | 285.656 | 17.306 | 23.343 | 16.526 | 20.171 |
| Checksum, 1,024 bytes / 8,192 | 26.862 | 561.963 | 4.659 | 10.593 | 3.027 | 15.192 |
| Repeated checksum, 1,024 bytes / 8,192 | 43.436 | 1,117.042 | 4.569 | 10.698 | 3.478 | 15.296 |
| Escape, 32 bytes / 100,000 | 15.606 | 54.982 | 16.788 | 17.763 | 17.387 | 13.526 |
| Escape, 65,536 bytes / 8,192 | 275.418 | 290.718 | 293.384 | 280.331 | 296.372 | 275.646 |

A length query over an 8 MiB backing source has almost the same native timing as the small-source query; it doesn't copy or scan that source. The small checksum is only 1.35x faster than the original Ruby with YJIT. Escape cases do not show a CPU win; the 64 KiB escaping case is about 8% slower than original Ruby with YJIT.

The longer checksum measurements isolate SIMD more convincingly:

| 16,384 calls, 65,536-byte window | Scalar views | Forced materialization | Native views | Manual Ruby |
| --- | ---: | ---: | ---: | ---: |
| One checksum, JIT off | 246.832 ms | 624.544 ms | 63.266 ms | 1,301.126 ms |
| One checksum, YJIT | 257.021 ms | 626.553 ms | 64.943 ms | 1,275.902 ms |
| Repeated checksum, JIT off | 258.244 ms | 614.400 ms | 123.041 ms | 1,292.620 ms |
| Repeated checksum, YJIT | 256.966 ms | 628.207 ms | 124.735 ms | 1,264.817 ms |

The single-checksum SIMD gain over scalar compilation is 3.90x without JIT and 3.96x with YJIT. Native versus the hand-written `String#sum` control is about 19.6x with YJIT in this long case. These differences apply to this reduction and its reused-input harness, not general Ruby execution. The enormous difference versus a conservatively dispatched loop primarily shows the cost of leaving every Ruby operation inside that loop.

Length/checksum/repeated-checksum methods allocate **no Ruby objects within the selected kernel**. Their 1,000-call profiles create zero Strings, versus 1,000 in Ruby/generic/forced/manual controls. Escaping methods all create one String per call. For 64 KiB outputs, all profiles record 65,577,000 bytes of String storage across 1,000 calls; derived views cannot eliminate an externally required output.

### Code placement diagnostic

Despite sharing one scan, the repeated-checksum kernel initially ran nearly twice as slowly as the single-checksum kernel. Disassembly showed matching inner SIMD instructions. Re-emitting the **same optimized LLVM IR** with only `-falign-loops=32` changed code placement and reversed the pattern:

| YJIT, same 16,384-call workloads | Default backend | Alignment-flag backend |
| --- | ---: | ---: |
| Single checksum | 63.074 ms | 123.771 ms |
| Repeated checksum, one physical scan | 123.501 ms | 64.209 ms |

This separate diagnostic has 16 fresh-process samples, four repetitions, balanced alternating positions. The optimized IR SHA-256 is identical. The scan starts move from `0x3f0f`/`0x4a33` to `0x402f`/`0x4b93`; the flag adds padding elsewhere and **does not actually align these two inner scan starts to 32 bytes**. Their positions within larger instruction boundaries change. The experiment implicates backend layout but does not isolate an instruction-cache, decoder, or branch mechanism. It is not evidence that requesting loop alignment universally helps. The default compiler flags remain unchanged. Backend tuning needs disassembly and measurements across layouts/targets, not just a favorable IR instruction count.

### Retention experiment

Fresh processes return a 64 KiB slice from an 8 MiB source, leave its creating frame, then collect and compact. Eighteen samples compare Ruby, forced materialization, and owned native output, with both mutable and frozen sources.

**All three already copy in this tested CRuby case.** Each output uses 65,577 bytes of object storage; the retained heap-storage delta is 65,649 bytes, and the original source object is unreachable. The delta includes internal backing owners through `ObjectSpace.memsize_of_all`; it is not RSS. Consequently this experiment establishes no additional retention benefit over CRuby. A separate tiny-copy check confirms that native output also releases its 8 MiB source.

Forcing every escape to own bytes is a simple boundary policy, but may lose useful sharing for other sizes/patterns. Future memory work should measure actual copy/sharing behavior and retained backing storage before selecting a policy. Nonescaping allocation elimination is the established benefit here.

## Verification and evidence

- **13,450** existing native differential/boundary checks passed after the frontend/runtime additions.
- **7,636** new checks cover values, errors, aliases, mutation/coercion order, lookup changes, encoding, GC/compaction, analysis limits, allocation behavior, and SIMD presence.
- **1,812** additional cases verify the scalar/materialized/generic controls, including maximum unsigned sum.
- **604** cases verify the alternate backend artifact. Total checked in this milestone: **23,502**. Earlier Rack/call-fusion suites were not rerun for these standalone fixtures.

Selected raw evidence:

- [Main matrix, JIT off](results/views-off.json), [YJIT](results/views-yjit.json).
- [Long kernels, JIT off](results/view-kernels-off.json), [YJIT](results/view-kernels-yjit.json).
- [Layout diagnostic](results/view-layout-yjit.json), [IR hash and disassembly excerpts](results/view-backend-evidence.json).
- [Retention](results/view-retention.json), [verification](results/byte-view-verification.json). Every verification check is retained; long descriptions are abbreviated with the full description's SHA-256.

Environment: AMD Ryzen 5 5600X, x86-64 Linux 7.0.0-34-generic, no CPU pinning. CRuby 4.0.7 `(2026-09-15 revision 229531a6cf) +PRISM [x86_64-linux-musl]`, Prism 1.8.1, Clang/LLVM 22.1.3. Image `sha256:5f9fcfbd6bc4e38213b772aaf38e3f1b4265e366254f4f70f98f2c9f5fd4b47c`. Source SHA-256 `713c741d7324c7c83b150e8e6942bb14e5846338086c43f30a1c2c700098a21c`. Containers use concurrency one, no network, read-only root, 128 MiB temporary directory, 1 GiB memory limit, and 128-process limit. Samples record exact flags and build manifests.

## Reproduce

Build the existing native development image first. All commands use container toolchains; no host Ruby/LLVM installation is needed.

```sh
python3 tools/native.py views-verify --output build/view-tests
python3 tools/native.py views --output build/view-comparison
python3 tools/native.py views --output build/view-comparison --jit yjit
python3 tools/native.py view-kernels --output build/view-comparison
python3 tools/native.py view-kernels --output build/view-comparison --jit yjit
python3 tools/native.py view-retention --output build/view-comparison
python3 tools/native.py view-layout --output build/view-comparison --jit yjit
```

`views` and `view-kernels` automatically build all four comparison artifacts. `view-retention` uses that matrix. `view-layout` reuses the native optimized IR, building the native artifact if absent. To verify its alternate artifact directly, run `tests/views/mode-probe.rb` with its directory and `aligned` inside the matching container.

Next useful boundaries are common parser/serializer loops, explicit effects and safepoint continuations, and a measured sharing/copying policy for escapes. Whole-region proof and representation choice now have concrete CPU/allocation evidence; a representative application path must determine their eventual value to Rails.

## References

[Ruby String byte operations](https://docs.ruby-lang.org/en/4.0/String.html) define the slice/getbyte behavior that the guards and fallback retain. [LLVM's vectorizer documentation](https://llvm.org/docs/Vectorizers.html) describes reductions and the dependence/range information needed to generate vector loops. [MLIR bufferization](https://mlir.llvm.org/docs/Bufferization/) is a useful reference for keeping alias and lifetime facts explicit before selecting a storage representation; Tumbler does not use MLIR in this prototype.
