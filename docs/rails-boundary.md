# Remove guard Arrays and select ordinary dispatch

The two candidates from the [CRuby inspection](cruby-internals.md) are now
independent compiler options, tested separately and together through the unchanged
Rails fixture. The direct ancestry predicate removes **one Array per fused tag**,
about **54.5 Ruby objects per request** in this workload. Combined mode allocates
**3.9% fewer Ruby objects than ordinary Ruby**, versus 1.9% for the preceding path.

Whole-request CPU remains inconclusive. Combined mode's CPU medians are **8.9%
higher with YJIT at concurrency one**, **10.2% lower with JIT off**, and **0.7%
higher with YJIT at concurrency four**. Ranges overlap widely; paired comparisons
also differ from ratios of medians. **No process-RAM saving is established.** The
options remain explicit experiments, disabled by default. The output remains
selected CRuby extensions, not a complete Rails compiler or standalone executable.

## Implemented controls

All native configurations use the previous lexical-constant path, frame-root
owner, guarded direct calls, and fused tag construction. Only two new options vary:

| Mode | `TUMBLER_DIRECT_SHADOW` | `TUMBLER_ORDINARY_CALLS` |
| --- | ---: | ---: |
| Base | 0 | 0 |
| Shadow | 1 | 0 |
| Ordinary | 0 | 1 |
| Combined | 1 | 1 |

Ordinary Ruby is the fifth control. Every native configuration installs the same
nine controller bodies and `TagBuilder#content_tag_string` into their original
classes. Existing source/VM-body/owner/ABI checks and visibility restoration apply.

With the shadow option, the guard first verifies that Object has the original,
non-autoload `ActiveSupport` binding. It then uses `rb_const_defined_from(String,
ActiveSupport)` to detect a shadow without materializing an ancestors Array.
The Object binding check is retained afterward with the remaining SafeBuffer
dependencies. This prevents using the predicate outside its required root
precondition and retains the later checks after ancestor traversal. Root
replacement, missing roots, private bindings, and pending autoloads are covered.
The guard invokes neither an autoload nor `const_missing`. The earlier Array
loop remains the separately compiled control; no constant values are cached.

With ordinary dispatch enabled, a proven send site with no keyword arguments uses
`rb_funcallv` or `rb_funcallv_public`. Sites with keywords keep the keyword API and
Hash handling. The existing visibility check, keyword-allocation recheck, live
method lookup, and context fallback for protected/private/missing sends remain.
Positional Hashes remain positional and incoming blocks are not forwarded.
There is no cached callee or assumed method-replacement epoch.

The new flags default to zero. Prior prototype limits remain: pinned CRuby ABI,
one Ractor, ordinary Ruby threads, and no Fiber suspension across a compiled
frame. General frame reflection, tracing, refinements, and GC/finalizer timing
are outside the contract described in [the entry milestone](rails-entry.md).

## Verification

**3,030 focused checks** pass across the four configurations. Each runs 57 lexical
constant checks, 119 native-root lifetime checks, 191 class checks, 70 dispatch
checks, and 320 tag checks. Two additional checks reject the deliberate ELF
mismatch. Root tests include stress GC, compaction, recursive frames, exceptions,
interrupts, and threads that resume out of insertion order.

Each tag suite isolates **18 fallback mutations** in separate forks. New cases
cover a private String binding, included-module shadow, Object root replacement,
a missing root with a Kernel shadow, missing-root `const_missing`, and root
autoload that changes dispatch. Native runs first in the autoload cases; the
Ruby comparison resets the original method and autoload state. An additional
positive case verifies that making the Object root private preserves valid
lexical fusion. Existing encoding, escape, conversion-callback, allocation-class,
private SafeBuffer, prepend, and GC cases still pass.

Dispatch checks explicitly verify the selected API counter and positional Hash
identity, alongside aliases, visibility, missing-call errors, keyword arguments,
argument mutation/order, compaction, incoming blocks, and nonlocal exits.
The original Rails suite passes **12 tests / 48 assertions** with combined units.
Five production smoke modes pass **70 functionality checks**. Each timed sample
also repeats the same 14 authentication, CSRF, CRUD, validation, escaping, literal
storage, logout, and missing-record checks. Normalized response hashes agree.

## Production measurements

Each sample boots a fresh production Puma process, warms 200 requests, then
serves 500 alternating 100-row index/detail requests at an offered 250 requests/s.
The HTTP client is a separate process using container-local TCP and keep-alive.
Five repetitions rotate five modes through every position. Three matrices
produce **75 timing samples / 37,500 timed requests**, plus **1,050 repeated
functionality checks**. No diagnostic interposer is loaded in any timing process.
The table reports medians across five fresh processes per mode.

| JIT / concurrency | Mode | Server CPU ms / 500 | Ruby objects / request | After-GC RSS MiB | Scheduled p95 / p99 ms |
| --- | --- | ---: | ---: | ---: | ---: |
| YJIT / 1 | Ruby | 841.7 | 2683.3 | 140.86 | 12.09 / 18.81 |
| YJIT / 1 | Base | 913.8 | 2632.7 | 141.25 | 12.71 / 19.01 |
| YJIT / 1 | Shadow | 908.1 | 2578.3 | 141.13 | 11.96 / 17.38 |
| YJIT / 1 | Ordinary | 924.6 | 2632.7 | 141.21 | 10.90 / 19.56 |
| YJIT / 1 | Combined | 916.6 | 2578.2 | 141.17 | 13.54 / 21.01 |
| Off / 1 | Ruby | 1382.9 | 2679.3 | 115.45 | 14.99 / 23.79 |
| Off / 1 | Base | 1287.3 | 2628.9 | 115.72 | 4.67 / 19.18 |
| Off / 1 | Shadow | 1371.4 | 2574.3 | 115.88 | 18.32 / 25.63 |
| Off / 1 | Ordinary | 1256.3 | 2628.8 | 115.83 | 10.01 / 22.46 |
| Off / 1 | Combined | 1241.9 | 2574.2 | 115.75 | 5.98 / 18.64 |
| YJIT / 4 | Ruby | 1081.9 | 2683.5 | 140.94 | 20.01 / 37.15 |
| YJIT / 4 | Base | 1249.4 | 2632.8 | 141.79 | 20.88 / 30.60 |
| YJIT / 4 | Shadow | 1071.4 | 2578.5 | 141.36 | 16.33 / 28.90 |
| YJIT / 4 | Ordinary | 1098.8 | 2633.0 | 141.57 | 19.95 / 28.72 |
| YJIT / 4 | Combined | 1089.2 | 2578.3 | 141.30 | 21.38 / 29.94 |

The shadow control removes 27,250 Array API calls in every timed batch. Combined
mode records 27,250 direct shadow checks, 109,000 ordinary direct calls, zero
keyword-API tag calls, zero context calls, 54,500 lexical Proc calls, and 27,250
root-owner entries. Every batch fuses all 27,250 tags without fallback, and active
frame counters start and finish at zero. These are tag-unit counters; controller
counters are separate. They establish that the intended paths actually ran.

Observed allocation differences are approximately 54.4–54.6 objects/request
rather than exactly 54.5 because the total includes unrelated framework and
measurement bookkeeping. Ordinary dispatch alone does not remove an allocation.
The combined allocation reduction is 3.916%, 3.921%, and 3.917% relative to Ruby
in the three respective matrices.

CPU variation limits interpretation. Ruby versus combined CPU ranges are:

| Configuration | Ruby ms / 500 | Combined ms / 500 |
| --- | ---: | ---: |
| YJIT / 1 | 825–1,078 | 834–1,169 |
| Off / 1 | 1,253–1,740 | 1,201–1,411 |
| YJIT / 4 | 937–1,648 | 1,020–1,690 |

Within rotation blocks, median combined/Ruby CPU changes are +1.9%, -6.9%, and
-0.9%; ratios of separate CPU medians give +8.9%, -10.2%, and +0.7%. Both are
retained in the audit. This sensitivity and overlap prevent claiming a stable
CPU win. Combined versus base ratios of medians are +0.3%, -3.5%, and -12.8%,
also inconsistent across configurations. All samples are retained; none were
discarded or rerun to select a preferred result.

The 41x isolated predicate result is not an application multiplier. That tiny
region accounts for only part of request work, and the integrated guard retains
additional dependency checks. Scheduled latency includes client dispatch lateness;
service latency and lateness are separately recorded. The fixed offered rate
does not establish maximum sustainable throughput or a latency-constrained
capacity increase. Combined after-GC RSS remains above Ruby in these medians.
Retained object bytes, peak RSS, GC counts, and individual samples are preserved.

The base controller/tag pair totals **72,296 bytes**; combined totals **72,080
bytes**, 216 bytes smaller. Ruby, gems, application resources, and lexical Procs
remain loaded. These extension sizes do not measure deployment size.

## Reproduction and next work

```sh
python3 tools/rails_boundary.py build
python3 tools/rails_boundary.py semantic-check
python3 tools/rails_boundary.py upstream-test
python3 tools/rails_boundary.py verify
python3 tools/rails_boundary.py benchmark --jit yjit --concurrency 1
python3 tools/rails_boundary.py benchmark --jit off --concurrency 1
python3 tools/rails_boundary.py benchmark --jit yjit --concurrency 4
python3 tools/rails_boundary.py build
python3 tools/rails_boundary_audit.py
```

The final fresh build reproduces all eight measured production extension hashes
and the tested fixture hashes. The runner captures source hashes before work and
rejects a change during the run; all reports match the final source snapshot.
The audit verifies mode flags, installed coverage, balanced order, load, results,
path counters, inactive frames, and rebuilt hashes. See
[the audit](results/rails-boundary-audit.json) and its referenced raw reports.

Runtime image: `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
CRuby 4.0.7 revision `229531a6cfbf07e3caef30dbac24a2a3f3fed482`, Prism 1.8.1,
LLVM/Clang 22.1.3, Rails 8.1.2, SQLite 2.9.0, Puma 7.1.0, x86_64-linux-musl.
Fixture: MIT `mfmfuyu/store` commit `32aa59370d4dd010ee2a5e21beea12adfc2bc9c4`.
Its application and lockfile are unchanged. Assets are precompiled, production
excludes test/development gems, and Bootsnap is disabled. Containers have no
network, a read-only root/project mount, /tmp tmpfs, 1 GiB memory, and 128 PID
limits. Host: Ryzen 5 5600X, Linux 7.0.0-38-generic, CPU unpinned.

The next CPU experiment should use a longer steady interval and explicit CPU
placement, then profile complete routes to choose the next compiler region.
Allocation removal is established here; retained memory, startup cost, stable
CPU improvement, and maximum throughput remain open. Keep both options opt-in
until evidence supports selecting deployment defaults.
