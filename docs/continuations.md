# A pure suffix after Ruby effects

Implemented on 2026-10-04 after the [shared semantic pipeline](semantic-pipeline.md).
The class compiler can now execute a generic prefix, checkpoint its rooted locals,
and specialize a trailing scalar region. Failure executes only the original
suffix in the same native frame. The callback, IO, or mutation in the prefix is
never restarted by a speculative overflow, exhausted budget, or failed guard.

## The checkpoint

For this unchanged Ruby method:

```ruby
def graph(callback, count)
  seed = callback.call()
  i = 0
  value = seed
  while i < count
    value = step(value)
    i = i + 1
  end
  value
end
```

The callback executes first through the existing Ruby bridge. At the checkpoint,
`seed` holds its actual return value. The compiler copies `seed` and `count` from
rooted local slots into a private scalar kernel. `i` and `value` are assigned
inside the suffix and require no incoming values. The callback object remains
rooted in the generic frame but is not mistaken for a scalar input.

```text
generic prefix: perform effects, update rooted locals
                         |
       guard current scalar inputs/operators/callees
                  /                    \
             valid                    failed
               |                        |
       private unboxed suffix           |
         /              \               |
     success          overflow/budget ---+
        |                               |
 immediate result              generic suffix from checkpoint
```

The unboxed kernel does not modify the checkpoint slots, including on failure
after many local assignments. The generic suffix therefore starts with the
correct pre-suffix locals. Runtime lookup is checked after the callback, on the
actual receiver. A callback that replaces a transitive callee or Integer operator
selects current dynamic behavior. Exceptions or `throw` from the prefix leave
without entering the suffix; exceptions and interruption in fallback retain
the existing native-frame cleanup.

`compiler/continuation.rb` uses definite-assignment analysis to find incoming
local reads. Assignments in both branches dominate later reads; loop-body
assignments alone do not. Missing, heap, boolean, or nil inputs conservatively
fail the current all-Fixnum checkpoint guard. Typed callees may still infer
Integer/boolean/nil signatures within the selected graph, and the final result
may be any of those immediate types. Internal `Qundef` distinguishes failure
from valid `nil` and `false` results.

## Scope and controls

This first continuation is a **terminal pure suffix** of a top-level method
sequence, with at least one computation. It searches at most 32 trailing split
points and admits at most 16 live scalar inputs. Whole-method pure optimizations
take precedence. Existing Integer and typed-call proofs reject heap operations,
unknown sends, incompatible types, and effectful callees. The Integer loop budget
is 1024 checks; typed graphs share 2048 charges across calls and loop checks.

After success, the method returns. There is no subsequent Ruby code that needs
speculative suffix-local assignments published back into the frame. A region
in the middle of a method would need output-local commit and continuation
analysis; that is not implemented. Nor does this reconstruct a CRuby interpreter
frame, move heap values into native shapes, or snapshot mutable String bytes
across callbacks. Existing class frontend, GC, reflection, Fiber/Ractor, and
pinned runtime-adapter restrictions still apply.

Controls are independent:

- `native`: continuations, existing entry specializations, and frame roots.
- `nopost`: `TUMBLER_DISABLE_CONTINUATIONS=1`; entry specializations remain enabled.
- `generic`: all shared primitive specialization disabled.
- `mismatch`: invalid ELF identity disables typed method-graph guards; scalar
  regions using public operator guards still work.
- `registered`: continuations with the earlier per-slot root registration.

The runtime reports attempts, typed/scalar successes, and suffix fallbacks.
Manifests and `semantic-ir.json` record the split, live inputs, guards, and
checkpoint contract. Both speculative success and failure use the prefix's
existing native frame.

## Verification

The milestone passes **17,069 targeted checks**, plus the Rails app's **12 tests /
48 assertions**: 8,666 new continuation/control/boundary checks, 2,898 shared
pipeline and class/Rails regressions, and 5,505 existing inferred-call checks.

Coverage includes callback counts, changed/removed/undefined/private/protected
callees, singleton/subclass overrides, prepends, operator replacement/visibility,
custom definition hooks, and invalid runtime identity. Overflow after speculative
local writes and budget exhaustion start from the checkpoint. Branch and loop
assignments, argument evaluation order, callback return values, nil/false results,
heap alias mutation, prefix exceptions, and `throw` retain their behavior.

A weak external reference confirms that a heap local survives prefix GC and
compaction while rooted only in the native frame. A suspended callback resumes
after another thread changes lookup and collects; the subsequent region observes
the change. GC stress, compaction, cancellation, and both root strategies pass.
Sixteen/17-input controls and 33 earlier callbacks test the analysis bounds and
effect checkpoint. Production HTTP response hashes and authentication/CRUD/
escaping/CSRF behavior match unchanged Ruby, and upstream Rails app tests pass.

## CPU and memory

Three fresh-process repetitions rotate Ruby, `nopost`, and `native`. Each invocation
runs one Ruby callback returning 7, then the loop; the expected result is `7 + count`.
Short samples call a 16-step loop one million times; long samples call a 256-step
loop 250,000 times. Warmup is 2,000 calls. CPU affinity is verified as CPU 4 in
the container, shared with the host. These are single-thread component fixtures,
with no new Rails timing claim.

| JIT | Workload | Ruby CPU seconds | `nopost` CPU seconds | Native CPU seconds | Ruby / native |
| --- | --- | ---: | ---: | ---: | ---: |
| YJIT | Short | 0.1768 | 2.3383 | 0.1963 | 0.90x |
| YJIT | Long | 0.2886 | 8.0722 | 0.0693 | 4.17x |
| Off | Short | 0.6316 | 1.9868 | 0.1892 | 3.34x |
| Off | Long | 2.0111 | 7.7322 | 0.0637 | 31.58x |

These are medians. With YJIT, native short samples span 0.1859–0.1969 seconds,
and long samples span 0.0635–0.0694. The short native fixture uses **11.0% more CPU
than Ruby/YJIT**, despite greatly improving its compiled control. The longer
region amortizes the effect boundary. Rejecting a region merely because Ruby is
faster would not help the `nopost` compiled control; whole-method selection and
larger regions remain separate decisions.

All samples allocate 11 measurement objects, with no per-invocation allocation
improvement. Median post-GC RSS, in Ruby/`nopost`/native order, is
15,648/15,836/15,920 KiB (short YJIT), 15,776/15,860/16,068 (long YJIT),
15,140/15,268/15,344 (short off), and 15,116/15,296/15,132 (long off).
Corresponding peak RSS medians are 15,652/15,836/15,924,
15,780/15,880/16,072, 15,236/15,268/15,384, and 15,208/15,296/15,224 KiB.
There is no demonstrated RAM saving. The extension grows from 47,056 bytes for
`nopost` to 61,544 bytes for native (30.8%).

Evidence: [continuation verification](results/continuation-verify.json),
[class/Rails regressions](results/continuation-regression-verify.json),
[targeted summary](results/continuation-summary.json),
[YJIT controls](results/continuation-benchmark-yjit.json), and
[JIT-off controls](results/continuation-benchmark-off.json).

## Reproduction

Use the same pinned image and prepared Rails fixture as the shared semantic
milestone: CRuby 4.0.7 revision `229531a6cfbf07e3caef30dbac24a2a3f3fed482`,
Prism 1.8.1, LLVM/Clang 22.1.3, Rails 8.1.2, SQLite 2.9.0, and Puma 7.1.0;
image `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
Reports retain runtime, flags, sizes, affinity, and source/artifact hashes.

```sh
python3 tools/continuations.py build
python3 tools/continuations.py verify
python3 tools/semantic.py build --output build/continuation/regression --report-prefix continuation-regression
python3 tools/semantic.py verify --output build/continuation/regression --report-prefix continuation-regression
python3 tools/continuations.py benchmark --jit yjit --cpu 4
python3 tools/continuations.py benchmark --jit off --cpu 4
```

Outputs use `build/continuation/` and preserve the previous measured binaries.
The existing typed-call verification can use `build/continuation/typed-tests` in
the matching container. Next, carry virtual String facts through these boundaries
with explicit snapshot/escape rules, and expand regions around real rendering or
serialization work. The short-path result makes boundary cost a measured constraint.
The subsequent [String continuation milestone](string-continuations.md) implements
length/scalar tails after callbacks while retaining real pre-effect String snapshots.
