# Virtual Strings through scalar control flow and Rack

Implemented October 2, 2026. Tumbler can now keep a constructed String virtual when its byte length flows through local assignments, arithmetic, comparisons, and bounded scalar branches. The successful path returns an immediate Integer, boolean, or nil without creating the String, a byte buffer, or a Ruby descriptor. A pinned Rack fixture exercises the same kernels within routing, headers, body enumeration, and body closure.

The mixed medium GET/HEAD fixture runs **2.54x faster with YJIT**, allocating **32% fewer total Ruby objects** and **84% less String storage** than the unchanged Ruby source. These are in-process fixture results, not Rails throughput or an application executable. The compiler still produces separate CRuby extension entry points, and Ruby still owns the Rack wrapper.

## Source and native region

`experiments/request_kernels.rb` supplies the original methods to both Ruby and the compiler. For example:

```ruby
def response_cost(title, text)
  header = "<h1>#{title}</h1>"
  body = "<p>#{text}</p>"
  output = header + body
  length = output.bytesize
  budget = length * 2
  if budget > 4096
    budget + 128
  else
    budget + 32
  end
end
```

The [terminal byte-length pass](bytesize-consumer.md) could not optimize the assigned query and scalar consumer above. `compiler/scalar_strings.rb` now tracks virtual construction IDs and local versions alongside a typed scalar graph. An alias retains its original value when another binding is reassigned. Byte-length queries refer to flattened input/literal pieces, which can be reused by several scalar consumers. Every original construction contributes its checks, including dead fragments. Dead scalar statements retain their arithmetic and overflow checkpoints too.

Scalar nodes have Integer, boolean, or nil types. Numeric parameters receive separate immediate-Integer guards. Binary `+`, `-`, `*`, `<`, `<=`, `>`, `>=`, and `==` depend on their public built-in Integer definitions. Ruby truthiness is explicit: Integer zero is true, nil is false, and an otherwise unknown parameter condition uses Ruby's `RTEST`. Branches evaluate only their selected scalar arm. Emission intersects the two arms' computed-value sets at the join, so a value computed only on one path cannot be read uninitialized later.

The analysis remains bounded: 64 statements, 64 atoms before pruning, 64 construction nodes, 16 pieces per construction, 128 scalar nodes, and 16 branches. At least one construction and query are required. Branch arms must produce the same scalar type and contain no String construction or local assignment. Mixed branch return types, String construction in an arm, nested writes, loops, and converting a scalar back to a String stay on the generic path. These are analysis boundaries rather than new syntax restrictions on the existing frontend.

The compiler checks all relevant public Integer and String methods on entry, plus exact String classes without singleton classes, matching nondummy encodings, valid/ASCII code ranges, and the original checked construction sizes. Unknown values, callbacks, changed methods, and incompatible encodings enter the original generic body before effects. Entry checks may conservatively reject an unused branch input; they never invoke that input's Ruby methods themselves. The fallback then evaluates the original selected path.

Checked machine arithmetic and Ruby's narrower immediate-Integer range prevent wraparound. Overflow returns the private bailout sentinel before allocation, callbacks, or a safepoint, and the generic body executes once with arbitrary-precision Integers and normal coercion. The VM lock protects the bounded native region from Ruby method changes after its guards. Root registration is unnecessary for its successful immediate result; String materialization and generic paths retain their existing root handling. Cold input code-range checks can scan bytes, so bounded node count does not imply constant work in input size.

The new plan appears in `ruby-ir.json` under `scalar_strings` and in `manifest.json` under `scalar_string_paths`. `response_cost` has three virtual constructions, one query, and Integer dependency mask 37 (`+`, `*`, `>`). `response_length`, which returns an assigned length, also uses the scalar pass. `response_page` uses the existing deferred pass and allocates one returned String.

## Reuse immutable facts

The rooted literal pool already contains frozen Strings. Build initialization now records each literal's length, encoding, dummy-encoding flag, and code range. Deferred/scalar guards use these immutable facts instead of querying CRuby for each literal on every call. Input Strings are checked each time, and class/method dependencies remain dynamic, including for literals. Invalid or mixed-encoding literals still reject specialization.

The metadata occupies 24 bytes per pool entry on the pinned 64-bit ABI, plus generated literal-index tables. The request kernels have four entries, or 96 bytes of metadata. This trades a small persistent table for less repeated guard work; it is not a memory-reduction measurement. Other concatenation variants currently retain their original guard implementation.

A diagnostic build flag, `TUMBLER_DISABLE_LITERAL_CACHE=1`, emits dynamic metadata lookups instead. `literal_metadata_cache` records the choice in the manifest. Both variants still initialize the pool metadata, isolating the effect of using it during entry checks rather than comparing boot work or table storage. The flag is for experiments, not a promised deployment interface.

Focused measurements use the same source, native image, compiler pipeline, warmed medium inputs, two method bodies, three fresh processes per mode, alternating order, and 3,000,000 calls per sample. Separate allocation tracing records zero Strings and zero String storage for both modes. Both also record zero collections and only 15 instrumentation allocations during timing.

| JIT | Kernel | Dynamic metadata, ms | Cached metadata, ms | Speedup | Dynamic / cached ns per call |
| --- | --- | ---: | ---: | ---: | ---: |
| Off | length | 450.893 | 390.730 | 1.15x | 150.3 / 130.2 |
| Off | cost | 580.732 | 520.496 | 1.12x | 193.6 / 173.5 |
| YJIT | length | 416.027 | 359.343 | 1.16x | 138.7 / 119.8 |
| YJIT | cost | 552.963 | 482.278 | 1.15x | 184.3 / 160.8 |

Raw reports: [JIT disabled](results/literal-guards-off.json) and [YJIT](results/literal-guards-yjit.json). Whole-request timings before caching were close and noisy: medium GET with YJIT was 124.620 ms before and 124.605 ms after; tiny cases sometimes became slower. Those [earlier off](results/request-before-literal-cache-off.json) and [YJIT](results/request-before-literal-cache-yjit.json) reports are retained. Attribute the measured cache benefit to the focused comparison; the overall Rack speedup mainly establishes the combined transformation's benefit relative to the original Ruby source.

## Rack fixture and verification

`experiments/rack_fixture.rb` implements a small application under **Rack 3.2.7**. Routing, environment access, header construction, response arrays, and body lifetime remain Ruby code. Only the three plain kernel methods are compiled. The fixture follows the pinned [Rack interface and body contract](https://github.com/rack/rack/blob/v3.2.7/SPEC.rdoc), and behavior tests wrap each implementation in `Rack::Lint`.

GET `/page` returns the rendered page, `content-length`, and an integer `x-render-cost` header. HEAD computes the same headers and yields an empty body. The caller consumes and closes each response body. Tests also exercise 404/405 routing, bytes and encodings, body closure exactly once, non-String conversion fallback, mixed encodings, changed/private String `+`, earlier byte snapshots across later conversion effects, errors, and compaction. A custom conversion still runs once per original kernel call; the Rack application calls two kernels per successful request.

The native suite passes **13,450 differential and boundary checks**, including new scalar aliases/rebinding, multiple queries, all eight Integer operator dependencies, visibility changes, non-Integer query returns, dead computations, coercion, both overflow boundaries, nested/shared branches, untaken overflow, zero truthiness, lazy inputs, invalid literal metadata, GC stress, and compaction. Twelve dependency probes run in fresh Ruby processes: each first confirms the scalar fast path allocates nothing, then changes one Integer/String method or its visibility and checks the changed result/error. Restoring a redefined built-in does not restore its basic-definition flag; isolation prevents earlier mutations from masking a missing guard. A separate focused check passes 372 cases in each literal-cache mode, covering encodings, conversions, snapshots, and changed/private String operators. The [Rack verification report](results/rack-verification.json) records **718 Rack::Lint and behavior checks**. This is targeted compatibility evidence, not a Ruby conformance suite.

Existing restrictions continue: separate native methods, no transparent method installation, lexical refinements, TracePoint/debugger equivalence, Ractor support, or reflective/backtrace equivalence. ObjectSpace observations, allocation tracing, finalizer timing, and allocation-failure timing are outside the optimized behavior contract. Successful regions have no user callbacks or explicit safepoints. They do not replace CRuby's collector, runtime, or global VM lock.

## Request measurements

The three implementations are the unchanged Ruby kernels, native compilation of those same kernels, and a manual Ruby control. The control uses one flat interpolation for GET and a byte-length sum for HEAD, computing cost from that one result. It applies only to the measured exact plain-String domain and is not a general semantics-preserving rewrite. It avoids the original algorithm's duplicate page construction; the native wrapper still makes two kernel calls.

Each of five scenarios has three fresh processes per implementation with rotating order, 1,000 warmups, full GC before timing, and 50,000 requests. Each implementation occupies first, middle, and last position once per scenario. Concurrency is one and transport is in-process. There is no HTTP parser, socket, network load, template engine, escaping, database, or Rails boot in these measurements. Inputs are already escaped HTML fragments. New environment hashes and duplicated input String wrappers are created on every operation. `dup` can share backing buffers and cached code-range facts; this does not measure unique network input validation.

Timing includes input preparation, routing, both kernels, headers, body iteration, and body closure. Every request has matched clock instrumentation for latency percentiles. `Rack::Lint` is used in verification, not timing. CPU closely follows elapsed time. A separate 1,000-request allocation profile covers the same complete operation and occurs after all timed/RSS measurements. String storage uses `ObjectSpace.memsize_of`, including objects and owned buffers, but not all allocator overhead or C allocations.

Small title/text inputs are 3/7 bytes, with a 26-byte would-be page. Medium inputs are 128/1,024 bytes, producing 1,168 bytes. Mixed alternates GET and HEAD evenly. Checksums cover status, length, cost, and consumed body byte counts, and agree in all 90 final request samples.

Median elapsed milliseconds for 50,000 requests:

| JIT | Scenario | Ruby | Native | Manual Ruby | Ruby / native |
| --- | --- | ---: | ---: | ---: | ---: |
| Off | get_small | 129.744 | 116.305 | 107.937 | 1.12x |
| Off | get_medium | 274.426 | 149.233 | 139.052 | 1.84x |
| Off | head_small | 125.386 | 109.329 | 98.306 | 1.15x |
| Off | head_medium | 260.033 | 107.327 | 98.083 | 2.42x |
| Off | mixed_medium | 280.505 | 129.610 | 120.110 | 2.16x |
| YJIT | get_small | 103.674 | 95.752 | 86.301 | 1.08x |
| YJIT | get_medium | 246.037 | 124.605 | 119.712 | 1.97x |
| YJIT | head_small | 101.353 | 93.226 | 80.658 | 1.09x |
| YJIT | head_medium | 250.810 | 94.714 | 78.400 | 2.65x |
| YJIT | mixed_medium | 268.918 | 105.701 | 97.921 | 2.54x |

Allocation results are identical with both JIT settings. The table subtracts 19 fixed instrumentation objects from each 50,000-call interval before reporting objects per request. String counts/storage come from the separate allocation profile. Cells show **Ruby / native**:

| Scenario | Objects/request | Strings/request | String storage bytes/request |
| --- | ---: | ---: | ---: |
| get_small | 17 / 12 | 10 / 5 | 480 / 240 |
| get_medium | 17 / 12 | 10 / 5 | 5,484 / 1,489 |
| head_small | 17 / 11 | 10 / 4 | 480 / 160 |
| head_medium | 17 / 11 | 10 / 4 | 5,484 / 280 |
| mixed_medium | 17 / 11.5 | 10 / 4.5 | 5,484 / 884.5 |

Native GET removes 29.4% of total objects, HEAD 35.3%, and mixed 32.4%. Medium String storage declines by 72.8%, 94.9%, and 83.9%, respectively. The allocation-efficient manual control has the same object and String counts; its medium GET storage is 1,490 bytes and mixed storage 885 bytes per request. Header number conversion and the surrounding Ruby request machinery still allocate even when a native scalar kernel allocates nothing.

YJIT process memory and p99 measurements, again **Ruby / native**:

| Scenario | RSS before, MiB | Peak RSS, MiB | Operation p99, microseconds |
| --- | ---: | ---: | ---: |
| get_small | 16.30 / 16.15 | 16.75 / 16.46 | 5.90 / 5.97 |
| get_medium | 16.52 / 16.22 | 21.75 / 16.88 | 12.15 / 7.21 |
| head_small | 16.22 / 16.18 | 16.56 / 16.47 | 5.92 / 5.71 |
| head_medium | 16.49 / 16.30 | 21.82 / 16.48 | 11.42 / 6.07 |
| mixed_medium | 16.65 / 16.32 | 21.78 / 17.00 | 11.44 / 6.70 |

Medium fixture memory pressure falls, while tiny-case peaks change little and tiny GET p99 is slightly worse. Peak RSS includes process startup and warmup, is captured before allocation tracing, and depends on differing process baselines. These percentiles measure instrumented in-process operations, not network latency at a sustainable load. They do not establish Rails RAM savings or a production concurrency limit.

Fewer allocations do **not** guarantee fewer collections. With YJIT, medium GET allocates fewer objects but records 92 collections instead of 53; GC time still falls from 58.825 to 24.016 ms. Medium HEAD records 61 versus 53, with GC time falling from 60.323 to 16.546 ms. Heap and malloc heuristics are a possible explanation, not a diagnosis from this experiment. Measure GC time, bytes, and RSS alongside collection count.

Raw final reports: [JIT disabled](results/request-off.json) and [YJIT](results/request-yjit.json). An audit recomputed medians and checked all source checksums, runtime flags, manifest cache choices, return checksums, allocation counts, and focused zero-allocation results before preserving the reports.

## Environment and reproduction

CRuby 4.0.7 (`2026-09-15 revision 229531a6cf`), Prism 1.8.1, Clang/LLVM 22.1.3, x86-64 Linux/musl, AMD Ryzen 5 5600X, Linux 7.0.0. No CPU pinning. Measurements were taken October 2 local time (America/Chicago); recorded UTC timestamps are October 3.

The native development image is `sha256:5f9fcfbd6bc4e38213b772aaf38e3f1b4265e366254f4f70f98f2c9f5fd4b47c`. `Dockerfile.rack` extends it with the pinned Rack gem. The measured Rack image is `sha256:408645ac3822092e36ba439c12e8cda34a8b8a447ebc4f8b69fb39410ede0d7e`. Image rebuilding resolves compiler package repositories, so the actual versions and image IDs remain part of each report. No host Ruby, LLVM, or Rack installation is required.

Compilation/tests/measurements run with networking disabled, a read-only root filesystem, a writable project mount, 128 MiB temporary filesystem, 1 GiB memory limit, and 128-process limit. The input kernel SHA-256 is `88562464f8d3aaa6a2caf8556d4ff0336011ba5111ff2998c3f2734c117f65e0`.

```sh
python3 tools/native.py image
python3 tools/native.py verify
python3 tools/native.py rack-image
python3 tools/native.py rack-verify --output build/rack
python3 tools/native.py request --output build/rack
python3 tools/native.py request --output build/rack --jit yjit
python3 tools/native.py literal-guards --output build/literal-guards
python3 tools/native.py literal-guards --output build/literal-guards --jit yjit
```

`rack-verify` builds the kernels before testing. `request` uses that artifact. `literal-guards` builds both cache modes automatically before measuring. Local reports go to the ignored `benchmarks/results/`; selected reports above are retained under `docs/results/`.

## What the result suggests

The compiler can remove an entire representation when downstream code consumes only scalar facts, while retaining original failure checkpoints. The same reasoning also distinguishes facts that can be cached forever from mutable assumptions that still need guards. These implemented transformations lower fixture CPU and allocation pressure without changing Ruby syntax.

The manual Ruby control remains faster on every request scenario, especially tiny requests and HEAD. This establishes room beyond allocation removal. Sharing work across the two kernel calls and fusing several consumers in a caller are concrete next experiments; the measurements alone do not attribute the remaining gap to one guard or call cost. Those transformations need method-call dependency checks and explicit effects, not simply observed profiles. General Rack wrapper compilation, path-specific String state, callback snapshots/continuations, an embedded server, and a Rails compatibility corpus remain future work.
