# Instances, classes, and live receiver dispatch

The opt-in `--objects` backend compiles a closed set of unchanged Ruby class
definitions into the compiler-owned runtime. Instances have separate identity,
instance variables, inherited lookup, constructors, and lexical receiver capture.
The binary uses the same heap, collector, exceptions, and native activations as
previous experiments. It still cannot run general Ruby or Rails.

## Execution and lookup

Prism and the shared frontend parse the source. Classes are named top-level
classes; a superclass must be a previously defined compiled class. Class bodies
contain instance-method definitions and optional `public`/`private` markers.
Empty classes work. Reopening existing runtime constants is rejected. The host constructs the last class with zero arguments and
uses it as the entry receiver, including its `initialize` effects. Diagnostic
entry method names are class-qualified, such as `ObjectHarness#construct`.

Every compiled send in this mode evaluates its receiver, positional arguments,
and block in source order, then enters receiver-based dispatch. Instances look
up the selector in their class and then its ancestors. Removal reveals ancestor
methods; a private override continues to shadow them. Implicit and explicit-self
calls can use private methods. Calls through a separate receiver require public
visibility. Core operations are reached after instance lookup, so a compiled
method can override a reviewed core selector.

`Class.new` allocates an instance, calls the live inherited `initialize` with its
arguments/block, and returns the instance regardless of the initializer result.
Initializers are private by default. Argument errors happen after argument
expressions have executed. Classes are immediate values with identity; reviewed
class-value operations include equality, `frozen?`, and `to_s`. Freezing a class
is explicitly unsupported.

Method replacement and visibility use the runtime-owned mutation revision.
Replacing a method with a compiled body from an unrelated class or a subclass
raises TypeError before changing the revision, matching the reference's unbound
method installation rule. Bodies from the same class or an ancestor are allowed.
The bounded mutation API requires a declared method slot; defining new selectors
at runtime, method_missing, modules/prepend, and singleton methods remain future
work.

The cached control uses a dense `(class, selector)` table. Entries include
negative lookup results and the mutation revision. Any supported mutation
invalidates their certificates; visibility and arity are checked at invocation.
The uncached control walks the same current tables without allocating this cache.
This is a coarse initial design, not a final per-call-site inline cache.

Native activations compile each instruction body into native control flow. The
older same-placeholder-receiver scalar/String/graph native regions are disabled
for real receivers until their proof system includes receiver/class assumptions.
The initial object milestone also used heap blocks rather than the earlier
borrowed-callee proof. [Receiver-aware borrowing](owned-object-borrow.md) now
provides a separate opt-in proof for current nonretaining bodies and lexical
self; the default remains heap blocks. Neither optimization silently reuses the
old receiver assumption across polymorphic calls.

## Memory and receiver lifetime

An instance stores all compilation-unit ivar slots inline, initialized to Ruby
nil. The class ID occupies a kind-specific field in the existing object header;
the header does not grow. Current shapes are deliberately uniform across classes:
three slots in this fixture mean a 64-byte header plus 24-byte payload, including
for an empty class. Class-specific shapes and field unboxing remain possible
follow-up experiments; no memory improvement over CRuby is claimed here.

The collector traces those slots iteratively, including cycles. Active receivers
are roots. Scoped call roots retain suspended receivers while nested calls or
callbacks change the active receiver, and restore it on both normal and error
returns. Object-mode closures append their lexical receiver to their heap
captures. An escaping closure therefore keeps its instance alive; an unreachable
instance/closure cycle is collected. Legacy closure layouts remain unchanged.
`RT_RECEIVER` is a heap-capable native temporary, rather than an immediate proof
like the older placeholder-self opcode.

Class tables, lookup cache storage, native stack frames, and allocator overhead
are outside managed heap accounting. Process RSS includes their resident costs.

## Verification and measurement

The reproducible harness is `python3 tools/owned_objects.py build`, `verify`, and
`benchmark --repeat 6 --scale 10`. It uses the pinned Docker toolchain, never a host Ruby
installation. Verification compares Ruby with YJIT off/on against four distinct
controls: VM/native activations crossed with uncached/cached lookup, each in
optimized and ASan/UBSan builds.

The object corpus includes inherited/default/block constructors, evaluation
order before failed initialization, uninitialized ivars, distinct instances,
cyclic aliases, frozen writes, escaping lexical-self closures, nested calls,
rescue/ensure, private dispatch, incompatible method installation, repeated live
replacement/removal/visibility changes, and 64 KiB Strings across collecting and
raising callbacks. C probes independently check live callback-time replacement,
negative cache invalidation, precise receiver restoration, and complete cycle
reclamation. Unsupported source forms reject the build explicitly.

The [object verification record](results/owned-objects-2026-10-09-verify.json)
contains **3,902 protocol operations × four controls × two builds = 31,216
comparisons**, checked against both Ruby references. Twenty unsupported-source
probes reject explicitly. The [regression record](results/owned-objects-2026-10-09-regressions.json)
adds **368,814** scalar/container/consumer/closure/streaming comparisons,
**5,800 Rack checks**, and the Rails app's **12 tests / 48 assertions**. The combined
differential count is **400,030**. These Rack/Rails checks exercise the existing
host/reference paths; they do not show the new object executable running Rails.

The optimized static executable is **843,720 bytes**, including debug information.
It contains 51 method bodies, four closure bodies, five classes, and three ivar
slots. There is no CRuby linkage.

## Measured costs

The [complete timing record](results/owned-objects-2026-10-09-benchmark.json)
contains 108 fresh-process samples: three workloads × six controls × six rotating
repetitions, on CPU 4 after 2,000 warmup calls. The longer run scales timed batches
10× beyond the initial smoke run; no builds or verification jobs overlap timing.
The environment is Ruby 4.0.7 / Prism 1.8.1, Clang/LLVM 22.1.3, musl, and the pinned
image `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
The compiler uses LLVM `default<O3>` and static linking for optimized builds.
The same binary serves all four owned controls. Rows show median process CPU
seconds, including method entry and the outer driver/checksum cost.

| Workload | VM uncached | VM cached | Native uncached | Native cached | Ruby, JIT off | Ruby, YJIT |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Monomorphic: 50,000 calls, 512 reads each | 2.779021 | 2.763678 | 1.386249 | 1.376827 | 0.646802 | 0.090851 |
| Polymorphic: 50,000 calls, 256 paired reads each | 2.952377 | 2.899945 | 1.572626 | 1.550931 | 0.611959 | 0.093216 |
| Construction/update/read: 2,500,000 calls | 0.915205 | 0.906265 | 0.669655 | 0.666479 | 0.467411 | 0.267105 |

Native activations reduce cached VM CPU **50.2% / 46.5% / 26.5%**, with
nonoverlapping sample ranges. They remain **15.2× / 16.6× / 2.5× slower than YJIT**
in these bounded workloads, and slower than Ruby with JIT off. These differences
are too large to describe the milestone as a Ruby performance win. Ruby uses a
different outer driver; none of these timings establishes request throughput.

Caching reduces native CPU medians only **0.7% / 1.4% / 0.5%**, with overlapping
ranges in every case. It changes **25.70 million / 25.75 million / 7.50 million**
lookup scans into the same number of hits, yet establishes no stable CPU win.
The five-class, 52-selector cache allocates **4,160 bytes** outside the managed
heap. Native cached versus uncached median peak RSS is **332/324 KiB**, **368/360
KiB**, and **364/352 KiB**. This shallow hierarchy does not justify making a
stronger cache profitability claim.

All owned controls allocate **50,000 / 100,000 / 2,500,000** instances in the timed
batches and collect **67 / 134 / 3,364** times. Peak owned heap is **65,472 bytes**;
a final collection leaves **88 bytes**, the initialized entry instance. Ruby
allocates those instance counts plus twelve bookkeeping objects and collects
**9 / 18 / 450** times. Its median peak RSS is about **15–16 MiB**. A tiny runtime
with a restricted language surface is not a matched application-memory result.

The cache comparison suggests that lookup scanning alone is not the main CPU
problem here. Native activations still execute generic tagged operations and
calls; the older typed regions intentionally do not apply to real receivers.
Guarded receiver/primitive specialization across calls is the next performance
experiment to test. This is an inference from the controls and implementation,
not a profile attributing the entire remaining gap to one operation. Keep native
Rack networking as the next application milestone.

## Compatibility boundary

The [October 11 specialization experiment](owned-specialization.md) now tests
guarded pure method bodies and primitive sends in the real-object backend. It
reduces CPU against its own native control without changing allocation/heap
costs. The October 9 results above remain the historical lookup comparison.

This is a bounded object milestone. Parsing remains Ruby-compatible; the backend
rejects unsupported source constructs rather than claiming all parsed Ruby is
executable. Dynamic class/constant creation or reassignment, reopening classes,
modules, singleton methods, aliases, `super`, protected methods, attribute macros,
setter syntax, keyword/rest arguments, reflection, arbitrary sends, native gems,
and threads are outside this compilation unit. Primitive receiver operations
remain limited to the earlier reviewed runtime subset. Instance ivars are closed
at build time. There is no HTTP listener or Rack/Rails boot in this executable.

The next application milestone is native Rack network I/O and streaming lifetime
through these real objects, with ordinary Ruby as its behavior reference.
