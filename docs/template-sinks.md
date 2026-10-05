# Lowering an unchanged Rails template's consumed link region

Implemented October 4, 2026, following [the explicit tag consumer](tag-sinks.md).
The product index's original loop now has one automatically recognized region:

```erb
<% @products.each do |product| %>
  <div>
    <%= link_to product.name, product_path(product.id) %>
  </div>
<% end %>
```

The application template and controller are unchanged. The compiler generates
Erubi Ruby source with that expression lowered to its native composition entry.
The loop, product access, routing arguments, surrounding literal appends, and
conditional "New product" expression remain ordinary generated Ruby. The template
is not itself a native method or a standalone application executable.

## Proof and execution boundaries

`compiler/template_sinks.rb` parses expression syntax with Prism at build time.
It recognizes only an implicit, unblocked `link_to` with two ordinary positional
arguments, consumed by a normal HTML expression append whose result is discarded.
The complete generated Ruby program must place the lowered call before another
statement in its enclosing statement list. A setter yields its RHS: an append at
the end of a block or captured `begin` expression can still expose the tag object.
Such units retain original Erubi instead of inferring non-escape from the append.
The product loop's following literal write supplies the required discard proof.
Explicit
receivers, splats, keywords, blocks, raw expressions, and conditional expressions
remain unchanged. This syntactic non-escape proof concerns the expression result,
not the helper's behavior: helper lookup and reviewed tail bodies also need proof.

The deployment plan contains the original template digest/encoding, exact handler
options, both frozen-literal variants, emitted Ruby source, selected expression,
helper file hashes, and generated-prefix hash. Rails selects that precompiled
source only for the matching input and options. Changed templates and changed
code-generator dependencies use normal Erubi. A custom ERB implementation needs
its own lowering proof and is rejected at installation. Runtime deployment does
not require Prism. The pinned compiler uses Prism 1.8.1; the Rails bundle retains
its own locked parser dependency.

The output receiver is evaluated before the expression arguments, preserving
Erubi's receiver/argument evaluation order. Its captured identity is carried
explicitly through the region. A callback replacing the view's `@output_buffer`
does not redirect that already selected append; later literal writes still use
the view's current buffer, exactly as in the original template.

The reviewed Rails 8.1.2 `link_to` prefix retains its default arguments, option
conversion, URL generation, Hash operations, and `name || url`. Its terminal
`content_tag` call becomes a continuation boundary. Native checks the view's live
`link_to` lookup before entering that prefix. An entry mismatch calls the current
implicit helper and then the current public `append=` without replaying arguments.

After the link prefix's effects, native checks the live `content_tag` entry. Its
reviewed prefix retains tag-name validation and `tag_builder` lookup. A changed
content helper executes its real body once and returns a real value to append.
The already completed link prefix is not repeated. The tag producer entry is
then checked by the existing composition machinery; redefinitions during an
active producer affect subsequent calls, not the body already executing.

Ruby helper prefixes are generated from the pinned AST bodies, retaining their
original lexical module scopes and frozen-string directive. They are VM-executed
Ruby methods, not hand-written replacements for URL or escaping behavior. Four
private compiler methods live in a compiler module included into ActionView::Base.
Their bodies are checked against the generated source before installing captured
callable entries for guarded ordinary dispatch. If a private
compiler method's lookup changes or collides with an existing method, its
captured-body binding remains a conservative fallback.

The actual Erubi consumer is **`OutputBuffer#append=`**, an alias of `<<` in the
pinned source. The loader proves the alias's canonical VM body. The sink carries
its consumer as a rooted hidden symbol and checks that alias again after producer
conversions. An alias override, removal, or visibility change cannot be certified
by checking `<<` alone. Failed guards materialize a real String/SafeBuffer and
dispatch the current public `append=` once. The old explicit `append_tag` entry
retains its `<<` consumer and behavior.

The final native write reuses the previous constructor, safety, encoding, alias,
raw-buffer, length, and commit proofs. Escaping and attribute conversion still
run through Rails. The already converted values remain rooted; constructor or
consumer changes never restart the helper prefixes. No virtual tag value is
passed to user callbacks or stored in the application.

## Removing overhead introduced by the compiler

An allocation trace initially showed fewer visible Strings but more total GC
objects. In pinned CRuby's `proc.c`, `UnboundMethod#bind_call` clones method entries
when its captured module entry differs from the receiver's callable entry; binding
an unattached module can also create an ICLASS. Two new prefix bindings erased the
tag savings. Including the private compiler module removed the ICLASS creation,
but binding still cloned method entries. Guarded ordinary dispatch eliminates
that remaining per-tag cost while keeping captured-body fallback for changed lookup.

This is supported by the pinned source at revision
`229531a6cfbf07e3caef30dbac24a2a3f3fed482`:
[binding conversion](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/proc.c#L2787)
and [bind_call dispatch](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/proc.c#L2903).
A focused allocation-budget regression includes internal GC objects so this
overhead cannot hide behind a visible-String count again.

## Selection policy and limits

Deployment remains opt-in for the explicitly compiled template digest. The
compiler automatically finds the eligible call site within that input; it does
not enable itself across all Rails templates. The selected region pursues measured
allocation savings. It does not infer a CPU win from the removal of objects or
from the earlier large-tag component. CPU profitability must be assessed on the
complete route before choosing wider deployment.

Guards are not hoisted across URL generation, tag validation, escaping, attribute
conversion, or other Ruby callbacks. Those effects can change later dependencies.
This milestone removes binding overhead and proves the larger consumed path;
sharing guards across demonstrably pure regions remains future work.

StreamingBuffer, block-based links, arbitrary helper bodies, general caller-frame
reflection, refinements, TracePoint/debugger equivalence, Ractors, native-frame
Fiber suspension, allocation tracing/finalizer timing equivalence, and general
Ruby compatibility remain outside the prototype contract. Private compiler bridge
methods and altered native/helper frame structure are implementation details;
application-visible returned tag objects on fallback remain real. Semantic
diagnostics remain after the performance work.

## Verification and measurements

Differential tests run original Erubi versus precompiled source in independently
forked mutation cases. They cover real escaping, random bytes/encodings, unsafe
SafeBuffers, buffer replacement, private helpers, changed/removed consumers,
constructor interception, GC/compaction, throws, a content-helper change inside
URL generation, and producer changes during name conversion. Initial overrides
and removals are tested before installation. Changed templates/code generation,
both literal variants, and multiline offsets are checked separately.

Production HTTP controls use the original 100-product app with Ruby, materializing
compiled control, native sink, and unavailable-lookup control. Authentication,
CRUD, CSRF, validation, escaping, missing records, index, and detail checks remain
enabled. Response hashes normalize only per-request CSRF tokens. Native counters
must show 100 complete sink commits per timed index request without fallback.
Four-client verification checks the same route under concurrent requests.

All **7,970 focused/regression checks** pass: 1,281 template checks across JIT
modes/client concurrency, 3,790 tag regressions, and 2,899 shared semantic/class/
Rails checks. The upstream app passes **12 tests / 48 assertions** with the new
template installed; the shared controller/tag regression also passes that suite.
The additional HTTP controls pass 168 functionality checks with identical
normalized responses, before the repeated steady measurements.

Steady measurements use separate verified server/client cores 4/5, fresh processes,
500 warmup requests, 500 timed requests at 50 offered requests/second, and three
rotated repetitions of Ruby/control/native in each JIT mode. They have no profiler
or test gems loaded. This is a shared host, not an exclusive-core or saturation
benchmark. CPU, allocations, GC, scheduled/service latency, post-GC RSS, and peak
RSS are retained with source, runtime, app, prepared inputs, and artifact hashes.

Across **9,000 timed HTTP requests**, all modes retain identical normalized index
and detail response hashes. Each native index request commits 100 consumed tags.
The final medians below compare 500-request samples; memory is process MiB, and
p95 is latency from the scheduled request deadline.

| JIT | Mode | CPU seconds | Objects/request | p95 ms | Post-GC RSS | Peak RSS |
|---|---|---:|---:|---:|---:|---:|
| YJIT | Original Ruby | 1.2605 | 4,125.4 | 5.41 | 147.6 | 152.2 |
| YJIT | Materializing control | 1.3855 | 3,921.4 | 5.19 | 148.1 | 153.4 |
| YJIT | Native sink | 1.3697 | 3,821.4 | 5.58 | 141.9 | 144.4 |
| Off | Original Ruby | 2.3375 | 4,120.4 | 7.39 | 116.8 | 119.3 |
| Off | Materializing control | 2.4806 | 3,916.4 | 7.65 | 118.1 | 120.5 |
| Off | Native sink | 2.4562 | 3,816.4 | 7.58 | 117.4 | 120.0 |

The native route allocates about **304 fewer objects/request**, a **7.4% saving**
against original Ruby in both JIT modes, and about 100 fewer than the compiled
control. That is an application allocation result, not a process-RAM guarantee.
The unchanged template now reaches the proven sink without an application helper
or template rewrite.

CPU remains a regression: **8.7% more with YJIT** and **5.1% more without**, against
original Ruby. Every final native sample uses more CPU than every final original
sample in its JIT mode. YJIT CPU ranges are 1.244–1.267 seconds for Ruby versus
1.343–1.449 for native; without JIT they are 2.282–2.376 versus 2.425–2.637.
Compared with the materializing compiled control, the sink saves only about 1–2%
median CPU. Removing an additional object does not repay the wider path's costs.

Median service p95 is 5.10 → 5.17 ms with YJIT and 6.96 → 7.20 ms without.
The native YJIT samples have 16 GC collections / 92 ms GC time versus Ruby's
10 / 78; without JIT the comparison is 18 / 98 versus 17 / 96. Fewer allocated
objects do not consistently reduce GC work. YJIT resident/peak memory improves
in the final samples, while JIT-disabled memory increases slightly. Earlier
preparatory samples also varied with allocator/collection behavior; no consistent
application RAM saving or latency improvement is established.

The native extension is 51,560 bytes versus the control's 48,784. The source and
ABI adapters remain pinned to the measured image. These results block automatic
general enablement as a CPU optimization. The next performance work should
isolate helper/dispatch and guard costs and specialize a proven pure suffix;
guards still cannot be reused across arbitrary Ruby effects.

Evidence: [YJIT HTTP samples](results/template-sink-benchmark-yjit-c1.json),
[JIT-disabled HTTP samples](results/template-sink-benchmark-off-c1.json),
[YJIT verification](results/template-sink-verify-yjit-c1.json),
[JIT-disabled verification](results/template-sink-verify-off-c1.json),
[four-client verification](results/template-sink-verify-yjit-c4.json),
[tag regressions with YJIT](results/template-sink-regression-yjit-c1.json),
[tag regressions without JIT](results/template-sink-regression-off-c1.json),
[upstream suite](results/template-sink-upstream-yjit-c1.json), and
[shared semantic/class/Rails regression](results/template-sink-shared-verify.json).

## Reproduction

The subsequent [producer-boundary experiment](template-prefix-costs.md) profiles
this overhead and tests a Ruby producer prefix. It removes six bridges but fails
to improve complete-request CPU; the original native-prefix plan remains the
default within this opt-in experiment. Its measurements and binaries are kept
separate from the historical results above.

The image is the same pinned Rails 8.1.2 / CRuby 4.0.7 / LLVM 22.1.3 environment
as the prior milestone. Build roots are isolated under `build/template-sink` so
historical measured binaries remain intact.

```sh
python3 tools/template_sinks.py build
python3 tools/template_sinks.py verify --jit yjit
python3 tools/template_sinks.py verify --jit off
python3 tools/template_sinks.py verify --jit yjit --concurrency 4
python3 tools/template_sinks.py regression --jit yjit
python3 tools/template_sinks.py regression --jit off
python3 tools/template_sinks.py upstream
python3 tools/semantic.py build --output build/template-sink/regression --report-prefix template-sink-shared
python3 tools/semantic.py verify --output build/template-sink/regression --report-prefix template-sink-shared
python3 tools/template_sinks.py benchmark --jit yjit
python3 tools/template_sinks.py benchmark --jit off
```
