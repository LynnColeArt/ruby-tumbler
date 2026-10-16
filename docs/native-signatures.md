# Native keyword parameters and caller-block delivery

The [shared-guard milestone](predicate-guards.md) narrowed the selective native
CPU gap. This follow-up establishes keyword and caller-block delivery, then
compiles the unchanged Graphlient serializer constructor as a larger body.

**Result:** compatibility checks and the original suite pass, but the constructor
is an unfavorable placement. Across 2.1 million timed complete queries, adding
it increases YJIT CPU medians 9.8% / 3.4% relative to the selective native control
and adds one managed allocation per query. It establishes neither a CPU win over
Ruby nor a consistent process-RAM saving. New signature support remains opt-in.
This is a CRuby extension experiment, not complete application compilation.

## Implemented behavior

`TUMBLER_CLASS_SIGNATURES=1` enables the class frontend to accept required and
optional keyword parameters and a named `&block`, and to forward an explicit
block expression at a call site. Source syntax and Prism parsing are unchanged.

The C entry separates positional and keyword arguments using public CRuby
`rb_scan_args_kw` and `rb_get_kwargs`. Required keywords are ordered before
optional keywords in the native values array while preserving their declaration
order within each group. Parameter names still map to the original local root
slots. Defaults remain bounded immediate nil/boolean/Fixnum values.

A positional-arity failure in a keyword method goes to its captured original VM
body before body effects. This preserves Ruby's exact error, including required
keyword names. Valid-arity keyword errors use the VM's keyword extractor. The
input keyword Hash remains unchanged, including frozen inputs and non-Symbol
keys. Signature methods retain their original bodies for these error paths.

Named blocks use `rb_block_proc` at entry, preserving an already supplied Proc's
identity and its caller environment. The block joins the normal native root
slots before body execution. Forwarding uses a source-mapped Ruby call site,
with receiver, arguments, keyword values and block expression captured in order;
Ruby performs `to_proc` conversion and current method dispatch. It preserves
private-call behavior and retained caller bindings rather than replacing the
block with a callback shim. Original-body and optional binding-cache calls now
forward the actual keyword flag as well as the real block.

Pure unboxed call paths and continuation specialization are disabled for the
new normalized signatures. They cannot assume that keyword/block slots are
ordinary positional parameters. Existing positional methods keep their earlier
analysis. The standalone frontend continues to reject keyword parameters.

The supported boundary remains explicit: no rest/post/keyword-rest parameters,
anonymous block forwarding, non-immediate defaults, or general block literals.
The adapter permits at most nine required and nine optional positional
parameters, and ASCII keyword names. `yield`, `block_given?` and method-frame
reflection remain outside this class-backend expansion. C-installed methods do
not reproduce Ruby `Method#parameters`, arity metadata, source locations, or
general native-frame introspection. Preserved caller-Proc bindings are a narrower
claim than preserving a binding of the compiled method itself. Existing tracing
and Ractor/Box limitations remain. These are experimental compatibility limits,
not proposed changes to Ruby's language.

## Unchanged constructor

Graphlient's `Serializer#initialize(&block)` now compiles its ivar initialization,
chilled query String, two fresh Hashes, branch, and `evaluate(&block)` call.
The serializer source and its DSL are unchanged. `evaluate` remains Ruby and
continues retaining the real DSL Proc and binding in its context table.

Tests compare the original and compiled constructor on fresh object identities,
return values, query bytes, retained Proc/binding identity after compaction,
partial output on failure, overridden evaluation, nonlocal return, `break`,
Fiber suspension/resumption and replacement of initialize during an active call.
The current body completes; subsequent construction observes the replacement.

`append_node` is still unsupported. It requires its original method-frame
`block_given?` context and an iterator closure whose bindings can escape through
an overridden `each`. Copying that closure into a bridge would not preserve its
method locals. A larger region needs shared bindings and resumption checkpoints
that cannot replay preceding query-buffer writes. This milestone does not claim
that mechanism is implemented.

## Verification

- **1,359 focused checks:** 912 signature checks in four controls with YJIT
  off/on, 214 original-versus-native constructor checks, 228 GC-through-load
  checks and five default-frontend rejection checks.
- **228 instrumented checks**, including GC through installation, pass with
  ASan heap/global instrumentation and UBSan. CRuby and method LLVM IR remain
  uninstrumented; ASan stack instrumentation and leak checking are disabled.
  This is not full-VM or stack sanitizer coverage.
- Rebuilt preceding paths pass **2,832 chilled-literal**, **437 class/dispatch/
  constant/root**, **492 predicate/cache/retained-context**, and **642 Rails tag**
  checks. Two constructor-composed original Graphlient runs and six preceding
  control runs each pass all **96 upstream examples**.
- Re-auditing the unchanged standalone source corpus retains **353/1,420**
  isolated-method frontend acceptances and **0/245** complete-file builds,
  with no compiler failures. This signature expansion does not imply a broader
  standalone Ruby/Rails compatibility result.

The signature controls cover normal shared roots, individual registered roots,
full Ruby call-site context and weak binding reuse. Tests compare positional
versus keyword Hashes, mixed key types, missing/unknown keywords, interleaved
keyword declarations, immediate defaults, Proc identity, retained caller blocks,
conversion callbacks that replace dispatch, private calls, exceptions, nonlocal
return, break, Fiber suspension and compaction. Instrumentation uses the same
fixture methods and original-body fallback, including keyword errors.

## Complete-query measurements

Upstream remains `ashkan18/graphlient` at
`b311a85d6288e2ddf3a7cf9aeb85139c011382a5`, with unchanged source and dependency
locks. Compiler image:
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`;
Ruby 4.0.7, Prism 1.8.1, LLVM 22.1.3 and musl. The raw reports also record the
runtime dependency image and host. All samples run sequentially on CPU 4.

Three controls rotate through five fresh samples for each query size and JIT
mode, with 10,000 warmups and 60,000 small / 10,000 nested timed queries per
sample: **2.1 million timed queries**. Every timed result is compared to ordinary
Ruby output computed before installing any compiled body. The selective control
combines native indent with the previous shared predicate/ID controls for
`field_args` and `hash_arg`; `directive_args` stays Ruby. The constructor control
adds only the new native initialize body. No HTTP, SQL or GraphQL execution is
included.

Median CPU in microseconds per query:

| JIT / query | Ruby | Selective | + Constructor |
|---|---:|---:|---:|
| off/small | 9.257 | 9.902 | 10.265 |
| off/nested | 149.580 | 144.948 | 148.178 |
| yjit/small | 7.666 | 7.437 | 8.168 |
| yjit/nested | 107.893 | 111.312 | 115.134 |

Constructor YJIT CPU medians exceed Ruby by 6.5% / 6.7%. Small-query ranges are
7.610–8.269 microseconds for constructor, 7.227–7.639 for selective and
7.037–7.759 for Ruby; nested ranges are 107.630–119.836, 107.728–118.371 and
107.462–112.520 respectively. Interpreter-mode medians increase 3.7% / 2.2%
relative to selective. These measurements do not establish an application CPU
win; overlapping ranges and process variation remain visible in the raw data.

| Objects/query | Ruby | Selective | + Constructor |
|---|---:|---:|---:|
| small | 70 | 64 | 65 |
| nested | 986 | 888 | 889 |

The constructor adds one allocation; any remaining reduction relative to Ruby
comes from earlier indent work. YJIT median RSS is 58.360 / 58.171 MB for the
constructor, 58.270 / 57.631 MB for selective and 58.053 / 58.118 MB for Ruby
(decimal). No consistent RAM saving is established.

## Allocation attribution

A separate fresh-process component probe removes query construction and compares
only `Serializer.new`, with GC disabled during a 1,000-call allocation census.
Both JIT modes give the same rounded counts:

| Constructor input | Ruby objects/call | Native objects/call | Extra imemo_cref/call |
|---|---:|---:|---:|
| no block | 4 | 4 | 0 |
| existing Proc | 7 | 8 | 1 |
| literal block | 9 | 10 | 1 |

The census finds exactly 1,000 additional `imemo_cref` objects for 1,000 forwarded
calls, and none for no-block construction. It does not find an additional Proc,
Hash or String for that difference. The call-site `instance_exec` bridge creates
another execution context before Ruby `evaluate` performs its own `instance_eval`.
This reproduces the earlier [context-allocation diagnosis](rails-dispatch.md),
now at a real retained-block boundary. It identifies the allocation, not how much
of the complete-query CPU regression it explains. The probe is not a latency,
process-memory or whole-application performance measurement.

## Next gate

Keep the constructor placement disabled. Measure the allocation/dispatch cost
at the forwarding boundary before widening native bodies further. A prepared
method-frame interface and resumable shared bindings are candidates to compare
against original Ruby and the existing selective control, not presumed wins.
Increasing the number of compiled statements is insufficient by itself.

These commands and reports describe signature milestone `9a6fcf0`; use that
revision to reproduce their fingerprints. The subsequent
[block-dispatch experiment](block-dispatch.md) fixes Proc subclass/singleton
identity at C capture, updates the reference tests and measures corrected entry
controls. Historical measurements are retained unchanged.

After external-corpus/dependency preparation:

```sh
python3 tools/graphlient_constructor.py build
python3 tools/graphlient_constructor.py verify
python3 tools/graphlient_constructor.py benchmark
python3 tools/signature_regression.py
python3 tools/constructor_costs.py
```

Build, verification, timing and regression reports validate their final
source/artifact fingerprints. Archived raw evidence:
[build](results/graphlient-constructor-2026-10-14-build.json),
[verification](results/graphlient-constructor-2026-10-14-verify.json),
[timing](results/graphlient-constructor-2026-10-14-benchmark.json),
[regressions and instrumentation](results/graphlient-constructor-2026-10-14-regression.json),
[allocation census](results/graphlient-constructor-2026-10-14-costs.json),
[preceding-suite verification](results/graphlient-constructor-2026-10-14-literal-verify.json),
and [standalone corpus audit](results/graphlient-constructor-2026-10-14-corpus-audit.json).
