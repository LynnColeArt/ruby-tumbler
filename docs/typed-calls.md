# Inferred signatures and unboxed calls

Implemented and measured October 3, 2026. Tumbler now propagates primitive type facts through a bounded same-receiver call graph and emits specialized native callees. Integer, boolean, and nil results stay unboxed between methods. LLVM can inline the specialized bodies across those boundaries.

The main result is that the loop fixture performs close to its manually flattened native control. In the longer matched comparison, allowing callee inlining improves elapsed time by about **1.43–1.44x** over keeping the same specialized callees separate. Tiny callers remain slower than original Ruby with YJIT. All tested primitive kernels already allocate no heap objects in Ruby, so this experiment establishes CPU specialization, not an allocation reduction.

The artifact remains a native CRuby extension, with the existing experimental method-identity adapter. There is no Rails, standalone application, or general Ruby compatibility claim.

## Source and inferred signatures

The compiler accepts the original source without annotations or rewriting:

```ruby
def typed_negative(value)
  value < 0
end

def typed_choose(flag, value)
  if flag
    0 - value
  else
    value + 1
  end
end

def typed_branch(value)
  typed_choose(typed_negative(value), value)
end
```

The root candidate accepts an immediate Integer. Analysis infers that `typed_negative(Integer)` returns boolean, then specializes `typed_choose(boolean, Integer)` to return Integer. The caller receives the final result without an intermediate Ruby dispatch or tag conversion.

A separate fixture calls an identity helper with an Integer, a comparison result, and nil. That helper receives three native variants, each with its own inferred parameter/result signature. Repeated uses of one signature share a variant within a root's graph. Signatures remain separate between different root graphs; global sharing is future work.

`compiler/typed_calls.rb` reuses the integer pass's local-type, branch, truthiness, loop, and checked-arithmetic analysis. The integer pass now accepts explicit candidate parameter types and exposes its result type and local setup. Existing ordinary integer compilation retains its former interface.

This is **guarded specialization**, not unrestricted whole-program type inference. Root arguments currently use an all-immediate-Integer candidate. Boolean and nil parameter signatures arise from facts inside that region. Unknown input types enter generic execution. Union return types, recursive call graphs, arbitrary heap shapes, strings, callbacks, and unknown callees are not covered by this pass.

## Native interface and failure protocol

A specialized function receives arrays of unboxed `i64` arguments, an unboxed result slot, and a pointer to a shared work budget. Its return status indicates success or failure independently of the result payload. A false boolean or nil payload therefore cannot be mistaken for failure. Arguments are evaluated and captured left-to-right before a call; a later local assignment cannot change an earlier argument value.

```mermaid
flowchart LR
  A[Root Ruby entry] --> B[Input, operator, and method guards]
  B --> C[Typed caller]
  C --> D[Specialized native callee]
  D --> E[Unboxed result]
  E --> C
  C --> F[Tag once at root return]
  B --> G[Original generic body]
  D --> H[Propagate failure to root]
  H --> G
```

The interface initially uses stack slots. LLVM's normal optimization can eliminate them and inline the callee. The specialized bodies themselves contain neither Ruby dispatch nor calls to the Ruby value-tagging helper. The root converts a successful result to a Ruby immediate value exactly once. For small integers this conversion never required a heap allocation in the first place.

Checked arithmetic preserves both signed overflow and CRuby's immediate-Integer range. An overflowing intermediate result propagates failure, even if the caller discards it. A single budget of 2,048 work units, charged for both loop-condition checks and calls, covers the entire selected graph. Nested callees cannot each obtain a fresh budget, and acyclic graphs with high call fanout cannot bypass the bound merely by having no loops. Charging remains conservative when LLVM later eliminates a call. Budget exhaustion returns to the original generic body, whose loops remain interruptible.

Restart is allowed because selected bodies contain only primitive local computation: no Ruby calls, allocation, safepoints, externally visible writes, or observable callbacks. All method/operator/input guards precede this work. Unknown effects cause the pass to reject the whole graph. The generic body retains dynamic dispatch, argument evaluation, coercion, exceptions, and later method changes.

The analysis bounds each root to 16 callee variants, 32 static call sites across analyzed variants, eight active method frames including the root, and 512 analyzed expression nodes. A loop can execute its call site repeatedly within the shared budget. The tests cover both sides of all four structural limits. A native ABI probe verifies an expanded call tree with 21,844 calls: that exact budget succeeds, one unit less fails, and the ordinary 2,048-unit budget also fails before completing the tree.

## Dynamic method dependencies

The root requires the original module receiver, public built-in Integer operators used anywhere in the selected graph, and unchanged lookup identities for every transitive callee. A replacement, removal, undefinition, prepend, unknown receiver, or incompatible runtime adapter selects generic execution. Implicit/self calls retain Ruby's private/protected access. Visibility changes to explicit arithmetic operators must still be respected.

This reuses `runtime/method_lookup.c` from the [call-fusion experiment](call-fusion.md). The adapter resolves an unexported CRuby function only after verifying an exported anchor, executable segment, and loaded ELF build ID. Captured VM method entries remain rooted. A custom installation hook disables capture; a runtime mismatch leaves the direct-call path unavailable. A supported embedded-runtime integration remains necessary before this can become a portable compiler interface.

Type knowledge alone does not establish a method's meaning. An Integer `+` can be replaced, and a callee with the same name can acquire different behavior. Signatures and dependency guards work together. Profile observations are not proofs.

The existing prototype boundaries also apply: isolated source units and separate native entry points; differing reflection/backtraces; no refinements, TracePoint equivalence, Ractors, finalizer/GC scheduling equivalence, or transparent application method replacement. Generic recursion uses C frames, with no claim of identical stack-exhaustion timing. No Ruby ownership annotations or new source syntax were introduced.

## Controls and workload

`experiments/typed_calls.rb` includes:

- A two-call arithmetic chain.
- A boolean-returning helper feeding a conditional helper.
- A bounded recurrence whose state advances by 17 and subtracts 256 above 255. The caller loops and calls a helper on each iteration.
- A polymorphic identity fixture for signature verification.
- Hand-flattened chain/branch/loop controls, equivalent only in the tested plain-Integer/built-in-method domain.

The main comparison measures six implementations of four cases:

| Implementation | Meaning |
| --- | --- |
| `ruby` | Original helper/caller source executed by CRuby. |
| `generic` | Identical source with only `TUMBLER_DISABLE_TYPED_CALLS=1`; existing local integer optimizations remain active in callees. |
| `noinline` | Specialized typed calls with `TUMBLER_TYPED_NOINLINE=1` on callee variants. Other optimization remains active; root inlining is not prohibited. |
| `native` | Typed calls with ordinary LLVM optimization and inlining. |
| `flat_ruby` | Manually flattened algorithm in Ruby. |
| `flat_native` | Compilation of that flattened algorithm, using the existing local integer pass. |

Private callee variants have internal LLVM linkage so unused out-of-line copies can disappear after inlining. Root functions retain hidden linkage to satisfy the runtime bridge. The final optimized artifact has four root definitions and **zero calls to specialized callee variants (one root call remains)**; the noinline artifact retains ten typed definitions and 15 typed-call instructions. Whole-program optimization may still eliminate a constant-result helper even with inlining prohibited.

Each main case has six fresh-process repetitions with rotating order, placing every implementation in each order position once: **144 samples per JIT setting**. Chain/branch cases measure 1,000,000 calls; small/medium folds measure 20,000/4,000 calls with 32/512 iterations respectively. Each sample warms 1,000 calls. Input integers and argument arrays are reused; there are no requests, input conversion, or fresh wrappers inside an operation. All controls use `Method#call`.

The shortest native folds take only 2–4 ms, so a focused comparison measures **200,000 calls with 512 iterations each**, over 102.4 million recurrence steps per sample. Six rotating repetitions compare noinline/native/flat-native: **18 samples per JIT setting**, with each implementation occupying each position twice. It isolates the compiled call boundary; original/generic Ruby timings are not extrapolated to this larger batch.

Metrics include elapsed/CPU time, GC time/count, object allocations, RSS before/after, peak RSS, and RSS after collection. Artifact sizes, manifests, source checksums, runtime/JIT settings, and machine/container configuration are recorded. Docker startup, compilation, warmup, report output, and post-workload collection are outside timing. The timed interval contains 15 fixed instrumentation objects.

## Results

YJIT main-matrix medians are elapsed milliseconds for each row's complete call batch. Compare implementations within a row; call counts differ between rows.

| Scenario / calls | Original Ruby | Generic native | Typed noinline | Typed native | Flat Ruby | Flat native |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Chain / 1,000,000 | 76.370 | 520.370 | 108.453 | 104.471 | 69.315 | 102.670 |
| Branch / 1,000,000 | 73.644 | 645.163 | 113.179 | 112.672 | 68.336 | 101.647 |
| Fold, 32 iterations / 20,000 | 4.982 | 76.436 | 4.262 | 3.581 | 3.347 | 3.443 |
| Fold, 512 iterations / 4,000 | 9.271 | 208.199 | 3.525 | 2.675 | 4.302 | 2.682 |

The medium fold is about **3.47x faster than original Ruby with YJIT** in this main matrix. The much larger difference from generic native compilation primarily reflects the conservative caller's per-operation dispatch/root overhead. Generic callees still have local integer fast paths; this is not a comparison against wholly interpreted callees.

The tiny chain and branch are about **37% and 53% slower than Ruby with YJIT**, respectively. The native entry and graph dependency checks outweigh the saved calls in these cases. The short fold is faster than the unchanged Ruby caller but slightly slower than manually flattened Ruby with YJIT. The transformation's usefulness depends on how much work lies inside the guarded boundary.

The longer native-only comparison is more suitable for assessing inlining:

| 200,000 calls, 512 iterations | Typed noinline | Typed native | Flat native | Noinline / native |
| --- | ---: | ---: | ---: | ---: |
| JIT off | 140.227 ms | 97.176 ms | 99.360 ms | 1.44x |
| YJIT | 142.797 ms | 100.025 ms | 98.120 ms | 1.43x |

Typed native is close to the flattened native control in both settings. Small differences do not establish that typed calls outperform flattening. The result demonstrates that specialization can expose essentially the same computation to LLVM while keeping the Ruby method boundaries in source.

### Allocation and code-size costs

Every timing sample in every implementation records exactly the 15 instrumentation objects: **zero objects allocated inside these primitive kernels**. Original Ruby's small integers, booleans, and nil were already immediate values. Avoiding intermediate tagging is a CPU optimization here; it is not removal of boxed heap objects or a garbage-collector replacement.

The final extension sizes are 30,152 bytes for generic, 37,176 for typed native, and 38,096 for noinline. Typed native adds 7,024 bytes, about **23.3%** in this small compilation unit. Internal linkage allows unused inlined helper copies to disappear, but root bodies and specializations still consume code. These are on-disk extension sizes, not loaded application RSS or the size of a complete executable. The native variants also require persistent method-identity metadata that the generic artifact in this particular unit does not use.

The recorded process-memory snapshots do not establish an application RAM reduction. Code size, cache behavior, and dependency-check overhead need budgets alongside runtime gains. Shared variants across roots, removal of unreachable root copies, and selecting specialization by estimated benefit are future experiments.

## Verification and evidence

- **5,505** new differential/boundary assertions: ordinary and exceptional values, arbitrary-precision fallback, booleans/nil/zero truthiness, argument snapshots, calls inside branches, signature reuse, zero-argument calls, transitive dependencies, method installation/replacement/visibility/prepend/missing behavior, effects followed by later lookup changes, GC stress/compaction, shared work budgets, call fanout, cancellation, and all analysis limits.
- **1,026** additional cases verify the final native/noinline/generic benchmark artifacts, 342 per mode.
- **13,450** existing native checks and **2,716** existing call-fusion checks passed after the integer-analysis refactor and integration. Later changes internalized private typed helpers, charged calls against their shared work budget, and expanded their targeted verification; the earlier regression results remain applicable. Byte-view and Rack suites were not rerun.

Total checked in this milestone: **22,697**. This is targeted evidence, not a general Ruby conformance suite.

Selected raw evidence: [verification](results/typed-call-verification.json), [main matrix without JIT](results/typed-off.json), [main YJIT matrix](results/typed-yjit.json), [long kernels without JIT](results/typed-kernels-off.json), [long kernels with YJIT](results/typed-kernels-yjit.json), and [backend/control evidence](results/typed-backend-evidence.json).

Environment: AMD Ryzen 5 5600X, x86-64 Linux 7.0.0-34-generic, no CPU pinning. CRuby 4.0.7 `(2026-09-15 revision 229531a6cf) +PRISM [x86_64-linux-musl]`, Prism 1.8.1, Clang/LLVM 22.1.3. Native image `sha256:5f9fcfbd6bc4e38213b772aaf38e3f1b4265e366254f4f70f98f2c9f5fd4b47c`. Source SHA-256 `35280e600c85cc3949b0817294b3ba2925cb8d9c66095091e895f56bc1db626a`. Containers have no network, read-only root, a 128 MiB temporary directory, 1 GiB memory limit, and 128-process limit. Workload concurrency is one. Each sample records actual configuration and manifests.

## Reproduce

Build the existing native development image first. These commands use its Ruby/LLVM toolchain without installing host packages:

```sh
python3 tools/native.py typed-verify --output build/typed-tests
python3 tools/native.py typed --output build/typed-comparison
python3 tools/native.py typed --output build/typed-comparison --jit yjit
python3 tools/native.py typed-kernels --output build/typed-comparison
python3 tools/native.py typed-kernels --output build/typed-comparison --jit yjit
```

Both benchmark actions automatically build native/noinline/generic artifacts. Run `tests/typed/mode-probe.rb` with each artifact directory and mode name in the matching container to reproduce control verification. Local results go to ignored `benchmarks/results/`; selected evidence is committed under `docs/results/`.

The next useful extension is a shared type/effect summary interface across the existing passes, followed by applying specialized calls to a representative parser/serializer path. General union/shape inference, typed heap representations, safepoint continuations, and a supported method adapter remain separate work.

## Rust connection

[Rust's monomorphization](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html) provides the relevant technique: concrete call signatures expose function bodies and representations to native optimization. Tumbler adds runtime guards because Ruby's types and methods can change. The experiment adopts that optimization opportunity without requiring Ruby programmers to declare types or ownership rules.
