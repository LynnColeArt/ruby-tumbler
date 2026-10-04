# Removing Ruby execution-context bridges

The production HTTP control exposed a compiler cost: compiling Ruby control flow
still allocated internal VM objects on every bridged call. Tumbler now dispatches
eligible sends through CRuby's C APIs, checking current visibility and retaining
the Ruby execution-context bridge for cases that need it. This experiment changes
the dispatch mechanism, without specializing receiver types or caching a callee.

The allocation improvement is consistent. CPU remains noisier, and this selected
native Rails slice still does not beat ordinary Ruby/YJIT or save process RAM.
The subsequent [lexical/entry experiment](rails-entry.md) removes the remaining
constant context records and measures frame-root entry costs. This report retains
the dispatch milestone's original controls and measurements.

## Implementation and compatibility

The class frontend records receiver form, method ID, positional count, and literal
keyword keys. Receiver and argument expressions still execute once, in their
original order, into registered VALUE slots. Ordinary explicit-receiver sends
use `rb_funcallv_public_kw` only when the current method is public. Implicit and
literal-`self` sends may call an existing private/protected method through
`rb_funcallv_kw`. Arbitrary expressions equal to self retain explicit visibility.

The guard reads CRuby's method table through `rb_method_boundp`; it never calls
application `respond_to?` or `respond_to_missing?`. There is no cached method
target. Redefinition, prepend, inheritance, singleton methods, and visibility
changes are therefore checked on subsequent sends. A keyword Hash is constructed
with the keyword flag preserved; positional Hashes retain their positional role.
Visibility is checked again after keyword allocation. Missing methods and
nonpublic explicit sends use the original call-site Proc with the real Ruby self,
preserving protected access and `method_missing` call flags.

Bare missing calls retain their original syntax: `unknown` and `unknown()` have
different error semantics. The earlier bridge reconstructed both with parentheses;
the new differential test caught and corrected that issue in both dispatch modes.

Lexical constants retain their bridges. Calls named `nesting`, `constants`,
`class_eval`, `module_eval`, `instance_eval`, and `instance_exec` also retain Ruby
context. General caller-frame reflection, refinements, and indirect aliases of
context-sensitive core APIs are outside this prototype's compatibility contract;
the name filter is not a proof of arbitrary callee effects. Existing unsupported
bodies and [class-path restrictions](rails-class-path.md) still apply. This needs
effect-aware/runtime-supported integration before a general Ruby compatibility
claim. Tracing, backtrace/source-location transparency, and GC/finalizer allocation
timing remain outside the tested contract.

The [CRuby implementations](https://github.com/ruby/ruby/blob/master/vm_eval.c)
distinguish public and functional sends; the
[method-table probe](https://github.com/ruby/ruby/blob/master/vm_method.c) has
version-specific flags. Its installed header calls that probe deprecated and
leaves the flags undocumented. The new dispatch path does not use private ELF
offsets, but still targets the pinned CRuby 4.0.7 ABI. SafeBuffer fusion retains
its earlier optional, checked ELF adapter. Disabling that adapter leaves direct
dispatch working and selects generic String construction.

`TUMBLER_DIRECT_CALLS=0` builds the execution-context control. The class compiler
enables guarded direct dispatch by default. Both keep the original Ruby call-site
Procs loaded, so this change does not establish a smaller deployment image.

## Isolated allocation attribution

The probe uses the same captured `UnboundMethod#bind_call` driver and argument
Array for ordinary Ruby and both native modes. Each method warms 2,000 calls and
times 100,000 calls, with three fresh processes per mode and rotated order, both
with YJIT and without it. A separate, untimed 5,000-call census disables GC briefly
to count retained internal VM objects. It is not a process-memory benchmark.

| Probe | Ruby objects/call | Context objects/call | Direct objects/call |
|---|---:|---:|---:|
| explicit | 0.00 | 1.00 | 0.00 |
| implicit | 0.00 | 1.00 | 0.00 |
| literal_self | 0.00 | 1.00 | 0.00 |
| keyword | 0.00 | 2.00 | 1.00 |
| zero | 0.00 | 1.00 | 0.00 |
| nesting | 1.00 | 3.00 | 3.00 |

The same allocation counts hold with JIT off. Tiny first-probe bookkeeping
below 0.0001 objects/call is rounded away in this table. The census finds exactly
**5,000 `imemo_cref` records per 5,000 context-bridged ordinary calls**, and zero
with direct dispatch. The lexical `nesting` probe keeps its two context calls
(constant lookup plus `Module.nesting`) and 10,000 such records in both native
modes. This attributes the saved objects to execution-context creation rather than
assuming that every allocation was an argument Array.

Keyword calls still create a Hash in the native C dispatcher. Implicit/self probes
also call a compiled fixture callee, so their CPU results include both native
entries. The isolated CPU figures do not predict application throughput.

## Verification

**640 focused checks** pass: the earlier 506 class/tag/ELF checks and 67 dispatch
checks in each of the context and direct modes. Dispatch cases cover private and
protected access, receiver identity, keywords versus positional Hashes, bare versus
parenthesized missing calls, overridden `method_missing`, method removal,
redefinition, aliases, inheritance, prepend, singleton visibility, effects in
arguments that change visibility, raising arguments, compacting/stress GC,
lexical-context APIs, incoming blocks, and nonlocal exits across native frames.
Path counters verify that intended direct/fallback paths execute.

The original application suite passes **12 tests / 48 assertions** with the exact
direct controller/fused-tag binaries. Four production HTTP modes pass 56 checks;
all 48 timing samples repeat those 14 checks, for another 672 checks. Normalized
index/detail SHA-256 values match across every mode and runtime setting. No
application fixes or lockfile changes were needed. A fresh rebuild reproduces
the hashes of the five measured production extensions.

## Matched production HTTP results

The unchanged MIT [store fixture](https://github.com/mfmfuyu/store/tree/32aa59370d4dd010ee2a5e21beea12adfc2bc9c4)
uses Rails 8.1.2, SQLite 2.9.0, CRuby 4.0.7, and Puma 7.1.0. The compiler image,
Prism 1.8.1, LLVM/Clang 22.1.3, runtime ABI, app commit/lockfile, and binary/source
hashes are recorded in the evidence. Host: AMD Ryzen 5 5600X, Linux
7.0.0-38-generic, x86_64, without CPU pinning.

The production harness is unchanged apart from selecting the new units: prebuilt
assets, isolated 100-product database, no loaded development/test gems, Puma over
container-local HTTP/1.1 keep-alive, and a separate client process. Each fresh
sample performs 14 functional checks, warms 200 requests, then offers 500 mixed
index/detail requests at **250 requests/second**. Four balanced fresh-process
repetitions per mode cover YJIT at client concurrency one/four and JIT-off at one:
**48 samples / 24,000 timed HTTP requests**. Docker uses a read-only root and
runtime project mount, a 256 MiB tmpfs, 1 GiB memory limit, and 128-process limit.

Modes: **Ruby** is the unchanged application; **context** compiles the controller
and fused tag with direct dispatch disabled; **direct** compiles both with direct
dispatch but generic String construction; **fused-direct** adds guarded SafeBuffer
fusion to the direct path. Compare context with fused-direct to isolate dispatch;
compare direct with fused-direct to isolate fusion. Medians below use four samples
per cell; CPU is server process milliseconds per 500 requests.

| JIT / clients | Mode | CPU ms | Objects/request | After-GC RSS MiB | Scheduled p95 / p99 ms |
|---|---|---:|---:|---:|---:|
| yjit / 1 | ruby | 823.2 | 2683.4 | 140.71 | 11.05 / 17.21 |
| yjit / 1 | context | 948.8 | 2962.7 | 141.16 | 14.59 / 20.28 |
| yjit / 1 | direct | 899.8 | 2797.1 | 141.02 | 12.04 / 18.57 |
| yjit / 1 | fused-direct | 924.4 | 2742.8 | 141.43 | 11.13 / 18.31 |
| off / 1 | ruby | 1207.0 | 2679.2 | 115.57 | 10.74 / 19.06 |
| off / 1 | context | 1345.7 | 2958.8 | 115.83 | 15.41 / 24.43 |
| off / 1 | direct | 1293.4 | 2793.4 | 115.85 | 13.63 / 22.85 |
| off / 1 | fused-direct | 1303.1 | 2738.9 | 115.81 | 4.71 / 16.89 |
| yjit / 4 | ruby | 885.9 | 2683.4 | 141.05 | 11.13 / 19.16 |
| yjit / 4 | context | 961.2 | 2962.9 | 141.36 | 11.26 / 21.35 |
| yjit / 4 | direct | 924.5 | 2797.5 | 141.11 | 11.42 / 20.23 |
| yjit / 4 | fused-direct | 974.2 | 2743.0 | 141.57 | 11.17 / 19.36 |

Dispatch removes **219.94–219.99 objects/request (about 7.4%)** versus the
context/fused control across all three matrices. For YJIT at one client, the
allocation overhead above Ruby falls from **10.4% to 2.2%**. In each 500-request
fused-tag batch, context calls fall from **163,500 to 54,500**, with **109,000**
sends dispatched directly and the same **27,250** fusions. There are zero fusion
fallbacks in these steady-state samples. These tag counters do not include the
separately installed controller unit.

The controlled dispatch CPU medians change by **−2.6%, −3.2%, and +1.4%** for
YJIT/one client, JIT-off/one, and YJIT/four respectively. That is not a consistent
CPU win. The complete fused-direct path still uses **12.3%, 8.0%, and 10.0% more
CPU than Ruby** in those matrices, and there is no RSS saving. Its allocations
remain about 2.2% above ordinary Ruby in each matrix.

Adding SafeBuffer fusion to direct dispatch removes another **54.4–54.5
objects/request (about 1.9%)**, but its CPU medians are 0.8–5.4% higher than the
direct/generic construction control. Fusion remains an explicitly selected
allocation experiment. Eliminating heap work does not automatically overcome
lookup guards and native-entry costs.

Production extension sizes include the native bodies and runtime helpers:

| Unit | Bytes |
|---|---:|
| controller-context | 31,856 |
| controller-direct | 34,920 |
| tag-context | 30,896 |
| tag-direct | 27,416 |
| tag-fused-direct | 32,168 |

The controller/direct plus tag/fused-direct extensions total **67,088 bytes**,
**4,336 bytes (6.9%)** above the context/fused pair. CRuby, gems, source, and
call-site Procs are still loaded; these sizes do not describe an application binary.

Scheduled p95/p99 include dispatch lateness; service latency and lateness are
recorded separately. The short fixed-rate burst is not a maximum-throughput or
long-term retention experiment. Four unpinned repetitions with overlapping CPU
ranges cannot establish a small CPU win. Raw samples and ranges are preserved in
[the audit](results/rails-dispatch-audit.json).

The remaining tag context calls are its two lexical constants. Removing those
requires a separate lexical-lookup proof and mutation/autoload fallback. Native
root registration and SafeBuffer guard costs also remain candidates to measure;
this experiment does not establish their individual CPU shares. Keep those next
experiments separate from dispatch so the controls can attribute each effect.

## Reproduce

Prepare the pinned compiler image and production fixture using the
[class-path instructions](rails-class-path.md), then run:

```sh
python3 tools/rails_dispatch.py build
python3 tools/rails_dispatch.py semantic-check
python3 tools/rails_milestone.py build
python3 tools/rails_milestone.py semantic-check
python3 tools/rails_dispatch.py upstream-test
python3 tools/rails_dispatch.py isolate --jit yjit --repeat 3
python3 tools/rails_dispatch.py isolate --jit off --repeat 3
python3 tools/rails_dispatch.py verify --jit yjit --concurrency 1
python3 tools/rails_dispatch.py benchmark --jit yjit --concurrency 1 --repeat 4
python3 tools/rails_dispatch.py benchmark --jit off --concurrency 1 --repeat 4
python3 tools/rails_dispatch.py benchmark --jit yjit --concurrency 4 --repeat 4
python3 tools/rails_dispatch.py build
python3 tools/rails_dispatch_audit.py
```

Run the timing matrices without concurrent test/build workloads. Results go to
ignored `benchmarks/results/`; the audit checks current source/binary hashes,
functional content, balanced order, and expected active-path counters before
copying selected evidence into `docs/results/rails-dispatch-*.json`.
