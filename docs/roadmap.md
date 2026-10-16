# Experiments and decision gates

Each stage must produce a concrete result before the next architectural commitment. No dates or performance promises have been assigned.

The [compiled Rails class-path milestone](rails-class-path.md) now exercises nine
controller bodies and one tag-construction method through an unchanged app's
production Puma server. It establishes a useful native compatibility boundary,
guarded allocation removal, and matched-load controls. Conservative bridge costs
still prevent an end-to-end performance/memory win. Packaging, a Tumbler embedded
server, and full stage-4 compatibility remain open.

Initial stage 1 experiment implemented: a Ruby/Prism frontend, structured Ruby-aware IR, LLVM lowering, and a native CRuby extension with differential verification. See [the experiment report](native-experiment.md). The initial conservative bridge was slower than CRuby. A subsequent proven integer variant avoids rooting and repeated dispatch checks, allowing LLVM to vectorize the bounded arithmetic loop. Native entry overhead, general heap paths, transparent replacement, and full compatibility remain open.

Runtime performance and memory reduction take priority over compilation throughput. Spend build time on proof, specialization, liveness, and optimization when they improve the resulting executable.

Ruby syntax/parsing compatibility is the fixed architectural interface. Every
implementation subsystem is open to redesign, including the runtime, object
model, collector, dispatch, calling conventions, compiler backend, and server.
Current CRuby integration and LLVM lowering are experimental choices. Evaluate
replacement mechanisms with bounded CPU/memory comparisons and the existing
Ruby/Rails behavior corpus; see [redesign freedom](architecture.md#fixed-interface-and-redesign-freedom).

The [compiler-owned execution branch](owned-runtime.md) now produces a static
Linux executable from an unchanged bounded Ruby fixture. Native scalar/String
regions and generic bytecode share values, collection, and mutation versions;
direct tagged returns preserve heap identity without conversion. It passes
7,824 differential comparisons plus sanitizer, invalidation, and root-lifetime
contracts. This establishes a runtime seam, not full Ruby/Rails compatibility.
The [container milestone](owned-graphs.md) now verifies child tracing, cyclic
graphs, retained response values, and native response construction with callbacks
in generic callers. A Ruby host adapter checks native response data through Rack
Lint. Initial inline cells remove allocator calls but remain opt-in pending a
consistent CPU/memory benefit. The [consumer milestone](owned-consumption.md)
now verifies retained chunk lifetimes and partial byte accounting, with native
loop execution and derived-view fusion for pure terminal scalar compositions.
It removes five per-call response objects in its fused fixtures and passes
61,054 differential comparisons including existing regressions. Its large CPU
gain comes from avoiding byte construction; no byte delivery or Rails execution
is measured. The [output-writer milestone](owned-writer.md) now requires actual
bytes in fresh, reused, and growing destinations, preserves aliased producer
snapshots, and verifies partial writes, cancellation, and retained capacity.
Against native materialization, fused reused output uses 7.34–8.84x less CPU and
eliminates five temporary objects per call; fresh output improves 1.58–1.60x.
Growing output lowers peak owned heap about 48% but retains identical final
output storage. The extended branch passes 130,284 differential comparisons.
The [closure/unwind milestone](owned-closures.md) now supports escaping/nested
lambdas with shared binding cells and reviewed rescue/else/ensure across native
writes. Only captured locals are boxed, and closure cycles are reclaimed.
Fused writer regions within closures use 3.02–5.81x less CPU than native
materialization and reduce eight allocations to three per call. Large output
reduces peak accounted heap about 12%, with no consistent RSS reduction.
The extended branch passes 180,236 differential comparisons. The subsequent
[local escape-analysis experiment](owned-escape.md) now proves direct-only
lambdas, keeps shared rebinding and logical exception/call boundaries, and removes
their remaining three allocations. Against the same native writer with heap
closures, ordinary writer cases use 1.47–3.26x less CPU; captured-limit rebinding
improves 4.00x. Peak accounted heap falls 52–96%, with identical retained output
storage and only 10–40 KiB lower process RSS in these component fixtures.
The extended branch passes 252,028 differential comparisons, including
strengthened escape/closure regressions. The [streaming body milestone](owned-stream.md)
now compiles positional block delivery, lexical yield and forwarding, Array
iteration, and close/ensure. Frame expansion removes five iterator objects per
request in its retained writer fixture, while escaping/application-method blocks
keep heap environments. Allocations fall from 11 to 6 per call; the large-body
case uses 1.44x less CPU, while small CPU is flat and the failed case uses 3.2%
more. Peak heap/RSS do not materially improve, and Ruby/YJIT remains much faster
on the small and failed fixtures. It passes 318,860 differential comparisons, 1,160 Rack
lint cases through a synchronous Ruby host adapter, native cancellation/root
probes, 437 shared frontend checks, and the Rails regression suite.
The subsequent [application-block experiment](owned-blocks.md) now proves
synchronous callee use, checks live body lookup at the call boundary, and borrows
rooted caller bindings. Replacements that can retain the block get a heap closure
and shared cells before entry. Allocations fall from six to two per streaming
writer call. Compared with optimized Array iteration and heap application blocks,
all three measured workloads use 18–24% less CPU across two rotated sets, with
no meaningful peak heap/RSS saving. The extended branch passes 334,738 differential comparisons, 1,740 Rack
lint cases through a compiled application block, native retention/cancellation
and resource-budget probes, and the Rails regression suite.
The [native activation experiment](owned-activations.md) now specializes shared
VM instruction bodies into native control flow with rooted frames and the same
unwinding and per-instruction checks. Native blocks alone improve little;
lowering surrounding methods reduces component CPU 14–17%, with unchanged
allocations/collections, 54–66 KiB more peak RSS, and 67% more executable text
against an identical-source prior build. It passes 358,618 differential
comparisons, 2,900 Rack lint cases, native root/unwind probes and the Rails
baseline.
The [root checkpoint experiment](owned-registers.md) now places temporary values
in native variables and preserves addressable shared bindings. Exceptional-edge
liveness lets a controlled overlap probe reclaim a dead 64 KiB String before
return, reducing peak owned heap 39.5%. Streaming success CPU remains tied with
native slots, the failure CPU median is about 1.5% higher, RSS does not meaningfully improve,
and executable text grows 0.2%. It stays opt-in after 481,488 differential
comparisons, 5,800 streaming Rack checks, native GC/unwind probes and the Rails
baseline. The [cheaper checkpoint experiment](owned-checkpoints.md) now omits
proven immediates, colors root storage and reuses unchanged copies. It reduces
generated checkpoint copies and shrinks executable text 1.24%; CPU medians
change −0.6%/−2.3%/+0.9% with overlapping ranges, while managed heap usage is
unchanged. Peak RSS is 4–8 KiB lower in this component. It remains opt-in after
491,388 comparisons, 5,800 Rack checks, GC/sanitizer probes and the Rails baseline.
The [binding lifetime experiment](owned-bindings.md) now selects addressable
bindings through live masks, preserving callback writes and escaping-cell tracing.
A captured-String overlap probe saves 39.5% owned heap, but streaming CPU ranges
overlap, peak RSS rises 8–12 KiB and text grows 0.29%. It stays opt-in after
502,828 comparisons, 5,800 Rack checks, GC/sanitizer probes and the Rails baseline.
The [container allocation experiment](owned-allocations.md) now compares separate,
unrestricted inline and bounded inline storage in the same executable. Bounded
inline removes two buffer allocator calls per streaming iteration and reduces
small/failure CPU 14–16%, with identical managed heap and 8–12 KiB lower peak RSS.
It avoids large Array spill waste, but growing Hashes use 5% more CPU and retain
64 extra bytes. All policies remain available; separate storage stays default.
It passes 198,580 comparisons, 4,060 Rack checks, GC/sanitizer probes and the
Rails baseline. This completes all three experiments in the current optimization
round; further checkpoint/allocator parameter tuning is outside it.
The [object milestone](owned-objects.md) now implements opt-in closed classes,
inherited receiver lookup, constructors, ivars, private methods, and lexical-self
closures. Four execution/lookup controls pass 31,216 new object comparisons and
368,814 earlier comparisons, plus 5,800 Rack checks and the Rails baseline.
Native activations reduce VM execution cost, but the initial object loops still
trail YJIT substantially; the dense lookup cache has not established a CPU win.
The subsequent [guarded specialization experiment](owned-specialization.md)
now checks pure current-body leaves and small-integer sends independently. Both
options together reduce native-control CPU 42% / 48% / 15% across three bounded
workloads, while allocation and managed-heap costs remain unchanged. It passes
173,664 differential comparisons in this round and retains a substantial YJIT gap.
The [receiver-aware borrowing experiment](owned-object-borrow.md) now verifies
current nonretaining callees and lexical-self lifetime, with shared heap cells and
closures before unknown calls. It removes two allocations per call and reduces
paired heap-control CPU 41–76%, with 20–60 KiB lower peak RSS in three bounded
components. It passes 313,552 differential comparisons, 1,743 Rack cases and the
Rails baseline. Broader object/buffer lifetime inference follows only with alias,
mutation, publication, and callback proofs; Ruby source needs no ownership
annotations. Whole-loop/call specialization remains a separate CPU direction.
The [forwarding experiment](owned-object-forward.md) now carries borrowed
environments across reviewed method chains and recursion, with heap promotion at
actual retaining entries after live lookup. It separates internal handlers from
materialized Procs to preserve Ruby's lazy identity behavior. Across three bounded
components it removes two allocations per call, uses 39–72% less CPU than paired
heap controls, and lowers peak RSS 16–30 KiB. This round passes 352,064 comparisons,
1,743 Rack cases, and the Rails baseline. General interprocedural alias/retention
summaries remain future work; this is a conditional forwarding contract.
The [native Rack transport milestone](owned-http.md) now serves a compiled Ruby
application directly from a static executable, with bounded buffered input,
streaming bytes, inactive retained consumers, and close after failure/cancellation
or work-budget exhaustion. Across 720,000 timed fixture requests, the combined
native control uses 22–31% less server CPU than a matched Ruby/YJIT socket adapter,
with roughly 0.5 MiB versus 16 MiB peak RSS. Borrowing alone saves 5.0% small-path
CPU and one closure/request; the larger path's ranges overlap. This is one blocking
localhost worker with connection-close, not a Rails server or a Puma comparison.
A [controlled transport follow-up](owned-http.md#follow-up-measurements-2026-10-11)
now caches immutable environment keys and batches each chunk with scatter/gather.
Across 864,000 additional timed requests, together they save 15.5% small-response
CPU and 33.2% streamed CPU versus the native borrowing baseline, with managed
allocations reduced from about 30 to 19/request. Cache-enabled peak RSS rises
32–68 KiB; vector writes alone save 21.8% streamed CPU with unchanged median RSS.
Both remain independently selectable. A [bounded packed-String follow-up](owned-string-layout.md)
now removes eleven separate byte-buffer allocator calls per cache-enabled HTTP
request, lowers peak RSS by 10–14 KiB, and leaves request CPU ranges overlapping.
A 32,768-String retained graph uses 14.1% less RSS with unchanged managed bytes;
a growing graph strands two embedded bytes per String and has unchanged median
RSS. The round passes 215,484 differential comparisons and 1,860 protocol checks.
Packing remains opt-in. Next inspect object-header metadata density, regenerating
all native fragments if their ABI changes, and preserve aliases, mutation and
retained stream lifetimes. Keep-alive remains a separate experiment.
Then establish capacity at matched arrival rates and latency limits using an
independent client CPU, before expanding concurrent scheduling or claiming
framework-level savings.
General class/module metaprogramming,
nonlocal block control flow, exception objects, native gems, and dynamic source execution remain required before considering
a compatible replacement runtime. Preserve the production Rails measurements
throughout this research branch.

Initial stage 2 experiment implemented: left-associated chains of read-only String parameters can produce one output allocation under exact-class, built-in-operator, and encoding guards. Temporary roots are released and reused in the conservative path. The [string experiment](string-allocation.md) records about 49–50% less allocated String storage and CPU improvements on the tested micro-workloads; sustained application RAM remains unproven.

A subsequent [rendering experiment](rendering.md) compiles an unchanged HTML output template, including literals and interpolation. Its concatenation form allocates one output rather than six, uses 77–80% less allocated String storage, and runs 1.7–3.0x faster with YJIT in the tested cases. Ordinary Ruby interpolation already achieves one output allocation and comparable performance on the larger case; that comparison limits what the result establishes.

| Stage | Deliverable | Evidence needed to continue |
| --- | --- | --- |
| 0: baseline | Repeatable CRuby measurements and representative semantic fixtures. | Stable outputs; recorded runtime and environment; CPU, allocations, RSS, and peak RSS distinguished. |
| 1: native execution | A small Ruby method compiled through Ruby-aware IR and LLVM against a pinned CRuby runtime. | Differential behavior tests, including exceptions and integer overflow; measured runtime-call overhead and GC root correctness. |
| 2: allocation removal | One real serialization or collection path optimized without changing Ruby source. | Same observable outputs and effects; fewer allocations; CPU and memory comparisons against the same CRuby/JIT settings. |
| 3: metaprogramming | Known generated methods compiled with correct installation timing and lookup invalidation. | Binding, redefinition, reflection, and unobserved-path fixtures pass; unsupported cases fall back or produce explicit sealed-mode diagnostics. |
| 4: Rails slice | One locked Rails app packaged and run through Rack and an embedded server. | Route behavior, errors, database access, callbacks, streaming, jobs, and selected native gems work; matched-load measurements. |
| 5: deeper optimization | ORM IR and selective runtime/collector changes driven by bottlenecks. | Useful end-to-end gains, adapter correctness, extension strategy, and bounded memory under overload. |
| 6: semantic diagnostics, after performance optimization | Stable semantic evidence records and deterministic text/JSONL explanations of compiler decisions and continuation outcomes. | Accurate source spans/reasons, unchanged Ruby behavior and fallback contracts, bounded collection, and measured disabled/enabled overhead. |

## First compiler experiment

Start with a bounded method containing local integer arithmetic, conditionals, and a loop. Establish an explicit supported input domain; emit guards and overflow handling rather than assuming all Ruby integers fit in a machine word. Execute the compiled method from CRuby so native code and fallback paths can be compared directly.

Then add a heap-using case. That is where GC roots, exceptions crossing native frames, aliases, and mutation become unavoidable. A fast arithmetic demo is insufficient evidence for the memory goal.

## Baseline coverage to grow

The current micro-workloads exercise serialization, an intermediate array pipeline, and accessors generated from known source. They measure CRuby only. Extend coverage with identity and aliasing, mutable strings and encodings, closures, exceptions, finalizers, `eval` bindings, method replacement, class reopening, and native-extension calls before relying on those transformations.

The Rails baseline should include application startup, idle and steady-state memory, request allocation rate, maximum sustainable throughput at a specified p95/p99 latency, peak memory at matched concurrency, and memory retained after a controlled load burst. Record database costs separately where possible. Compare CRuby without JIT, supported JIT configurations, and Tumbler on the same workloads and host.

## Decisions deliberately deferred

- Compiler implementation language and exact frontend.
- LLVM version and the supported CRuby ABI boundary.
- Collector replacement and native-gem interoperability.
- HTTP server implementation and thread/process strategy.
- Compatible versus sealed deployment guarantees.
- Supported platform matrix and fully static versus dependency-bundled linking.

Select these using the experiments. Do not build a new runtime, server, and ORM simultaneously before showing that native Ruby-aware transformations remove meaningful work.

## External Ruby and Rails compatibility corpus

The first [external Rails baseline](rails-baseline.md) is pinned and functional
on ordinary CRuby 3.4.7 and 4.0.7, with authentication/CRUD probes, request CPU/RSS
measurements and profiles. It was brought forward to expose coverage gaps: none of
its complete application files were supported by the earlier frontend, and only
five empty isolated methods passed that audit. The separate class frontend now
installs useful bodies, with production assets/server measurements and fallback
in the [new report](rails-class-path.md). This remains a selected native slice,
not a compiler for the complete application or framework.

The [expanded external source corpus](source-corpus.md) now pins six Ruby libraries
and two standalone SQLite Rails apps selected by a reproducible seeded ranking,
before examining compiler coverage. Both Rails suites pass on CRuby after
environment preparation; library repairs are separate patches, and TTY Logger's
passing repaired run covers only its functional subset. No failed selection is
replaced. The 245-file/1,420-method audit still yields no complete owned-native
file builds. Shared `unless` lowering passes 8,252 targeted checks, and one
unchanged Hana method executes natively through its original suite with YJIT
off/on. These establish compatibility evidence, without a performance claim.

The subsequent [Graphlient experiment](graphlient-literals.md) preserves chilled
String literals in the CRuby class backend and compiles the unchanged private
`indent` method. Its original suite passes in three controls with YJIT off/on.
Optional guarded literal repetition removes one allocation per call relative
to Ruby, reducing complete query allocations 8.6–9.9%. Longer YJIT measurements
improve on generic native CPU by about 18%, but do not establish a CPU win over
Ruby or consistent RSS saving. The owned-runtime audit remains 353/1,420 isolated
methods and 0/245 complete files; this is a separate backend capability.

The [module-predicate follow-up](graphlient-predicates.md) accepts three unchanged
Arguments helpers, with native `reject`/`detect` loops and original-body fallback
that preserves escaped block bindings and caller blocks. All twelve upstream
runs pass. Selective placement retains the earlier allocation saving but uses
9–11% more CPU than indent-only execution with YJIT; process RSS does not improve.
The loop option remains disabled. Mid-call iterator tracing is a documented
experimental limit, and an ordinary-Ruby probe records a `select` discrepancy
between the interpreter and YJIT.

The [binding-reuse experiment](graphlient-bindings.md) now amortizes original
module bindings through a weak receiver cache, with live class/ancestry guards
and retained-binding checks. It passes 5,680 focused checks, 492 instrumented
checks and the original suites. Across 8.4 million timed queries, allocations
fall on delegate paths but small-query CPU regresses and RSS does not improve
consistently. The option stays disabled. The experiment also fixes unsafe
copying of native GC payloads and roots captured Methods during installation.

The [shared predicate-guard experiment](predicate-guards.md) now proves exact
builtin body identity, fixing inherited Enumerable dispatch, and independently
tests cached method IDs, one live callable lookup and removal of an unrelated
`each` dependency. Across 5.6 million timed queries, combined YJIT CPU medians
are about 8% below the prior native path and close to Ruby, with overlapping
ranges. There is no additional allocation or consistent RSS saving. The option
stays disabled; 4,590 focused and 698 instrumented checks plus upstream and
Rails regressions pass.

The [native-signature follow-up](native-signatures.md) accepts bounded keyword
parameters, captures real caller blocks and forwards them through Ruby call
sites. Graphlient's unchanged constructor and original suites pass, but adding
it to selective compilation regresses YJIT CPU 3.4–9.8% across 2.1 million timed
queries and adds one allocation per query. A separate census attributes that
allocation to an additional VM execution context at the block-forwarding bridge.
The placement remains disabled. 1,359 focused and 228 instrumented checks pass;
the standalone corpus acceptance counts remain unchanged.

The [block-dispatch experiment](block-dispatch.md) now removes that context
allocation with opt-in public/private forwarding, while a generated Ruby entry
repairs Proc subclass/singleton identity lost at C capture. The old binding-based
reference could normalize the same object; ordinary Ruby alias tests reproduce
the earlier mismatch. Across 3.5 million timed queries, the corrected direct path
restores the selective allocation count but does not establish a YJIT CPU or RAM
win. 3,794 focused and 610 instrumented checks pass, including retained bindings,
mutation checkpoints and interruption. Both dispatch options remain disabled.

Expand toward representative metaprogramming, native gems, assets, background
jobs, and database adapters. Keep repository URL, license, pinned commit,
Ruby/Rails versions, lockfiles, external dependencies, and reproducible behavior
tests. The initial sample is bounded by its search pages and eligibility rules,
not representative of all Ruby software.

Run the same application behavior tests under CRuby and Tumbler. Report unsupported constructs separately from build failures, runtime mismatches, and performance results. Dependency preparation and execution belong in disposable environments without host credentials. A successful compilation alone does not establish application compatibility.

## Next implementation focus

The [external corpus](source-corpus.md) and
[Graphlient measurements](graphlient-literals.md) move the immediate gate to
larger unchanged library regions with their original lexical/loading context.
Chilled literals and narrow terminal predicate blocks now execute through the
class backend, including included-module owners. The new loops do not improve
complete query CPU over Ruby/YJIT, even when the `select` helper stays entirely
in Ruby. Tiny inputs expose repeated lookup/visibility guards and VM context
transitions; preserving original module bodies through `bind_call` also adds
two measured allocations per delegated call after replacement. Receiver-specific
binding reuse now removes most repeated binding allocations on larger inputs,
but its lookup and cold-binding costs do not establish a CPU/RAM win. Stop
tuning that cache. Shared live guards, cached IDs and narrower dependencies now
close most of the selective native CPU gap without establishing a win over Ruby.
The following block-dispatch experiment removes one context allocation, but its
matched YJIT CPU medians still regress. Stop per-call API tuning. Next expand to
a guarded native caller/callee region whose composed implementation proofs remove
VM transitions, with checkpoints that cannot replay prior effects.
A prepared original-body runtime interface is a separate design candidate;
its context must be rooted independently of the receiver. Bounded keyword parameters
and caller-block delivery are now implemented. The larger `append_node` caller
still needs method-frame `block_given?` context and escaping iterator closures
with original shared bindings. Compare
composed regions against original Ruby and an independent delegate control,
including live mutation, retained bindings and complete tracing requirements.
Broader lookup, borrowing and composed proofs remain candidates rather than
assumed wins. Call counts and allocation reductions cannot establish CPU dominance.
Keep object-header compression as a separate memory experiment; closing this
source-to-execution gap takes priority over another synthetic win.

The [unchanged product template](template-sinks.md) now has one automatically
lowered link region. Reviewed Ruby helper prefixes carry the existing destination
to a guarded native tag sink, with the actual `append=` alias checked after
effects. The private compiler bridges use guarded ordinary dispatch so method
binding does not erase the allocation savings. It passes 7,970 checks and the
upstream suite. This is precompiled Erubi source with Ruby helper prefixes and a
native terminal consumer, not a native template body. Complete-route measurements
show a 7.4% allocation reduction across 9,000 timed HTTP requests, but CPU rises
8.7% with YJIT and 5.1% without. RAM/latency do not consistently improve. A complete
generated-program liveness check also prevents block/begin results from escaping
as an eliminated tag. General enablement remains blocked on CPU profitability;
the next target is helper/dispatch cost and specialization of a proven pure suffix,
without reusing guards across arbitrary effects.

The [producer-boundary experiment](template-prefix-costs.md) now removes six
producer bridges by retaining the effectful prefix in Ruby. It passes 8,018
checks and the upstream suites, but 16,000 matched timed requests retain only the
existing 7.4% allocation saving: median CPU rises 10.2% with YJIT and 9.1% without
against original Ruby, and exceeds the matched predecessor. Instrumented probes
and profiles favored the candidate; complete profiler-free requests did not.
Keep both variants opt-in, with the native-prefix plan as the existing default.
The next performance target is a larger region that removes helper/consumer
transitions together, with a cost decision supported by representative requests.
Any reusable guard proof requires runtime invalidation for all of its actual
dependencies; observations alone cannot certify stability across callbacks.

Runtime redesign is now an explicit parallel architectural candidate: prototype
a compiler-owned dispatch/invalidation boundary and shared native calling
convention, with a generic execution path for dynamic behavior. Establish a
bounded benefit and mutation/fallback correctness before expanding to the Rails
region or changing collection and object layouts. The existing CRuby bridge need
not be retained in the final architecture.

The [Rails tag consumer](tag-sinks.md) now supplies an explicit compiler
composition entry for the reviewed TagBuilder-to-OutputBuffer pair. Its producer
callbacks and escaping remain in order; the final returned String/SafeBuffer can
be eliminated after live constructor, safety, lookup, encoding and buffer checks.
The experiment also fixes an earlier constructor-proof gap: an included module
can intercept SafeBuffer's initializer through `super`. It passes 26,013 checks
plus the upstream Rails suite. Broader ERB/link_to call-site selection remains
open; complete caller effects and escape analysis must precede it. With YJIT, the
large/growing components reduce CPU by about 45%/28%, while small/attribute tags
lose and fresh/escaping-heavy cases increase peak RSS. The next experiment should
prove a larger caller region, amortize guards across its effects, and retain a
profitability decision. Entry/guard costs and destination-specific peak memory
remain acceptance criteria.

The [terminal String sink](string-sinks.md) now fuses a larger pure suffix into
an existing plain String, eliminating temporary fragments while preserving
identity, earlier visible writes, callback order, and original suffix fallback.
It passes 22,222 checks plus the upstream Rails suite. Measurements include
small/large fragments, pre-callback snapshots, growing pages, fresh destinations,
and a manually fused Ruby reference. Buffer lifetime changes both CPU gains and
peak memory: growing-page peaks fall, while fresh-buffer peaks rise despite fewer
objects. Investigate that memory behavior before broader enablement; the option
remains disabled by default. The next application step
is a guarded interprocedural tag/link-to-OutputBuffer region with explicit
SafeBuffer, escaping, capture/replacement, and visibility proofs. The original
ERB already avoids the temporary plain Strings used by this component fixture.

The [existing output-buffer experiment](output-buffer.md) now compiles guarded
literal appends and installs the checked `safe_append=` alias without changing
ERB. It preserves raw-buffer identity and append order, with captured original
Ruby fallback. Correctness checks and 9,000 timed response comparisons pass, but
allocations remain unchanged and CPU/RAM do not consistently improve. Keep the
option disabled by default. Next investigate larger template/output-consumer
regions that remove transitions or redundant representations together, with
explicit alias, SafeBuffer, effect, and commit proofs. Preserve writes before
callbacks and recheck live state afterward; faster individual native calls are
not established by this experiment.

The [String-returning continuation](materialized-continuations.md) now fuses
terminal fragments into one fresh output after effects. Real product-row rendering
retains Rails escaping and matches pristine response bytes. The staged helper and
String/SafeBuffer boundaries add allocations of their own, so removing fragment
objects is insufficient to establish a request or memory win. Next investigate
String/SafeBuffer representation boundaries and buffer lifetimes before
introducing further helper boundaries. The output-buffer experiment above now
tests the existing consumer directly. The terminal String sink establishes a
commit mechanism for larger regions; its Rails safety/ownership proofs remain open.

The [String continuation milestone](string-continuations.md) now rechecks mutable
inputs after callbacks and removes temporary Strings from terminal scalar tails.
Original pre-effect snapshots remain allocated and rooted. Large length-only
fixtures reduce CPU and peak memory pressure; baseline RSS does not consistently
improve. Next widen representative rendering/serialization consumers, sharing
multiple queries around one snapshot. Eliminating the snapshot requires a proof
about aliases and byte lifetimes; nonterminal regions also need output-local commit.

The [continuation milestone](continuations.md) now enters a guarded terminal pure
suffix after effects and restarts only that suffix on failure. Targeted controls
and Rails regressions pass. The long fixture improves CPU; the short fixture
still loses to YJIT, and RAM does not improve. The subsequent String milestone
connects the existing virtual construction analysis at this boundary. Output locals for regions
in the middle of a method and general heap-state continuations remain future work.

The [shared semantic milestone](semantic-pipeline.md) connects the previously
separate class and kernel paths. Calls/constants remain explicit before lowering,
and class instance graphs can use guarded inferred primitive signatures. Existing
Rails behavior checks pass, without a new Rails performance claim. Next migrate
virtual String/byte-view facts to these operations and prove one continuation
after an effect; wider rendering and ORM representations need that foundation.

The [steady HTTP milestone](rails-steady.md) reuses the tested binaries for 135,000
timed requests with verified server/client affinity and separate full-route profiles.
Allocation reduction remains 3.9%, with no stable CPU gain or RSS saving. An
untimed lookup probe confirms nine file checks for each selected dynamic path.
Next, independently test static-file miss handling with normal asset behavior
retained; immutable packaged assets could use a compiled manifest, while mutable
paths require live lookup/invalidation. Then widen rendering specialization across
the index loop's URL/link/tag/output-buffer caller. Row views are a later candidate:
model identity, casts, callbacks, and escape need proofs. These are proposed
experiments, not additional optimizations implemented by the profiling milestone.

The [boundary experiment](rails-boundary.md) implements the direct ancestry
predicate and ordinary dispatch as independent options. It removes about 54.5
objects/request, putting the selected path 3.9% below ordinary Ruby's allocation
count. CPU ranges overlap substantially and RSS does not improve. Keep these
options opt-in. The longer affinity/profile experiment above now supplies those
measurements; shared-host interference remains explicit in CPU interpretation.

The [pinned CRuby investigation](cruby-internals.md) finds that our SafeBuffer guard
materializes one ancestors Array per fused tag. A public predicate removes that
allocation and is about 41x faster in a scoped comparison; the complete guard must
retain root identity/autoload checks. Ordinary call APIs also reduce boundary cost
for sends without keywords. Test these independently with existing semantic
fixtures and matched HTTP controls. Warm constant Procs already use VM caches;
removing their transition requires preserving lexical context and invalidation.

The [lexical/entry experiment](rails-entry.md) now removes constant-only context
bridges while keeping CRuby's live lexical lookup, and replaces per-call slot
registration with an optional GC-visible frame owner. The selected production
path allocates 1.9% fewer Ruby objects than ordinary Ruby, but remains 4–5% slower
than YJIT in noisy medians, without an RSS win. Investigate remaining constant
Proc calls, dynamic dispatch, SafeBuffer guard costs, and representation boundaries
with separate controls. Broader Fiber/Ractor/GC integration is required before
making frame roots a general deployment default.

The [production dispatch experiment](rails-dispatch.md) identifies per-call
lexical-context records and removes about 220 allocations/request with guarded
C dispatch. The fused path's allocation overhead falls to 2.2% above Ruby, but
CPU still loses and RSS does not improve. Two lexical-constant bridges per tag,
root entry/exit, and SafeBuffer guard costs remain separate investigation targets.
Preserve the production HTTP controls while measuring each change independently.

The [bounded deferred String pass](deferred-string-pass.md) fuses private fragments across straight-line local assignments, and the [byte-length consumer](bytesize-consumer.md) uses virtual pieces without allocating a String. [Scalar propagation and a Rack fixture](scalar-and-rack.md) now extend that benefit through arithmetic, comparisons, and bounded scalar branches, and measure request CPU, allocations, process memory, and in-process percentiles. Immutable literal metadata caching has a focused A/B measurement. That earlier fixture kept routing, headers, and body lifetime in Ruby. The newer response graph compiles headers/arrays too; routing/body lifetime remain Ruby, and there is no network server or sustained-load measurement yet.

[Guarded caller fusion](call-fusion.md) now inlines same-receiver methods, shares virtual byte lengths and construction checks, and materializes nested response Arrays/Hashes with decimal header values. Method lookup changes and callbacks select the original dynamically dispatched body. A pinned ELF adapter supplies opaque method identities; replacing it with a supported runtime integration remains necessary. The complete response boundary avoids an intermediate packet allocation. Fusion improves the identical generic native caller by 1.35–1.47x with YJIT, but complete requests stay close to the earlier optimized kernels and the manual Ruby control remains faster.

[Derived byte views and whole-loop recognition](derived-byte-views.md) now eliminate nonescaping slice Strings, prove a narrow checksum accumulator safe, and share repeated reductions. The longer SIMD kernel is 3.90–3.96x faster than the scalar compiled control. Escape copies did not improve, and backend layout changes traded speed between methods. This establishes a bounded computation/representation experiment, not a representative Rails path.

[Inferred primitive signatures](typed-calls.md) now cross guarded method boundaries through specialized native interfaces. The bounded recurrence performs close to flattened native code; callee inlining improves the longer native comparison by 1.43–1.44x. Small callers still lose to YJIT, and immediate-value allocation counts are unchanged. Root entry costs and specialization code size therefore remain explicit constraints.

The next experiments should share type/effect summaries across passes, apply these proofs to a common parser/serializer path, measure and reduce guard/entry costs, and introduce path-specific String state and effects. Establish where callbacks require byte snapshots, safepoints, or continuations after effects have occurred. Preserve aliases and failure checkpoints across selected paths; profiles alone cannot prove them. Broader Rack compilation, a supported runtime adapter, an embedded server with matched-load measurements, and then a locked Rails slice follow those boundaries.

## After performance optimization: semantic diagnostics

The [semantic diagnostics proposal](semantic-diagnostics.md) is queued after
performance optimization. Existing output-buffer consumers, String/SafeBuffer
boundaries, guard/entry costs, and representative CPU/memory measurements remain
the immediate focus. Diagnostics are a later milestone, not implemented behavior
or a prerequisite for the current performance experiments.

Expose compiler contracts and runtime observations through one stable evidence
interface, with deterministic human and JSONL renderers. Start with scalar and
String-returning continuations: source spans, compile-time rejection reasons,
existing guard failures, candidate selection, materialization, and generic suffix
selection without repeating effects. Keep optimization behavior intact and measure
collection overhead separately from application performance.

Distinguish compiler decisions, observed execution facts, and actual Ruby failures.
Do not attribute a checkpoint failure to a callback without supporting history;
do not describe a rejected candidate as overall fallback if another candidate
succeeds. Safe fallback normally requires no source repair. General mutation
history, method-resolution explanations, nil provenance, and interactive debugger
features follow only when their evidence can be collected safely. Compatibility
observation limits and unavailable facts must be explicit.
