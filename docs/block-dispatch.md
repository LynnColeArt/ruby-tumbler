# Block forwarding without another execution context

The [constructor milestone](native-signatures.md) identified one extra
`imemo_cref` per query at the block-forwarding bridge. This experiment removes
that allocation through public CRuby calling APIs, and fixes an incoming-Proc
identity bug found while expanding the compatibility tests.

**Result:** direct private forwarding restores the selective control's allocation
counts across 3.5 million timed queries, but does not establish a CPU or process
RAM win. With YJIT its CPU medians increase 2.3% / 1.6% relative to the corrected
constructor control; interpreter medians decrease 2.6% / 2.2%. Ranges overlap.
Both dispatch options remain disabled by default.

## Correct capture before faster delivery

The previous C entry used `rb_block_proc` to obtain a named block. On the pinned
runtime, a Proc subclass or Proc with singleton methods can become a plain Proc
copy at this boundary. The previous `UnboundMethod#bind_call` reference path can
also normalize the object, hiding the mismatch in a differential comparison.

The regression reconstructs the old `9a6fcf0` adapter and reproduces its recorded
manifest, expected VM bodies, LLVM and library hashes. Ordinary Ruby aliases
preserve both supplied objects; the old compiled entry does not, with YJIT off
and on. These deliberate mismatch diagnostics are separate from passing checks.

Named `&block` methods now use a small generated Ruby entry with the original
parameter syntax. It captures the real Proc and sends normalized parameters to
a unit-specific C endpoint as ordinary values. The source application stays
unchanged. The Ruby entry preserves keyword/block argument behavior and the
signature's arity/parameter metadata; native slots keep the actual Proc rooted.
Keyword-only methods without named blocks retain the earlier C argument adapter.

An original-body fallback from a normalized entry binds its captured original
method without passing a block, then invokes that Method through the C API with
the actual Proc. This avoids normalizing it through a Ruby `bind_call` call.
Tests retain the original iterator block and inspect its binding after collection
to verify the incoming Proc and keyword value identities. Captured binding
primitives also survive a later application override of `UnboundMethod#bind`.

The Ruby entry is a correctness repair shared by every new constructor control.
Historical constructor timings are not a measurement of this corrected calling
convention. General compiled-method locals, caller/frame reflection, tracing,
Ractor/Box support and complete Ruby compatibility remain open. Preserving the
incoming Proc and its binding does not establish full native-frame compatibility.

## Independent forwarding controls

- `TUMBLER_BLOCK_DISPATCH=1` permits direct public calls with an actual Proc or
  nil using `rb_funcall_with_block_kw`. Live visibility is checked; protected or
  private explicit calls retain the original Ruby call-site context.
- Adding `TUMBLER_PRIVATE_BLOCK_DISPATCH=1` permits implicit/self private calls
  through a captured builtin `BasicObject#__send__` binding driver. It resolves
  the application method on every call and does not consult an application's
  overrides of `send`/`__send__`. The unchanged core binding primitives are a
  load prerequisite. Replaced, aliased or prepended core send definitions
  disable the private driver at installation.

The private driver is restricted to exact base Procs and nil. Proc subclasses
and singleton classes keep public/context delivery, avoiding reliance on the
binding driver's reification behavior. The class restriction is rechecked after
keyword allocation, when GC callbacks may have changed it. A controlled
post-allocation callback attaches a singleton class and collects; the final
checkpoint selects context fallback and preserves identity. A control with that
checkpoint omitted selects the private path, confirming the probe reaches the
intended decision point.

Non-Proc conversion objects retain the Ruby site, which performs `to_proc` once.
Source operands are captured in order before dispatch; fallback does not repeat
those operands or restart earlier method effects. Missing/undefined methods,
protected explicit calls and context-sensitive operations retain the Ruby site.
The target itself is never cached by this experiment.

Direct block delivery requires a known zero tracing-history flag, and rechecks
it after keyword allocation. An unknown/mismatched ELF or disabled ordinary
dispatch selects context delivery. Invocation uses public APIs; tracing history
uses the existing ELF-checked private adapter. No new method-entry or execution-
context structure layout is copied. Complete tracing enabled inside an already
selected callee remains outside the established scope.

## Verification

- **3,794 focused checks:** 2,210 signature/constructor checks, 1,290 forwarding
  checks across 32 fresh processes, 228 GC-through-load checks, 58 additional
  capture/fallback identity checks and eight post-allocation checkpoint checks.
- **610 instrumented checks** pass with ASan heap/global instrumentation and
  UBSan, including GC, Fiber suspension, thread interruption, startup aliases,
  retained bindings and tracing-history fallback. CRuby and method LLVM IR are
  uninstrumented; ASan stack instrumentation and leak checking remain disabled.
- **16 original Graphlient suite runs**, each with 96 examples and zero failures,
  cover corrected constructor, public/private controls, mismatch/context
  fallbacks and preceding literal controls. Rebuilt preceding paths also pass
  **2,832 chilled-literal**, **437 class/dispatch/constant/root**, and **642 Rails
  tag checks**.

Instrumentation also requires `ASAN_OPTIONS=...:use_sigaltstack=0` with this
musl/GCC runtime combination. A Ruby-only thread reproducer, loading no Tumbler
library, fails signal-stack teardown under the earlier configuration and passes
with that option. Both runs are retained in the regression report. Heap/global
instrumentation remains enabled; this is not stack or whole-VM sanitizer
coverage.

Fresh-process tests include core-send replacement/alias/prepend before load,
application send overrides, live target and visibility changes, missing/undefined
methods, conversion callbacks, Proc subclasses and singleton methods, real caller
bindings, nonlocal return/break, exceptions, compaction and interrupted threads.
The identity oracle uses ordinary Ruby aliases where binding APIs could normalize
the supplied object. Existing keyword/error tests still run separately.

## Complete-query measurements

The unchanged source remains `ashkan18/graphlient` at
`b311a85d6288e2ddf3a7cf9aeb85139c011382a5`, with unchanged dependency locks.
Compiler image:
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`;
Ruby 4.0.7, Prism 1.8.1, LLVM 22.1.3, musl. Reports also record the dependency
image and host. All samples run sequentially on CPU 4.

Five controls rotate through five fresh samples for each JIT mode/query size,
with 10,000 warmups and 60,000 small / 10,000 nested timed queries per sample:
**3.5 million timed queries**. Outputs match ordinary Ruby computed before
installing compiled bodies. Selective compiles indent and two Arguments helpers;
constructor adds initialize with context forwarding; public enables only public
block calls; direct also enables the private driver. All three constructor
controls use the same corrected Ruby entry. HTTP, SQL and GraphQL execution are
outside this workload.

Median process CPU, microseconds/query:

| JIT / query | Ruby | Selective | Constructor | Public only | Direct private |
|---|---:|---:|---:|---:|---:|
| off/small | 9.442 | 9.412 | 10.364 | 10.308 | 10.090 |
| off/nested | 147.069 | 144.082 | 147.463 | 144.892 | 144.177 |
| yjit/small | 7.776 | 7.750 | 7.991 | 8.012 | 8.174 |
| yjit/nested | 107.567 | 114.261 | 111.353 | 111.579 | 113.127 |

Direct YJIT medians remain about 5.1–5.2% above Ruby. Its small-query range is
7.777–10.084 microseconds versus 7.692–8.706 for constructor and 6.989–8.225 for
Ruby; nested is 108.615–115.778 versus 107.260–112.750 and 104.783–112.213.
The changes do not demonstrate an overall CPU improvement. Removing a context
allocation leaves guard, VM call and Ruby-entry costs.

| Objects/query | Ruby | Selective | Constructor / public | Direct private |
|---|---:|---:|---:|---:|
| small | 70 | 64 | 65 | 64 |
| nested | 986 | 888 | 889 | 888 |

The saved object is attributed independently. A 1,000-call, GC-disabled component
census finds 4/4 objects per no-block construction, 7/7 with an existing Proc and
9/9 with a literal block for Ruby/direct, with both JIT modes. Constructor/public
still add one object when forwarding. The IMEMO census identifies exactly one
extra `imemo_cref` per forwarded constructor in those controls and none in direct.
This census attributes allocation; it is not a memory or CPU benchmark.

Direct YJIT median RSS is 58.442 MB for both query sizes, versus Ruby's
58.159 / 58.069 MB. Interpreter RSS is lower in this sample, so there is no
consistent reduction across modes. Managed object savings do not establish
process-RAM savings.

## Next gate and reproduction

Keep the constructor placement and dispatch options disabled. Stop treating
another per-call API swap as the route to a CPU win. Expand a guarded native
caller/callee region so that implementation proofs can remove VM transitions,
while retaining real escaping blocks and effect checkpoints. `append_node`
still needs method-frame context and original shared iterator bindings; this
milestone does not implement them.

After external-corpus/dependency preparation:

```sh
python3 tools/block_dispatch.py build
python3 tools/block_dispatch.py verify
python3 tools/graphlient_constructor.py build --blocks
python3 tools/graphlient_constructor.py verify --blocks
python3 tools/constructor_costs.py --blocks
python3 tools/graphlient_constructor.py benchmark --blocks
python3 tools/block_dispatch_regression.py
```

Build, verification, timing, census and regression reports check final
source/artifact hashes. Archived evidence:
[application builds](results/graphlient-blocks-2026-10-15-build.json),
[application verification](results/graphlient-blocks-2026-10-15-verify.json),
[dispatch builds](results/graphlient-blocks-2026-10-15-dispatch-build.json),
[dispatch verification](results/graphlient-blocks-2026-10-15-dispatch-verify.json),
[timing](results/graphlient-blocks-2026-10-15-benchmark.json),
[allocation census](results/graphlient-blocks-2026-10-15-costs.json),
[regression/instrumentation and prior diagnostics](results/graphlient-blocks-2026-10-15-regression.json),
and [preceding-suite verification](results/graphlient-blocks-2026-10-15-literal-verify.json).
