# Lexical lookup and native-frame entry costs

Tumbler's selected Rails path now allocates **about 1.9% fewer Ruby objects than
ordinary Ruby**, after eliminating the two lexical-constant context bridges per
tag. A separate frame-root experiment removes repeated native root-registration
work. The complete path remains **4.6% / 4.3% slower than Ruby/YJIT** at client
concurrency one/four in the primary medians; JIT-off is effectively tied. CPU
ranges overlap substantially and **no process-RAM saving is established**.

These are two independently controlled experiments on the unchanged application,
following [guarded dispatch](rails-dispatch.md). The output remains CRuby extensions.
This is not a complete Rails compiler, standalone app binary, or new collector.

## Keep lexical lookup, remove self rebinding

The frontend proves that an eligible expression contains only constant names and
constant paths: `TOKEN`, `Namespace::TOKEN`, or `::Namespace::TOKEN`. Its existing
call-site Proc already captures the original lexical namespace. The new path
invokes that Proc through `rb_proc_call_with_block` without rebinding instance self.
There is no cached constant value or compiler implementation of constant search.
CRuby still performs live lexical lookup, visibility checks, warnings, autoload,
and `const_missing`. Replacement and namespace changes remain visible at the
original lookup point. Calling the C API bypasses an application override of
`Proc#call`; see [CRuby's implementation](https://github.com/ruby/ruby/blob/master/proc.c).

Constant paths containing `self`, a local receiver, or a receiver-producing call
are outside this proof and now explicitly leave their entire method body in Ruby.
The earlier zero-argument bridge could not capture a local receiver correctly.
The restriction preserves that behavior rather than compiling a wrong lookup.
The deprecation-warning differential also exposed the loader's namespace-prefix
line offset. The generated expression now maps to its original source line, so
the tested warning callback receives the same message.

`TUMBLER_LEXICAL_CONSTANTS=1` enables the experiment; zero/default retains the
instance-context bridge. Existing normally-loaded lexical-definition and exact
VM-body/source/ABI installation contracts still apply. General frame reflection,
tracing, refinements, and allocation/finalizer timing remain outside the prototype
contract described in the earlier reports.

## One GC owner for each unit's live native frames

The earlier entry registers and unregisters every VALUE slot on every invocation.
The pinned Ruby library's disassembly shows a **16-byte `ruby_xmalloc` allocation**
per registration and linked-list traversal plus `ruby_xfree` on removal. The tag
method has **16 slots**. At 27,250 tags per timed batch, this means **436,000
registration/removal pairs**, or **6,976,000 bytes of native node allocation
traffic**, before allocator overhead. This is churn, not peak or retained memory;
Ruby's object-allocation counter does not count those native nodes. Evidence is
the [loaded library's disassembly](results/rails-entry-root-api-disassembly.txt),
not an assumption about every CRuby version's implementation.

With `TUMBLER_FRAME_ROOTS=1`, a permanently rooted TypedData owner marks the live
native frames for that unit. Each invocation links a stack-resident record, and
`rb_ensure` unlinks it on success, exception, throw, or interrupt. The doubly linked
list permits suspended Ruby threads to resume out of insertion order. Linking,
unlinking, and marking run with Ruby's GVL held; no per-entry native heap node or
per-slot register/unregister call is required.

The owner's mark callback visits self and every slot. It uses **nonmovable
`rb_gc_mark`**, pinning referents so LLVM's slots need no relocation callback.
TypedData flags remain **zero / write-barrier-unprotected** because LLVM mutates
slots without barriers; this intentionally retains conservative collector handling.
[Ruby's extension documentation](https://docs.ruby-lang.org/en/master/extension_rdoc.html)
explains those marking and write-barrier requirements. This retains CRuby's
collector and trades repeated entry work for scanning live frames at GC time.
The holder adds one Ruby object and one permanent root per compiled unit.

The frame-root option remains an explicit experiment. The supported boundary is
the pinned CRuby ABI, one Ractor, and ordinary Ruby threads. **Fiber suspension
across a compiled frame is unsupported**: the frame list alone does not prove a
suspended Fiber's native stack lifetime. Ractor isolation and alternate GC
implementations need further integration. Neither new flag is silently enabled
for previously compiled units.

## Verification and attribution

**2,243 focused checks** pass across bridge, lexical, and rooted modes: existing
class and dispatch semantics, the independent Rails tag mutation suite, lexical
constant cases, and root lifetime cases, plus the deliberate ELF mismatch.
Constant comparisons include identity, inheritance, private/public changes,
qualified/rooted paths, class/singleton shadows, include/prepend, namespace
replacement, deprecation warnings, autoload effects, custom `const_missing`,
compaction, and rejected dynamic paths.

Root cases retain values in native locals through minor/full/stress GC, recursion
to 21 simultaneously live frames, compaction verification, exceptions, and
interrupts. Two threads enter in a forced order; the older exits while the newer
remains suspended, verifying unlinking from the middle of the list. All active
frame counters return to zero.

A separate **untimed LD_PRELOAD diagnostic** intercepts `rb_gc_mark` calls from
the actual compiled extension. It records **1,428 calls** in the rooted root suite
and **zero** in the address-root control. This verifies that the TypedData mark
callback actually executes; conservative native-stack scanning cannot alone
explain the passing lifetime tests. Its two runs repeat 238 assertions. The probe
is absent from every timing process.

The original Rails suite passes **12 tests / 48 assertions** with the measured
rooted binaries. All four production modes pass 56 HTTP checks. Each of the 48
primary timing samples repeats the same 14 functionality checks; normalized
index/detail hashes match. A fresh rebuild reproduces all six measured production
extension hashes. No application patches or lockfile changes were made.

The isolated probe uses the same captured `UnboundMethod#bind_call` driver, 2,000
warmup calls and 100,000 timed calls, four balanced fresh processes per mode, with
YJIT and without it. A separate 5,000-call census briefly disables collection.
Every constant-only bridge creates one `imemo_cref`; the lexical and rooted modes
create none. The repeated-constant case removes two such records and keeps its
one result Array. Tiny first-case bookkeeping below 0.0001 objects/call is rounded.

| YJIT probe | Mode | Objects/call | CPU ms / 100,000 calls |
|---|---|---:|---:|
| literal | ruby | 0.00 | 6.695 |
| literal | bridge | 0.00 | 15.567 |
| literal | lexical | 0.00 | 15.363 |
| literal | rooted | 0.00 | 6.927 |
| own | ruby | 0.00 | 6.256 |
| own | bridge | 1.00 | 26.841 |
| own | lexical | 0.00 | 19.226 |
| own | rooted | 0.00 | 8.876 |
| repeated | ruby | 1.00 | 8.854 |
| repeated | bridge | 3.00 | 48.751 |
| repeated | lexical | 1.00 | 33.209 |
| repeated | rooted | 1.00 | 13.773 |

The tiny literal case isolates entry work: frame roots bring its native CPU cost
close to Ruby/YJIT. Constant-only calls still enter a Ruby Proc, so they remain
slower than Ruby's original constant bytecode. These small kernels do not predict
whole-application throughput.

## Matched production HTTP results

The [pinned store fixture](https://github.com/mfmfuyu/store/tree/32aa59370d4dd010ee2a5e21beea12adfc2bc9c4)
uses Rails 8.1.2, SQLite 2.9.0, Ruby 4.0.7, and Puma 7.1.0. The compiler uses
Prism 1.8.1 and LLVM/Clang 22.1.3 in the previously pinned image. Host: AMD Ryzen
5 5600X, x86_64 Linux 7.0.0-38-generic, without CPU pinning. Prepared assets,
isolated 100-product database, production Puma, container-local HTTP keep-alive,
separate client/server processes, and exclusion of development/test gems match
the earlier measurement contract. Containers have a read-only root/runtime mount,
256 MiB tmpfs, 1 GiB memory limit, and 128-process limit.

Each fresh sample performs 14 checks, warms 200 requests, then offers 500 alternating
index/detail requests at **250 requests/second**. Four repetitions rotate modes
through every order position. **Ruby** is the unchanged application. **Bridge**
uses direct sends plus fused tags with the old constant/slot bridges. **Lexical**
changes only constant execution. **Rooted** additionally changes frame roots.
Controller and tag units share each mode's flags; SafeBuffer fusion is identical
in all three compiled modes. CPU is server milliseconds per 500 requests.

| JIT / clients | Mode | CPU ms | Objects/request | After-GC RSS MiB | Scheduled p95 / p99 ms |
|---|---|---:|---:|---:|---:|
| yjit / 1 | ruby | 871.3 | 2683.2 | 140.76 | 14.10 / 21.35 |
| yjit / 1 | bridge | 952.1 | 2742.8 | 141.40 | 12.41 / 20.79 |
| yjit / 1 | lexical | 919.9 | 2632.8 | 141.14 | 10.46 / 17.77 |
| yjit / 1 | rooted | 911.6 | 2632.7 | 141.35 | 11.23 / 17.39 |
| off / 1 | ruby | 1311.2 | 2679.2 | 115.56 | 14.93 / 25.51 |
| off / 1 | bridge | 1384.4 | 2738.9 | 115.86 | 17.84 / 26.46 |
| off / 1 | lexical | 1325.4 | 2628.7 | 115.92 | 6.49 / 23.55 |
| off / 1 | rooted | 1306.3 | 2628.7 | 115.73 | 8.91 / 14.11 |
| yjit / 4 | ruby | 903.6 | 2683.5 | 141.04 | 11.16 / 18.95 |
| yjit / 4 | bridge | 962.8 | 2743.0 | 141.62 | 11.87 / 22.43 |
| yjit / 4 | lexical | 960.2 | 2633.0 | 141.66 | 11.74 / 21.00 |
| yjit / 4 | rooted | 942.2 | 2632.9 | 141.49 | 11.05 / 19.32 |

Lexical execution removes about **110 objects/request** versus the bridge control.
The rooted path allocates **1.88–1.89% fewer Ruby objects than ordinary Ruby** in
all three matrices. Frame roots change native registration work, not the intended
Ruby object graph; lexical and rooted allocation counts are nearly identical.

Each compiled 500-request batch performs the same **27,250 fusions** and **109,000
direct tag sends**, with no fusion fallbacks. Lexical and rooted modes execute
**54,500 constant Procs without rebinding self**, with zero tag context bridges.
Rooted mode links exactly 27,250 tag frames and ends with zero active frames.
Those tag counters do not include the separate controller unit.

Relative to the bridge control, lexical CPU medians improve **3.4%, 4.3%, and
0.3%** for YJIT/one, JIT-off/one, and YJIT/four. Rooting changes those lexical
medians by a further **0.9%, 1.4%, and 1.9%** improvement. Their ranges overlap;
these are measured median changes, not a robust speedup claim. Compared with
ordinary Ruby, the complete rooted path uses **4.6% more CPU with YJIT/one**,
**4.3% more with YJIT/four**, and **0.4% less with JIT off**. The JIT-off difference
is too small/noisy to claim a win. No after-GC or peak RSS saving is established.

Scheduled latency includes dispatch lateness; raw results also separate service
latency and lateness. This short fixed-rate burst does not measure maximum
throughput, startup memory, or long-term retention. Four unpinned repetitions,
with overlapping CPU ranges, do not establish a consistent small CPU advantage.

The primary matrices contain **48 samples / 24,000 timed requests**. The first
concurrency-four matrix is also [retained](results/rails-entry-benchmark-yjit-c4-first.json):
an untimed diagnostic action was briefly added to the CLI during that run. The
HTTP logic and binaries did not change, but the CLI was restored and the full
matrix rerun to keep primary provenance identical. The extra 16 samples / 8,000
requests are excluded from primary medians and remain visible as additional
variation evidence. Total executed timed requests: **32,000**.

| Production unit | Bytes |
|---|---:|
| controller-bridge | 35,464 |
| tag-bridge | 32,712 |
| controller-lexical | 35,656 |
| tag-lexical | 32,904 |
| controller-rooted | 37,064 |
| tag-rooted | 33,880 |

The rooted pair totals **70,944 bytes**, **2,768 bytes (4.1%)** above the bridge
pair. CRuby, gems, application source, and call-site Procs remain loaded. These
figures describe extensions, not a deployment binary.

The remaining work is no longer just Ruby allocation removal. Constant Procs,
dynamic send guards, SafeBuffer guards, and representation conversions still
execute per tag. Measure those costs separately before choosing another pass.
The current small allocation win has not become a process-memory saving.

## Reproduce

Use the pinned compiler image and prepared production fixture from the
[class-path setup](rails-class-path.md), then:

```sh
python3 tools/rails_entry.py build
python3 tools/rails_entry.py semantic-check
python3 tools/rails_entry.py upstream-test
python3 tools/rails_entry.py verify --jit yjit --concurrency 1
python3 tools/rails_entry.py benchmark --jit yjit --concurrency 1 --repeat 4
python3 tools/rails_entry.py benchmark --jit off --concurrency 1 --repeat 4
python3 tools/rails_entry.py benchmark --jit yjit --concurrency 4 --repeat 4
python3 tools/rails_entry.py isolate --jit yjit --repeat 4
python3 tools/rails_entry.py isolate --jit off --repeat 4
python3 tools/root_probe.py
python3 tools/rails_entry.py build
```

Run timings with immutable sources and without concurrent builds/tests. Record
the pinned library's register/unregister disassembly with `llvm-objdump` in the
compiler container. `tools/rails_entry_audit.py` additionally audits the retained
first concurrency-four run; that archive is required for this exact historical
audit. Results go to ignored `benchmarks/results/`; selected evidence is committed
under `docs/results/rails-entry-*`.
