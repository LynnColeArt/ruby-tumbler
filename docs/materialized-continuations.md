# Returning real String bytes after effects

Implemented October 4, 2026, following [scalar String continuations](string-continuations.md).
The subsequent [output-buffer experiment](output-buffer.md) now measures native
literal appends on unchanged Rails templates. It preserves buffer identity and
removes the staged row boundary, without an allocation, stable CPU, or RAM win.
The class compiler can now keep several String constructions virtual after an
effectful prefix and allocate one fresh returned String. Failed guards execute
only the original suffix. Once final allocation begins, there is no speculative
restart; exceptions propagate through the existing frame cleanup.

```ruby
def page(callback, left, right)
  callback.call(left)
  header = "[#{left}]"
  body = "(#{right})"
  header + body
end
```

The callback runs normally. The compiler then checks current input classes,
encodings/code ranges, the public built-in String `+`, and every original
construction's length. It copies the final pieces directly into one ordinary
mutable String. The original creates three Strings. No Ruby virtual-object
descriptor or request arena is introduced.

## Commit at allocation

`Continuation` now admits the existing bounded `DeferredStrings` plan as a terminal
region, alongside Integer, inferred-call, and scalar String plans. Its input atoms
refer to live boxed checkpoint locals. `DeferredStrings.entry` accepts an input
array name and success instrumentation so both compiler frontends share the same
materializer. Generated code reports `continuation_materialized` successes and
the manifest records `materialized_string` construction/alias/output plans.
A method can retain both Integer and String candidates, such as a suffix with
two `+` operations. Runtime guards select the representation and result type;
the String plan does not assign a single static type to the Ruby method.

All rejection checks occur before the final allocation. Inputs remain in the
prefix's rooted frame and are additionally pinned by the existing materializer.
It obtains input byte pointers after allocation, avoiding stale embedded-string
pointers across GC/compaction. No allocation or callback occurs while copying
the output bytes. The completed result reaches a rooted LLVM slot before the
next Ruby operation. This extends the representation boundary; it does not
replace CRuby's collector or install a new heap.

Original pre-effect snapshots remain real Strings. `snapshot_page` creates a
saved fragment, executes a callback, and then constructs two fragments and a
combined result. Four original Strings become two: the earlier snapshot and the
final output. Aliases, input mutation, and subsequent output mutation retain
their original behavior. Returning a borrowed parameter still preserves its
identity and stays generic. The plan requires a fresh result and at least two
original String constructions; one-construction cases have no allocation saving.

Exact plain Strings without singleton classes, one nondummy encoding, valid/ASCII
code ranges, and public built-in String `+` remain required. All original
construction checkpoints count, including dead values. Unsupported conversions,
subclasses, overrides, visibility changes, and invalid joins select Ruby behavior
at the checkpoint. Limits remain 32 candidate cuts, 16 live inputs, 64 statements/
atoms/constructions, and 16 pieces per construction. The result must be terminal:
middle regions would need output-local commit and further continuation analysis.
Existing reflection/tracing, Fiber/Ractor, native-frame, and pinned runtime
restrictions remain. ObjectSpace/allocation tracing, finalizer timing, and
allocation-failure timing are outside the existing optimized String contract.

`TUMBLER_DISABLE_STRING_MATERIALIZATION=1` disables only the new String-returning
plan. Existing scalar String and primitive continuations remain enabled. This
`nomaterialize` control distinguishes final allocation fusion from the earlier
passes. Native, continuations disabled, shared specialization disabled, invalid
private lookup identity, per-slot roots, and uncached literal facts are tested too.

## Real Rails rendering experiment

The existing Rails `content_tag_string` optimization already creates its returned
SafeBuffer directly. Its original source has one interpolation and is not a
multi-fragment String-returning opportunity. This experiment instead stages the
product-index row from the pinned store app in a new `TumblerProductRenderer`.

Rails still generates the product path and constructs/escapes the link through
`link_to`. The renderer converts that SafeBuffer to a plain String through the
ordinary dynamic `String.new` call, then constructs opening/content/closing
fragments and returns their combination. The ERB uses `raw` on that completed,
already-escaped row. Only fixed formatting and an escaped Rails link enter it.

All staged modes use the same helper source and template adaptation. The pristine
ERB is a separate control. The template is changed only inside a disposable copy
in `/tmp`; the prepared app, original checkout, and lockfile remain unchanged.
The produced complete index/detail response hashes match pristine ERB after the
existing CSRF-token normalization. This is a **new experimental renderer**, not
transparent compilation of the original ERB or all of Rails. Its extra helper,
plain-String conversion, output object, and safety wrapper have real costs.

The renderer's prefix completes URL/link generation and plain-String conversion.
The checkpoint has one incoming `escaped` String and three original suffix
constructions. Native allocates one suffix output instead. HTTP counters confirm
100 successful materializations per index request, with no suffix fallback.
Rails' SafeBuffer, URL generation, escaping, database, layout, and HTTP work remain
outside this suffix. General SafeBuffer shape proofs are not implemented.

## Verification

There are 12,985 new materialization/String checks, 8,666 prior scalar-checkpoint
regressions, 3,016 original kernel/deferred regressions, and 2,898 shared
semantic/class/Rails regressions. The Rails renderer
adds 56 focused checks and 56 complete-HTTP functional checks across four modes.
12 additional union checks confirm String/Integer selection and Float/Bignum
fallback. There are **27,689 checks**, plus the upstream Rails app's
**12 tests / 48 assertions**.

Coverage includes randomized bytes/encodings, conversions, mutable aliases,
rebinding, original snapshots, discarded invalid constructions, borrowed identity,
fresh mutable outputs, prefix exceptions/throw, changed/private String operators
inside callbacks, weak-reference roots, GC stress, and compaction during final
allocation. Independent allocation assertions verify three-to-one and four-to-two
String counts. Focused Rails tests compare exact original row bytes/encoding for
ordinary, HTML/script, quote/ampersand, Unicode, empty, and NUL inputs. Callback
tests check URL/link order, mutation, collection, exceptions, and cleanup.

## Component CPU and memory

Three fresh-process repetitions rotate unchanged Ruby, `nomaterialize`, and native.
Every invocation includes the same no-op callback. Small inputs are eight bytes
each, with 500,000 timed calls. Large and snapshot inputs are 8,192 bytes each,
with 100,000 calls. Warmup is 2,000 calls; concurrency is one, CPU affinity is
verified as CPU 4, shared with the host, and code ranges are warmed/reused. Each
result's actual bytes are verified. There is no escaping, Rails, DB, or HTTP here.

Median process CPU seconds:

| JIT | Case | Ruby | `nomaterialize` | Native | Ruby / native |
| --- | --- | ---: | ---: | ---: | ---: |
| YJIT | Small | 0.1403 | 0.1985 | 0.1292 | 1.09x |
| YJIT | Large | 1.4494 | 1.3646 | 0.9954 | 1.46x |
| YJIT | Snapshot | 1.4294 | 1.6502 | 1.3879 | 1.03x |
| Off | Small | 0.1762 | 0.2401 | 0.1500 | 1.18x |
| Off | Large | 1.4684 | 1.4558 | 0.9929 | 1.48x |
| Off | Snapshot | 1.4319 | 2.1800 | 1.4392 | 1.00x |

Small/large allocations fall from three to one String per call; snapshot falls
from four to two. All timing samples include 11 instrumentation objects. Actual
output bytes must now be copied: the earlier large length-only ratio does not
apply. YJIT snapshot improves little against Ruby, and JIT-off snapshot is slightly
slower despite half as many allocated objects.

| YJIT case | Post-GC RSS KiB, Ruby / control / native | Peak RSS KiB, Ruby / control / native |
| --- | --- | --- |
| Small | 15,820 / 16,124 / 16,212 | 15,892 / 16,124 / 16,216 |
| Large | 16,572 / 16,840 / 16,044 | 85,104 / 110,896 / 90,716 |
| Snapshot | 16,512 / 16,840 / 16,596 | 81,224 / 109,720 / 122,592 |

JIT-off RSS medians are 15,216/15,576/15,648, 15,816/16,356/15,756,
and 16,024/16,176/16,288 KiB. Peaks are 15,256/15,576/15,648,
84,404/110,516/90,232, and 80,500/109,132/122,056 KiB respectively.
Native snapshot peak RSS is about 51% above Ruby/YJIT. Fewer allocated objects
do not establish lower resident memory; allocator/collector behavior and live
buffer lifetimes need separate evidence. These measurements do not isolate the
cause. Peaks include boot/warmup. The fixture extension grows from 52,384 bytes
for `nomaterialize` to 54,336 for native (3.7%).

## Complete HTTP results

The complete production Puma comparison covers **16,000 timed requests**, plus
16,000 warmup requests. Four fresh-process repetitions rotate four modes so each
occupies every order position once. Each sample warms 500 product-index requests,
then sends 500 at an aggregate offered rate of 50 requests/second, with one or four
client workers. Server affinity is CPU 4 and client affinity CPU 5, on different
physical cores shared with the host. Four workers are a concurrency ceiling;
this low offered rate does not measure saturated throughput or parallel Ruby
execution. Timing excludes profilers and allocation tracing.

Every sample passes the 14 authentication/CRUD/escaping/CSRF checks and produces
matching normalized complete-response hashes. The native samples record exactly
50,000 successful suffix materializations per timed window and zero fallbacks.
The controller, templates outside the adapted row, and tag helper stay in Ruby.

Medians for each 500-request sample:

| Clients | Renderer | CPU seconds | Objects/request | p95 scheduled latency ms | Post-GC RSS KiB | Peak RSS KiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | Pristine ERB | 1.1847 | 4,125.3 | 4.006 | 140,402 | 141,972 |
| 1 | Staged Ruby | 1.1547 | 4,725.4 | 4.018 | 140,460 | 141,916 |
| 1 | `nomaterialize` | 1.2213 | 4,725.4 | 3.994 | 140,364 | 141,812 |
| 1 | Native | 1.2077 | 4,525.5 | 3.871 | 140,380 | 141,810 |
| 4 | Pristine ERB | 1.1479 | 4,125.5 | 3.773 | 145,784 | 149,194 |
| 4 | Staged Ruby | 1.2497 | 4,725.7 | 4.451 | 140,618 | 142,260 |
| 4 | `nomaterialize` | 1.2663 | 4,725.7 | 4.124 | 140,598 | 142,294 |
| 4 | Native | 1.2753 | 4,525.5 | 4.339 | 140,652 | 142,336 |

Materialization removes about **200 objects/request (4.23%)** versus the identical
staged compiled control. Native still allocates about **400 more objects/request
(9.70%)** than pristine ERB. The staged source introduces helper/conversion/output/
safety boundaries that the original output-buffer rendering does not need.
Removing two fragments per row only recovers part of that cost.

Native uses 1.9% more CPU than pristine ERB at one client and 11.1% more at four.
Against `nomaterialize`, its CPU median is 1.1% lower at one client and 0.7% higher
at four. There is **no demonstrated request-level CPU win**. One-client pristine
CPU samples span 1.0562–1.1911 seconds and native 1.1691–1.3263; four-client ranges
are 1.0647–1.2613 and 1.2152–1.3173 respectively. Latency samples and GC behavior
vary too; individual samples are retained rather than treating small median
changes as a general application result.

One-client RSS is essentially unchanged. The four-client native RSS is lower than
pristine ERB, but nearly all that gap already exists before timing: median
pre-window RSS is 145,504 KiB for pristine ERB and 140,388 for native. Median
post-GC growth during the window is 336 versus 264 KiB. The staged compiled control
has essentially the same RSS/peak as native. These results do not isolate a RAM
saving from materialization. Peak values include boot and warmup.

This milestone establishes correct String-returning regions and measures their
limits. The next useful representation is an existing output-buffer consumer,
with effect/alias rules for when appends become visible. Avoiding an artificial
helper boundary and proving String/SafeBuffer lifetimes matter more than adding
another concatenation fast path.

Evidence: [new checks](results/materialized-continuation-verify.json),
[kernel regression](results/materialized-kernel-verify.json),
[representation union](results/materialized-union-verify.json),
[scalar checkpoints](results/materialized-continuation-scalar-regression-verify.json),
[class/Rails regressions](results/materialized-continuation-regression-verify.json),
[renderer/HTTP verification](results/materialized-rails-verify-yjit-c1.json),
[component YJIT](results/materialized-continuation-benchmark-yjit.json),
[component JIT-off](results/materialized-continuation-benchmark-off.json),
[one-client HTTP](results/materialized-rails-benchmark-yjit-c1.json),
[four-client HTTP](results/materialized-rails-benchmark-yjit-c4.json), and
[summary](results/materialized-continuation-summary.json).

## Reproduction

Pinned image: `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`;
CRuby 4.0.7 revision `229531a6cfbf07e3caef30dbac24a2a3f3fed482`, Prism 1.8.1,
LLVM/Clang 22.1.3, Rails 8.1.2, SQLite 2.9.0, Puma 7.1.0. The store app remains
at `32aa59370d4dd010ee2a5e21beea12adfc2bc9c4`. Reports retain source, binary,
prepared-app and lockfile hashes, flags, runtime, load, and affinity.

```sh
python3 tools/materialized_continuations.py build
python3 tools/materialized_continuations.py verify
docker run --rm --network none --read-only --tmpfs /tmp:rw,size=256m --memory 1g --pids-limit 128 --user 1000:1000 --mount type=bind,source="$PWD",target=/tumbler --workdir /tumbler tumbler-rails-compiler:local ruby tests/materialized_kernel_verify.rb
docker run --rm --network none --read-only --tmpfs /tmp:rw,size=256m --memory 1g --pids-limit 128 --user 1000:1000 --mount type=bind,source="$PWD",target=/tumbler --workdir /tumbler tumbler-rails-compiler:local ruby tests/materialized_union_verify.rb
python3 tools/materialized_continuations.py benchmark --jit yjit --cpu 4
python3 tools/materialized_continuations.py benchmark --jit off --cpu 4
python3 tools/materialized_rails.py build
python3 tools/materialized_rails.py verify
python3 tools/materialized_rails.py benchmark --requests 500 --warmup 500 --rate 50 --concurrency 1
python3 tools/materialized_rails.py benchmark --requests 500 --warmup 500 --rate 50 --concurrency 4
python3 tools/continuations.py build --output build/materialized-continuation/scalar-regression --report-prefix materialized-continuation-scalar-regression
python3 tools/continuations.py verify --output build/materialized-continuation/scalar-regression --report-prefix materialized-continuation-scalar-regression
python3 tools/semantic.py build --output build/materialized-continuation/regression --report-prefix materialized-continuation-regression
python3 tools/semantic.py verify --output build/materialized-continuation/regression --report-prefix materialized-continuation-regression
```
