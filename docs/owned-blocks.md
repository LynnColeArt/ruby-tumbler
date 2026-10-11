# Guarded application blocks

This experiment removes heap block environments from proven synchronous calls
between compiled application methods. Ruby source and block syntax stay
unchanged. A method replacement that can retain the block gets a real heap
closure before entry, with shared bindings preserved after its creator returns.
This remains the bounded compiler-owned runtime, not a Rails replacement.

## Implemented proof and representation

The escape pass reviews the callee's source rather than a call profile. It
accepts incoming block use through `yield` and `block_given?`, including lexical
use inside a syntactic builtin Array iterator. That iterator cannot publish its
block. Named `&block` parameters, application block forwarding, other closures
in the callee, and nested closures in the passed block keep the heap path. This
is a conservative escape proof; it does not infer that a method is pure.
Other calls, writes, exceptions and cleanup in an accepted method still execute.

The caller evaluates its receiver and arguments in their original order. At the
call boundary, `RT_CALL_BORROW` checks that current lookup selects the reviewed
body. On success it supplies a frame descriptor and references to rooted caller
bindings. The closure body still executes with ordinary lenient block arity,
its original lexical block, and a real logical activation. The collector traces
these descriptors without inserting them in its managed heap. Descriptor
traversal follows bounded activation chains; ordinary heap graph tracing remains
iterative and handles cycles.

On a lookup mismatch, the caller promotes its captured bindings to heap cells
and constructs a heap closure before dispatch. Later reads and writes in the
creator use those same cells. A binding already shared with an escaping closure
is reused. A subsequent safe call can borrow an already promoted binding.
There is no replay or fallback after execution has begun. Changes to the method
name during an active call affect subsequent calls; the entered body continues
normally. Variable descriptor storage is confined to the call helper, rather
than increasing every ordinary interpreter frame.

Compiler slot, capture, closure and handler limits retain their existing safe
fallback. The pass rolls back both closure definitions and call descriptors if
expansion exceeds a resource bound. General Proc publication, method reflection,
nonlocal block control flow, and arbitrary Ruby remain outside this prototype's
supported subset.

## Verification

The milestone passes **82,710 differential comparisons**: 4,595 protocol
operations across nine modes, in optimized and sanitized builds, against CRuby
with YJIT both off and on. Rebuilt prior corpora add 252,028 comparisons for
**334,738 total**. **1,740 Rack::Lint cases** pass across three controls and two
builds. The Rails baseline passes 12 tests and 48 assertions; no new Rails
performance measurement is claimed.

The expanded streaming fixture covers byte retention, partial writes, producer
and consumer failures, close/ensure, frozen inputs, Array mutation, block arity,
lexical `yield`/`block_given?`, private lookup and argument errors. New cases
replace a synchronous method with a block keeper, collect after the creator
returns, and invoke the retained Proc. They check later creator writes, bindings
shared with a separate escaping closure, restoration before a subsequent borrow,
lookup changes during argument evaluation, and changes during active iteration.

The native probe forces collection and cancellation while an application block
is active, checks that source chunks are released by ensure, verifies retained
bytes, and checks roots/depth after recursive stack overflow. It also invokes a
replacement-retained Proc after collection. A separate resource-budget case
verifies descriptor/closure rollback after expansion fails, followed by a
successful borrowed call in another method. Address, undefined-behavior and leak
sanitizers run with the semantic corpus and native probe.

The Rack adapter now enters a compiled forwarding body whose application block
yields to the Ruby host consumer. Rack::Lint checks String delivery, prefix
failure, exactly-once close, invalid chunks and discarded bodies through that
path. It remains a synchronous local transport, with no network server.

## Measured outcome

Successful `.reuse` calls allocate **11 objects with heap iterator/application
blocks, six with expanded iteration, and two with borrowed application blocks**.
Borrowing removes three captured cells and one closure; the body and chunks
Arrays remain. The output buffer stays real, preserves identity, and retains
only its final bytes/capacity.

The final set's median process CPU seconds are:

| Workload | Calls / chunk size | Heap blocks | Expanded iteration / heap application block | Borrowed application block | Application-block CPU ratio | Ruby/YJIT |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Small success | 400,000 / 64 bytes | 1.750861 | 1.738229 | 1.428641 | 1.22x | 0.258374 |
| Large success | 60,000 / 8,192 bytes | 0.305720 | 0.276810 | 0.222185 | 1.25x | 0.987462 |
| Producer failure after first chunk | 400,000 / 64 bytes | 1.510693 | 1.557958 | 1.220587 | 1.28x | 0.594259 |

The ratio compares the two controls that already expand Array iteration. Across
two sets of 60 rotated samples, borrowing reduces median CPU **18–24%**, with
ratios 1.22–1.31x. Both sets use the same generated executable and timed driver;
the verification harness gained a resource-budget regression between them.
The repeated large-body run includes one slow borrowed sample (0.344185 s),
above its heap-application-block samples (0.266864–0.284224 s). These shared-host
medians establish a component gain, not a precise deployment speedup.
Ruby/YJIT still uses much less CPU for small bodies and producer failure. The
large-body Ruby comparison includes a different outer driver and copying costs;
it is not a compiler-only ratio.

Collections fall about **65%** against the heap-application-block control:
3,124 to 1,101 for small/failure and 759 to 267 for large bodies. Retained heap
is identical (1,615 bytes small/failure; 25,999 large). Peak accounted heap
stays around 65 KiB and increases eight bytes in this control. Final median RSS
is unchanged for small bodies (418 KiB), rises 20 KiB for large bodies, and falls
two KiB on failure. **No meaningful process-RAM saving is demonstrated.**

Selected records: [final verification](results/owned-blocks-2026-10-05-verify.json),
[final measurements](results/owned-blocks-2026-10-05-benchmark.json),
[initial measurements](results/owned-blocks-initial-2026-10-05-benchmark.json).
Rebuilt base, graph, consumption, shape, writer, closure and escape records use
the `owned-blocks-*-2026-10-05-verify.json` prefix in `docs/results/`.
The [Rails baseline record](results/owned-blocks-rails-2026-10-05-verify.json)
records the unchanged application tests.

## Next experiment

The later [receiver-aware borrowing experiment](owned-object-borrow.md) now
extends automatic block-environment borrowing to real object dispatch. It adds
current-body masks, lexical-self capture, and a stricter treatment of overridable
iterators, with independent heap/borrow and primitive-specialization controls.

The subsequent [native activation experiment](owned-activations.md) implements
the instruction-dispatch experiment below and measures block versus method
lowering separately. It gains CPU while increasing executable size and RSS.

Allocations alone no longer explain the small-body CPU gap: the successful
streaming path now creates only the two resource Arrays. Profile interpreter
dispatch and activation setup, then test native yield/block continuations against
this same guarded control. Preserve live dispatch, shared binding promotion,
byte retention and cleanup boundaries before widening objects or network I/O.

## Controls and reproduction

- `heap-closures`: heap application and iterator blocks, native candidates enabled.
- `heap-calls`: frame-expanded Array iteration and heap application blocks.
- `native`: frame-expanded iteration plus guarded application block borrowing.
- Ruby off/YJIT: the same Ruby fixture under a different outer driver.

All native controls use the same executable and C benchmark driver. The new
`heap-calls` control isolates application block borrowing from iterator
expansion. It constructs the heap environment at the call boundary. No type,
ownership or lifetime annotations are required in application source.

```sh
python3 tools/owned_blocks.py build
python3 tools/owned_blocks.py verify --cpu 4
python3 tools/owned_blocks.py benchmark --cpu 4 --repeat 4
```

Measurements use the pinned Ruby 4.0.7 / Prism 1.8.1 / LLVM 22.1.3 image with
Rack 3.2.4, CPU 4 on a shared host, fresh processes, four rotating repetitions,
and 2,000 warmup calls. Full final output hashes, byte counts and checksums must
agree. Warmup contributes to peak RSS and reused destinations retain capacity.
These are in-memory component results, not HTTP throughput or Rails results.
