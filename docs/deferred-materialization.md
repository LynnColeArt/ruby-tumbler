# Deferred materialization: virtual Ruby objects

Explored October 2, 2026. This historical study added executable semantic probes and measurements before a cross-assignment compiler pass existed. At that point the compiler executed a staged template conservatively and optimized a hand-written flat candidate. The subsequent [deferred String pass](deferred-string-pass.md) implements the bounded transformation and records new measurements separately; the original study data below remain unchanged.

The proposed optimization keeps a logical Ruby object in compiler state while avoiding its heap allocation where behavior allows. The crucial distinction is between delaying the object and delaying the moment it captures its data. Ruby can require a byte snapshot before it requires a heap String wrapper.

## The opportunity

```ruby
# frozen_string_literal: true

def staged_page(title_html, text_html)
  header = "<h1>#{title_html}</h1>"
  body = "<p>#{text_html}</p>"
  header + body
end
```

This creates three Strings. If inputs are plain Strings in a guarded pure region, the compiler could carry `header` and `body` as descriptions of pieces and create only the returned page. Local variables do not themselves require heap allocation. An alias to a virtual value could refer to the same logical allocation ID; the compiler need not expand that alias into another copy of the source expression.

The study's `flat_page` is a manually written single-interpolation candidate. It provides a concrete performance target and exposes exactly why indiscriminate flattening is unsafe. Inputs are already escaped HTML fragments; escaping, Rails views, and request processing are outside this workload.

## Executable counterexamples

`experiments/materialization_semantics.rb` contains 166 passing checks: 49 pure input pairs compared between staged/flat Ruby and both native methods, plus 19 semantic/retention probes. [The recorded evidence](results/materialization-semantics.json) includes runtime and compiler metadata.

| Concern | Observed behavior | Compiler obligation |
| --- | --- | --- |
| Mutation | A body conversion changes the title from `before` to `after`. Staged output keeps `before`; naive flat output contains `after`. | Preserve the header's byte-snapshot point before that conversion. |
| Reused local | Interpolate a counter once and concatenate the fragment twice: output contains `1` twice. Repeating its interpolation produces `1` and `2`. | Retain evaluated conversion results and logical allocation IDs; do not duplicate computation when expanding aliases. |
| Exception timing | An incompatible title encoding raises before body conversion in staged code. Flat code runs body conversion first. | Preserve checks at the original semantic operation, or prove no error/callback is possible in the selected region. |
| Discarded results | An unused fragment still raises an encoding error. | Dead-object elimination must preserve observable effects and exceptions. |
| Identity | Two separately constructed equal fragments have different identities; aliases to one fragment share identity. | Track allocation identity separately from equal content. Materialize an ID once when required. |
| Metadata methods | Redefining String `bytesize` changes a staged size query to 200. | A length-only shortcut needs a method guard as well as valid length/encoding facts. |
| Streaming | Building a whole failing response emits nothing; writing its header first exposes a prefix before failure. | Preserve the original emission contract. Streaming requires a suitable sink/contract and failure-order proof. |
| Retention | An eager one-byte slice releases its 8 MiB source; a descriptor holding the source keeps it alive. | Account for extended input lifetimes and backing storage, not just allocation count. |

For the retention probe, the eager result uses 40 bytes of String storage. The example deferred descriptor uses 40 bytes of Array storage and retains 8,388,649 bytes of source String storage. Weak references after collection/compaction confirm that the eager source is gone and the descriptor's source remains alive. The descriptor is a hypothetical runtime representation, not a structure Tumbler currently uses. This is a reachability/object-storage demonstration, not an RSS or application benchmark.

## A useful compiler representation

A proposed virtual String needs facts such as:

```text
allocation_id: v17
pieces: [literal("<h1>"), converted_value@version_3, literal("</h1>")]
encoding/code-range: proven facts or pending original checks
length: checked sum
aliases: header, saved_header
snapshot: borrow inputs in a pure region, or capture bytes before a mutation barrier
materialized_value: absent, or one rooted Ruby VALUE shared by every alias
```

This descriptor belongs in the compiler IR and its native state where necessary. Creating a Ruby plan object for every eliminated String would introduce a different allocation cost. Static descriptors should disappear into generated loads, lengths, constants, and copy operations. Dynamic state must have bounded lifetime and explicit roots/backing-storage accounting.

Several operations can consume virtual state directly when their method dependencies are guarded or known. For example, a byte-length query could return a checked sum without constructing any String. Identity comparisons between known aliases could use logical allocation IDs. Concatenation could combine descriptors. These were proposed transformations at the time of this study, when `bytesize` calls were outside the frontend grammar. Subsequent [String construction](deferred-string-pass.md) and [byte-length consumer](bytesize-consumer.md) passes implement bounded forms of concatenation and length consumption; virtual identity queries remain proposed.

An opaque Ruby call, native extension, storage into an observable object, or a return to unoptimized Ruby ordinarily requires a real object. Materialize all aliases of one virtual allocation to the same Ruby VALUE. Distinct logical allocations must remain distinct even when their content matches. A call can become transparent only after analyzing/inlining it or applying a trustworthy effect summary and lookup guards.

### Snapshot bytes separately from heap wrappers

In the mutation example, keeping a reference to the original title until final assembly is wrong. The title's old bytes must be captured when `header` originally finished constructing. A future implementation could copy those bytes into a private destination or bounded scratch storage before the body callback, while delaying the standalone header wrapper. That can still eliminate objects, although some copying and storage remain necessary.

A private output buffer also allows validation/conversion before exposing bytes externally. It does not automatically justify streaming into a socket. If that buffer becomes observable, its logical String identity, mutability, and encoding need preservation as well.

### Resume after effects

An entry guard can select the original body before any effects have run. After an observable conversion or callback has run, restarting the whole method would repeat effects. A future partial optimization must carry the exact program position and virtual state, materialize live objects if required, and resume from that position. Exception paths likewise need the state visible at the original failing operation. This is a continuation/deoptimization design requirement; the current study implements none of it.

### Choose representation using retained memory

Deferred pieces can extend argument lifetimes. Estimate backing storage and how long each reference stays live, compare borrowing against copying a small snapshot, and release inputs as soon as the last virtual consumer finishes. A tiny copied result can be preferable to retaining a large source. CPU, temporary bytes, live backing bytes, and post-GC retention must be measured independently.

## Measured opportunity and current limit

The study uses the existing shared output harness: three fresh processes per implementation/scenario, alternating order, 1,000 warmups, full GC before timing, and 50,000 measured calls. Both Ruby and native processes load the same originals and extension. A separate 1,000-call allocation-tracing pass measures newly allocated String storage. Docker networking is disabled with a 1 GiB memory cap. Versions are CRuby 4.0.7, Prism 1.8.1, and Clang/LLVM 22.1.3, x86-64 Linux/musl. Raw metadata and samples are in the [JIT-disabled](results/materialization-off.json) and [YJIT](results/materialization-yjit.json) reports.

Inputs are plain valid UTF-8 Strings with byte lengths 3/7 (small) and 128/1,024 (medium). Outputs are 26 and 1,168 bytes. The candidate is equivalent in this tested domain. Median elapsed time:

| Runtime | Output | Staged Ruby | Flat Ruby candidate | Staged native | Flat native candidate |
| --- | --- | ---: | ---: | ---: | ---: |
| JIT disabled | Small | 17.594 ms | 10.598 ms | 39.061 ms | 10.874 ms |
| JIT disabled | Medium | 106.004 ms | 59.780 ms | 128.752 ms | 59.000 ms |
| YJIT | Small | 14.842 ms | 9.585 ms | 38.306 ms | 9.551 ms |
| YJIT | Medium | 101.163 ms | 57.768 ms | 127.563 ms | 62.375 ms |

The manual Ruby rewrite is 1.55–1.77x faster in these runs. Staged code allocates three Strings per call; the candidate allocates one. String storage decreases from 160 to 80 bytes (small) and 2,602 to 1,210 bytes in Ruby / 1,209 bytes natively (medium). GC counts decrease from 19 to 8/9. These are potential gains from the representation change, not measured gains from a shipped cross-assignment pass.

The current conservative native staged path is slower than Ruby and removes no allocations. The existing native flat path is comparable to flat Ruby and is about 8% slower on the YJIT medium median. Thus the result supports developing a transformation that gives unchanged staged source the efficiency of the candidate. It does not establish a native advantage over already efficient Ruby, Rails throughput, or lower sustained application RAM. RSS and other raw metrics are retained in the reports.

## Bounded implementation proposed by this study

Start with straight-line local assignments, aliases, literals, interpolation, and String concatenation. Track local versions and logical allocation IDs. Select a fast region only when every relevant input is an exact String, all encodings/code ranges are safe, method dependencies are intact, and no callback/observable mutation or intermediate escape occurs. Include discarded constructions in the proof so their possible errors are preserved. These restrictions permit an entry fallback before effects and avoid requiring continuations in the first pass.

Use the staged source unchanged as the compiler input. Require one allocation on the accepted fast path, differential behavior on the counterexamples through fallback, and comparisons against both original staged Ruby and the hand-written flat control. Add broader effects and continuation state only after that first pass is correct and useful. Metadata-only results can then test elimination of the final String too. Streaming and cross-method optimizations need their own semantic and application measurements.

## Related work

Virtualization and delayed allocation have established compiler precedent. [Graal's optimization source](https://github.com/oracle/graal/blob/master/compiler/src/jdk.graal.compiler/src/jdk/graal/compiler/core/phases/CEOptimization.java) describes a control-flow-sensitive partial escape analysis phase that can keep allocation out of hot paths and defer it to exit paths. [The authors' partial escape analysis paper](https://ssw.jku.at/Research/Papers/Stadler14/Stadler2014-CGO-PEA.pdf) describes virtual state, aliases, and materialized values. [OpenJDK's analysis](https://cr.openjdk.org/~cslucas/escape-analysis/EscapeAnalysis.html) explains scalar replacement and the limitations of conservative escape decisions. These are precedents for the proposed representation, not evidence of Ruby compatibility or AOT-specific superiority. Tumbler's work is to preserve Ruby's mutable data, conversions, method changes, encoding checks, and runtime boundaries.
