# Guarded call fusion and response graphs

Implemented October 3, 2026. Tumbler can inline bounded calls between compiled Ruby methods under method-identity guards, share virtual String lengths across those calls, and materialize nested response Arrays and Hashes at the boundary. The implementation still emits a CRuby extension. Ruby owns routing, environment access, body enumeration, and body closure.

The main result is a new optimization boundary: callers can consume facts from several methods without constructing their intermediate Strings or repeating every callee's guards. A String-returning helper followed by `bytesize` can now allocate no heap objects. This does not imply every larger request becomes faster; the controls below expose costs that remain outside the region.

## Source and transformation

The original three methods in `experiments/request_kernels.rb` are unchanged. `experiments/request_calls.rb` supplies ordinary Ruby callers, including:

```ruby
def response_rack_head(title, text)
  cost = response_cost(title, text)
  length = response_length(title, text)
  headers = { 'content-type' => 'text/html; charset=utf-8',
              'content-length' => length.to_s, 'x-render-cost' => cost.to_s }
  [200, headers, []]
end
```

The build script joins those source files into one compilation unit; it does not rewrite the caller or kernels. The same joined source is evaluated for the Ruby control. A generic native control disables only call fusion with `TUMBLER_DISABLE_CALL_FUSION=1`; its kernels retain their existing scalar/deferred optimizations.

`compiler/call_fusion.rb` extends the scalar pass with bounded same-receiver inlining. Parameters bind to the caller's virtual String/scalar values, local versions remain distinct, and transitive callee dependencies accumulate. Two queries with the same ordered byte pieces share one checked length. Six original String construction points remain in the response graph, while three distinct size checks cover their identical pure facts. The analysis retains dead construction and arithmetic checkpoints; evaluating an unused argument can still raise.

After every guard and checked scalar computation succeeds, a separate materialization phase creates the returned object graph. GET creates one page String, two decimal header Strings, one Hash, a chunks Array, and the outer response Array: six objects inside this kernel. HEAD creates five, with no page String. There are no heap-allocated virtual descriptors. Aliases reuse their original construction IDs, while separate String constructions and decimal conversions remain separate objects even when their bytes agree. Borrowed inputs retain identity, and frozen literals use the rooted pool.

The return graph supports Arrays, Hashes with frozen literal String keys, immediate scalar fields, virtual String fields, and guarded immediate-Integer decimal conversion. Integer `to_s` must retain its public built-in definition. Hash literals use the runtime's insertion API, matching literal behavior even when Ruby `Hash#[]=` is overridden. Dynamic keys stay generic because `hash` and `eql?` can run user code. Returned frozen literals are already owned, immutable, and rooted; they are read directly from the pool rather than revalidated as dynamic inputs. Literals participating in String construction still contribute their encoding/size checks.

Arrays/Hashes/decimal values may alias and nest in the caller, but callee parameters and inlined return values currently must be String plans or scalars. At least one String construction and length query are required. Calls inside conditional arms, recursive call graphs, arity mismatches, unknown callees, and richer effects stay on the generic native body. Analysis allows at most 16 calls, eight active method frames including the root, and 64 aggregate/decimal nodes, alongside the scalar pass's existing bounds. Traversal memoizes shared graph nodes rather than expanding aliases exponentially.

The frontend also supports bounded same-receiver calls, `self`, Array and Hash literals, and explicit zero-argument `to_s` on the generic path. Literals/calls allow at most 16 elements, pairs, or arguments; splats and blocks remain unsupported. Bare zero-argument calls require parentheses in this experiment, avoiding a silent change from Ruby's variable-call `NameError` behavior to ordinary send `NoMethodError`. Frame-dependent calls such as `binding`, `eval`, and `__method__` produce diagnostics. These are explicit prototype boundaries, not changes to Ruby syntax in the proposed application compiler.

## Dynamic lookup and fallback

Each original call remains explicit in the generic IR. The generic bridge dispatches it afresh through CRuby, with the actual receiver and left-to-right rooted argument snapshots. Implicit/literal-self calls retain private/protected access. Conversion in an earlier call can mutate an input or replace a later method; fallback then observes that change exactly once, without restarting earlier effects.

The fused entry requires the original module receiver and unchanged lookup results for every transitive callee. Replacement, removal, `undef`, and `prepend` change lookup and select the original body. An unrelated added method leaves fusion enabled. Copies of the native receiver use generic dispatch. Public built-in String/Integer dependency checks, immediate-Integer checks, encoding checks, and checked arithmetic remain dynamic. Any failed check returns the private bailout sentinel before materialization or callbacks, and the original generic body runs once. Successful scalar work runs under CRuby's VM lock; materialization retains explicit volatile stack roots through allocation and compaction.

The runtime adapter is experimental and pinned to the tested Linux ELF library. CRuby does not export the lookup function used here. The compiler records `rb_method_entry` from the unstripped symbol table, the exported `rb_method_boundp` anchor, a linker build ID, and the library SHA-256. At load time, `runtime/method_lookup.c` checks the loaded library's anchor, build ID, and executable segment before calling the private function. It treats method entries as opaque identities and does not read their VM struct layout.

Captured entries are VM-managed objects, so registered roots pin the snapshots and prevent an old pointer being freed/reused after redefinition. A custom `singleton_method_added` hook disables capture: it could replace a definition during installation. Missing symbols or a mismatched loaded build leave call fusion inactive and retain the generic path. `TUMBLER_LOOKUP_BUILD_ID_FOR_TEST` exists only to exercise this failure case. The linker ID is an ABI compatibility pin, not an authenticity check. A supported adapter in an embedded/runtime build is the intended replacement for this private-symbol experiment.

The module, pooled literals, and captured method entries remain rooted for the extension's lifetime. This adds persistent metadata; it is not an application RAM reduction. Separate native entry points remain the compatibility boundary. Refinements, TracePoint/debugger/backtrace equivalence, allocation observations, finalizers, allocation-failure timing, Ractors, and transparent method replacement are not supported. Pure object materialization may occur in a different allocation order. Generic recursion is tested only at shallow depth and uses C frames, so identical stack-exhaustion timing is not claimed. No collector, GVL, server, or Rails runtime has been replaced.

## Verification

The existing native suite passes **13,450** differential and boundary checks after the new frontend/runtime bridge. The call suite passes **2,716**, and the response graph fixture passes **718** `Rack::Lint` and behavior checks. Targeted checks cover:

- Bytes, encoding, mutability, class, aliases, and nested graph identity; randomized invalid and mixed encodings.
- Checked integer boundaries, Bignum fallback, unused scalar arguments, dead aggregate computations, and dead decimal conversions.
- Left-to-right argument snapshots, actual receiver identity, exceptions through native frames, GC stress, automatic compaction, and dynamic Hash-key callbacks.
- Transitive lookup changes, private/protected self calls, `method_missing`, prepend, replacement during conversion, and custom installation hooks.
- Changed/private/protected/non-String Integer `to_s` and overridden Hash/String key methods in isolated VMs.
- Exact analysis limits for call count, depth, aggregate count, heavily shared array graphs, and frontend diagnostics.
- Unrelated method additions retaining a zero-allocation path; a deliberately mismatched ELF ID disabling it.

The Rack checks cover GET/HEAD output, status/headers/body agreement with Ruby, body closure once, routing errors, conversion effects, changed/private String operators, fallback exceptions, and compaction. Restoring a redefined built-in does not restore its VM basic-definition flag; isolated dependency probes avoid masking missing guards with a prior fallback.

Reports: [call verification](results/call-verification.json) and [Rack graph verification](results/rack-call-verification.json). This is targeted compatibility evidence, not a Ruby or Rails conformance suite.

## Measurement design and the boundary lesson

Six implementations run for five scenarios: unchanged Ruby kernels with the original wrapper, native kernels with that wrapper, a manual Ruby algorithm control, the new response graph in Ruby, generic native compilation of that exact graph, and fused native compilation of that graph. The Ruby manual control uses a flat GET interpolation or a HEAD byte-length sum and shares its length with cost calculation; it is equivalent only for the measured plain-String domain.

Each scenario has six fresh processes per implementation, with rotating order so every implementation occupies each position once. There are 1,000 warmups and 50,000 complete operations per sample; 180 samples per JIT setting. Timings include fresh environment hashes, duplicated input String wrappers, routing, headers, body consumption, and closure. Every operation uses matched clock instrumentation. Allocation tracing runs separately for 1,000 operations after timing/RSS; String storage is `ObjectSpace.memsize_of`, not all allocator or C storage. `dup` can share buffers and cached encoding facts. Concurrency is one and transport is in-process; lint is outside timing. There is no HTTP parser/socket, unique network input validation, template engine, escaping, database, or Rails boot.

An earlier boundary returned `[page, length, cost]` and then built the actual response in Ruby. Its [YJIT report](results/request-fusion-packets-yjit.json) shows 1.24–1.39x versus generic compilation of those calls, but one extra Array per request and little gain versus the earlier native fixture. Returning the final response graph removes that allocation. The benefit depends on where objects escape; inlining alone does not guarantee a request-level win.

Median elapsed milliseconds for 50,000 complete requests:

| JIT | Scenario | Earlier Ruby | Earlier native | Manual Ruby | Graph Ruby | Generic graph | Fused graph | Generic / fused |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Off | get_small | 131.029 | 118.414 | 109.036 | 134.735 | 167.684 | 116.929 | 1.43x |
| Off | get_medium | 276.110 | 145.830 | 142.160 | 274.808 | 188.599 | 144.162 | 1.31x |
| Off | head_small | 124.433 | 111.924 | 99.801 | 127.830 | 150.351 | 109.280 | 1.38x |
| Off | head_medium | 267.561 | 110.844 | 97.218 | 271.671 | 151.677 | 108.155 | 1.40x |
| Off | mixed_medium | 278.227 | 130.685 | 119.615 | 272.268 | 176.012 | 129.282 | 1.36x |
| YJIT | get_small | 103.445 | 95.044 | 87.303 | 104.625 | 138.980 | 94.648 | 1.47x |
| YJIT | get_medium | 248.477 | 127.309 | 114.714 | 252.089 | 172.584 | 128.073 | 1.35x |
| YJIT | head_small | 102.090 | 90.914 | 81.361 | 105.616 | 133.071 | 91.528 | 1.45x |
| YJIT | head_medium | 251.152 | 92.561 | 82.730 | 244.934 | 130.421 | 90.253 | 1.45x |
| YJIT | mixed_medium | 240.027 | 106.676 | 95.867 | 259.106 | 152.289 | 107.202 | 1.42x |

With YJIT, fusion runs **1.35–1.47x faster than generic compilation of the identical graph**. Medium mixed requests run **2.42x faster than that graph in Ruby**, or **2.24x versus the earlier Ruby fixture**. Fused and earlier-native request medians are close: medium GET and mixed are slightly slower, while medium HEAD is about 2.5% faster. These small differences do not establish a consistent improvement over the earlier native fixture. The manual Ruby control remains faster on every scenario.

Allocation/storage results agree across both JIT modes. The table subtracts the fixed 19 timing instrumentation objects before computing objects/request; String counts/storage use the separate allocation profile. Cells show **graph Ruby / fused graph**:

| Scenario | Objects/request | Strings/request | String storage bytes/request |
| --- | ---: | ---: | ---: |
| get_small | 17 / 12 | 10 / 5 | 480.0 / 240.0 |
| get_medium | 17 / 12 | 10 / 5 | 5,484.0 / 1,489.0 |
| head_small | 17 / 11 | 10 / 4 | 480.0 / 160.0 |
| head_medium | 17 / 11 | 10 / 4 | 5,484.0 / 280.0 |
| mixed_medium | 17 / 11.5 | 10 / 4.5 | 5,484.0 / 884.5 |

Medium mixed requests allocate **32.4% fewer total objects** and **83.9% less String storage** than the Ruby graph. The earlier native and generic graph controls have those same counts. The removed intermediate packet was a real extra allocation; widening the boundary restores the earlier native allocation rate.

YJIT process and latency results, **graph Ruby / fused graph**:

| Scenario | Peak RSS, MiB | Operation p99, microseconds | GC time, ms |
| --- | ---: | ---: | ---: |
| get_small | 16.49 / 16.56 | 6.41 / 5.49 | 19.586 / 16.026 |
| get_medium | 21.75 / 16.97 | 11.35 / 7.62 | 59.656 / 26.065 |
| head_small | 16.49 / 16.64 | 6.38 / 5.74 | 19.510 / 15.761 |
| head_medium | 21.75 / 16.49 | 11.54 / 5.38 | 57.697 / 15.195 |
| mixed_medium | 21.76 / 16.95 | 11.16 / 6.88 | 61.648 / 20.318 |

The final audit recomputed every median, checked 360 matching return checksums, source hashes, runtime/JIT flags, build image IDs, artifact mode, and compiler cache settings. Six repetitions cover each implementation at each execution position.

The full request's fused object counts and String storage match the earlier native fixture. Allocation removal relative to Ruby comes primarily from the previously implemented virtual String passes; call fusion does not establish a new reduction beyond that baseline. The generic graph control also retains those per-kernel passes and has the same allocation counts, allowing its comparison to isolate CPU overhead within this compilation strategy.

RSS remains a whole-process measurement including startup/warmup, extension metadata, and differing baselines. In-process p99 values are instrumented operation percentiles, not sustainable network latency. Collection counts need not fall with allocated objects; GC time and bytes are reported alongside them. No fixture result establishes Rails throughput or application RAM savings.

Raw final reports: [JIT disabled](results/request-fusion-off.json) and [YJIT](results/request-fusion-yjit.json). The earlier graph measurements before removing returned-literal checks are preserved as [off](results/request-fusion-before-output-literals-off.json) and [YJIT](results/request-fusion-before-output-literals-yjit.json). They are historical whole-request measurements, not an isolated attribution of speed to those literal checks.

## Environment and reproduction

CRuby 4.0.7 (`2026-09-15 revision 229531a6cf`), Prism 1.8.1, Clang/LLVM 22.1.3, Rack 3.2.7, x86-64 Linux/musl, AMD Ryzen 5 5600X, Linux 7.0.0. No CPU pinning. Measured October 3 local time (America/Chicago), with UTC timestamps in every sample. Network disabled, read-only container root, writable project mount, 128 MiB temporary filesystem, 1 GiB memory, and 128-process limit. No host toolchain installation.

Native image: `sha256:5f9fcfbd6bc4e38213b772aaf38e3f1b4265e366254f4f70f98f2c9f5fd4b47c`. Rack image: `sha256:408645ac3822092e36ba439c12e8cda34a8b8a447ebc4f8b69fb39410ede0d7e`. Actual images and tool versions are recorded, since rebuilding can resolve different compiler packages.

Runtime library SHA-256: `99a0f56297c9b5f39b0fc75119e74842e49685a370aaa9acaa5399cb51d675f0`. ELF build ID: `60b2a06380df9b7f6f3cf63712fcf9c9b0fb289d`. Symbol offsets: `rb_method_entry` = 3,700,176; `rb_method_boundp` = 3,701,040. These are measurements of the pinned binary, not a stable upstream ABI. The upstream [method lookup implementation](https://github.com/ruby/ruby/blob/master/vm_method.c) explains the design, but master is not proof of this exact binary's ABI.

Kernel source SHA-256 remains `88562464f8d3aaa6a2caf8556d4ff0336011ba5111ff2998c3f2734c117f65e0`. Joined source SHA-256: `84bdda2c138f922a8528ec20eaad05b30782ba165ee6b6dc208e6832e478dc97`. The build joins original files without transformations. Manifests and full Ruby IR retain the source and dependency graph.

```sh
python3 tools/native.py verify
python3 tools/native.py calls-verify --output build/call-tests
python3 tools/native.py rack-calls-verify --output build/rack-calls
python3 tools/native.py request-fusion --output build/request-fusion
python3 tools/native.py request-fusion --output build/request-fusion --jit yjit
```

Build the native and Rack images first if absent. `request-fusion` builds fused/generic artifacts automatically, then measures all controls. Reports go to ignored `benchmarks/results/`; selected evidence is preserved above.

The next useful boundary is control-flow-sensitive effects: prove what can remain virtual across selected paths, and preserve snapshots or resume after a callback once effects have happened. The current bounded pure region is a prerequisite for that work. A proper runtime lookup adapter, broader Rack compilation, matched network-load measurements, and a locked Rails slice remain separate milestones.
