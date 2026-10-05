# Choosing the execution boundary for a Rails tag producer

This follows the [unchanged-template milestone](template-sinks.md). Its consumed
link region saved allocations but increased complete-request CPU. The next
experiment keeps the reviewed tag producer's effectful prefix in Ruby and sends
its converted interpolation fragments to the existing native consumer.

## What the profiles established

The production CPU profile attributes the largest visible added rendering cost
to the compiled content-tag path. StackProf's postponed sampling cannot attribute
every native guard accurately: interrupted C work can appear under its Ruby
caller. A second probe therefore instruments a **copy** of the generated C unit,
timing producer calls, Ruby bridges, helper lookup, constructor guards, consumer
guards, and the complete terminal sink. Deployment binaries contain no clocks.

In a 200,000-link, small-name/href diagnostic fixture, the old producer performs
six bridges per tag: four ordinary sends and two lexical-constant Proc calls.
Their combined inclusive duration exceeds the constructor and consumer guard
durations. These measurements include clock overhead and nested durations;
they identify an investigation target, not an application speedup or a precise
decomposition of CPU time. In particular, bridge time includes the Ruby helper
work it invokes.

The alternate prefix eliminates those six bridges in the selected region. It
also avoids the native frame's root-list entry and ensure wrapper. Ruby's VM
roots the prefix locals and arguments instead. Other page tags still use the
existing compiled public producer: the measured index has four such calls per
request, so zero whole-request bridge/root counts would be an incorrect check.

## Implemented transformation and proofs

Build-time Prism analysis clones the pinned Rails 8.1.2
`TagBuilder#content_tag_string` body into a private compiler module included in
TagBuilder. The copied body retains its original lexical module/class scope,
frozen literals, `tag_options`, `present?`, escaping, and callback order. This is
VM-executed Ruby, eligible for ordinary YJIT compilation; it is not a new native
producer or an application executable.

The final interpolation becomes nine arguments to `append_tag_parts`. Each
embedded expression passes through `tag_piece`, which uses CRuby's
`rb_obj_as_string`, preserving interpolation conversion semantics. Expressions
and conversions execute from left to right, including both conversions of the
tag name. A later callback can mutate an earlier converted String: its live
bytes are read at the terminal checkpoint, as in the original interpolation.
`PRE_CONTENT_STRINGS[name]` and `ERB::Util` remain live lexical lookups at their
original positions. No lookup result is cached across callbacks.

The entry still checks the current public producer and exact builder class.
Changes use the current producer and real append. The private compiler-prefix
entry is separately guarded; an override or collision invokes the captured
original prefix rather than the application's unrelated private method. A
producer redefinition during an active prefix affects the next invocation;
the executing body finishes once.

After every conversion, the existing sink rechecks constructor/safety behavior,
the actual consumer alias and visibility, raw-buffer identity/class/frozen state,
encoding, lengths, and aliasing. A failed check materializes the already converted
fragments and invokes the real current consumer without replaying the prefix.
Argument type and arity checks also protect the fragment API. The complete
template's existing discard proof remains necessary.

The four-prefix/native-producer plan stays supported. The five-prefix plan is
explicitly selected with `--producer ruby`; both remain opt-in. A cost decision
must choose an execution boundary using complete requests, rather than assume
that moving every Ruby helper into native code is profitable.

## Verification and matched HTTP results

The candidate passes **8,018 focused and regression checks**, including both JIT
modes, four-client concurrency, producer/consumer redefinition, private-prefix
collisions, live lexical-constant changes, mutation of earlier converted pieces,
GC stress/compaction, and the shared class/semantic/Rails corpus. Both upstream
suite invocations pass 12 tests / 48 assertions. The three HTTP verification runs
add 168 functional assertions.

Final timing covers **16,000 HTTP requests** in 32 fresh processes: four balanced
repetitions of four modes, in each JIT configuration. Each sample has 500 warmup
and 500 timed requests, 100 products, one client, and 50 offered requests/second.
Server CPU 4 and client CPU 5 are distinct physical cores on a shared host. The
predecessor binary is byte-identical to the one in the previous archived
measurement. Every sample passes the 14 functional assertions and the same
normalized index/detail response hashes; the load loop checks response status,
not every timed response body's hash. CPU values below are process CPU for 500
timed requests; RSS is MiB after GC and peak RSS is the process high-water mark.

| JIT | Mode | CPU seconds | Objects/request | Deadline p95 ms | RSS MiB | Peak MiB |
|---|---|---:|---:|---:|---:|---:|
| YJIT | Original Ruby | 1.1832 | 4,125.3 | 5.07 | 147.8 | 152.5 |
| YJIT | Previous native prefix | 1.2701 | 3,821.3 | 5.26 | 145.4 | 149.1 |
| YJIT | Ruby-prefix materializing control | 1.2858 | 3,921.3 | 5.44 | 148.9 | 154.0 |
| YJIT | Ruby prefix + native sink | 1.3044 | 3,821.4 | 5.19 | 148.9 | 153.9 |
| Off | Original Ruby | 2.2678 | 4,120.4 | 7.04 | 119.6 | 123.5 |
| Off | Previous native prefix | 2.3701 | 3,816.3 | 7.67 | 120.6 | 124.7 |
| Off | Ruby-prefix materializing control | 2.3686 | 3,916.3 | 7.54 | 120.6 | 124.6 |
| Off | Ruby prefix + native sink | 2.4747 | 3,816.1 | 7.94 | 120.8 | 124.9 |

The alternate prefix preserves about **304 fewer objects/request**, or **7.4%**,
against original Ruby. It saves about 100 objects/request against its own
materializing control. Removing the six bridges adds no meaningful allocation
reduction to the previous sink, whose ordinary dispatch already avoided binding
allocations.

CPU profitability fails. Against original Ruby, the candidate uses **10.2% more
median CPU with YJIT** and **9.1% more without**. Against the matched predecessor,
it uses **2.7% more** and **4.4% more**, respectively. Those predecessor/candidate
ranges overlap, so the data do not establish a stable magnitude for that smaller
difference. All candidate YJIT samples nevertheless exceed every original Ruby
sample: 1.263–1.328 seconds versus 1.144–1.224. Without JIT, the ranges overlap:
2.320–2.571 versus 2.131–2.481. There is no demonstrated CPU win in either mode.

Resident and peak memory medians also increase about 1% against original Ruby in
both configurations. GC time medians are 75 → 70.5 ms with YJIT and 85 → 85.5 ms
without; fewer objects do not guarantee less collection work. Deadline p95 rises
from 5.07 → 5.19 ms and 7.04 → 7.94 ms. These shared-host samples provide no
consistent RAM or latency improvement. The candidate native unit is 52,864 bytes
versus the predecessor's 51,560; its additional Ruby prefix also contributes code
and retained runtime objects.

The diagnostic fixture explains why bridge removal was plausible: its producer
duration falls from approximately 2,414 to 1,797 ns/link, with bridge duration
1,443 → 0 and constructor/consumer guards roughly 378 → 356 ns/link. These are
instrumented, nested wall-clock durations. The full-route CPU profile also favors
the candidate over its predecessor, while the profiler-free timing medians do
not. **Diagnostic improvements cannot substitute for matched application
measurements.** The small-link fixture is not representative enough to decide
execution policy.

Both prefix implementations therefore stay explicit experiments. Native-prefix
plans remain the default within the already opt-in template experiment. Next
investigate a larger region that reduces helper/consumer transitions together
and supplies a measured cost decision. Guard caching would require a supported
runtime invalidation mechanism covering the actual method, constant, visibility,
ancestry, and allocator dependencies; an unchanged profile is insufficient proof.
Constructor and consumer guards still cannot be hoisted across arbitrary effects.

Evidence: [provenance/control audit](results/template-prefix-audit.json),
[YJIT HTTP samples](results/template-ruby-prefix-benchmark-yjit-c1.json),
[JIT-disabled HTTP samples](results/template-ruby-prefix-benchmark-off-c1.json),
[diagnostic route profiles](results/template-prefix-cost-profile-cpu-yjit-c1.json),
[previous-prefix probe](results/template-cost-probe.json),
[Ruby-prefix probe](results/template-ruby-prefix-probe.json),
[YJIT verification](results/template-ruby-prefix-verify-yjit-c1.json),
[JIT-disabled verification](results/template-ruby-prefix-verify-off-c1.json),
[four-client verification](results/template-ruby-prefix-verify-yjit-c4.json),
[YJIT tag regressions](results/template-ruby-prefix-regression-yjit-c1.json),
[JIT-disabled tag regressions](results/template-ruby-prefix-regression-off-c1.json),
[upstream suite](results/template-ruby-prefix-upstream-yjit-c1.json), and
[shared regression](results/template-prefix-shared-verify.json).

## Reproduction

The predecessor binaries and plan are preserved under `build/template-cost`;
they were built from the prior milestone's compiler/runtime before this change.
Rebuilding a native-producer control with the current compiler is also supported.
The candidate uses an isolated `build/template-ruby-prefix` root. All containers
use the pinned Rails/CRuby/LLVM image; no host toolchain is needed.

```sh
python3 tools/template_sinks.py build --output build/template-ruby-prefix --producer ruby
python3 tools/template_sinks.py verify --output build/template-ruby-prefix --report-prefix template-ruby-prefix
python3 tools/template_sinks.py verify --output build/template-ruby-prefix --report-prefix template-ruby-prefix --jit off
python3 tools/template_sinks.py verify --output build/template-ruby-prefix --report-prefix template-ruby-prefix --concurrency 4
python3 tools/template_sinks.py regression --output build/template-ruby-prefix --report-prefix template-ruby-prefix
python3 tools/template_sinks.py regression --output build/template-ruby-prefix --report-prefix template-ruby-prefix --jit off
python3 tools/template_sinks.py upstream --output build/template-ruby-prefix --report-prefix template-ruby-prefix
python3 tools/template_cost_probe.py --source build/template-cost --output build/template-cost-probe --report-prefix template-cost
python3 tools/template_cost_probe.py --source build/template-ruby-prefix --output build/template-ruby-prefix-probe --report-prefix template-ruby-prefix
python3 tools/template_sinks.py profile --output build/template-ruby-prefix --predecessor build/template-cost --report-prefix template-prefix-cost --requests 1500 --warmup 500 --rate 150
python3 tools/template_sinks.py benchmark --output build/template-ruby-prefix --predecessor build/template-cost --report-prefix template-ruby-prefix --repeat 4
python3 tools/template_sinks.py benchmark --output build/template-ruby-prefix --predecessor build/template-cost --report-prefix template-ruby-prefix --repeat 4 --jit off
python3 tools/template_prefix_audit.py
```

Profiling runs are diagnostic-only. Final HTTP timing runs load neither a
profiler nor an instrumented unit. Every mode checks the same authentication,
CRUD, CSRF, missing-record, and escaping behavior and normalized response hashes.
Original Ruby, the previous fused native producer, the new materializing control,
and the new fused Ruby-prefix path run in separate processes, with rotating order,
matched JIT flags and load, and server/client affinity on distinct physical cores.
