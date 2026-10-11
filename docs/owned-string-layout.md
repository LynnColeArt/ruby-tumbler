# Bounded packed String storage

This experiment changes physical storage while preserving Ruby String objects.
`TUMBLER_INLINE_STRINGS=1` selects the layout once at runtime creation, including
literal construction. Separate storage remains the default. Both layouts run in
the same executable; the application source and Ruby parsing are unchanged.

## Storage and ownership

Strings with initial capacity at most 32 bytes, including the terminating NUL,
place their exact-sized byte buffer beside their header in one allocation.
Larger Strings keep separate header/buffer allocations. The object header stays
64 bytes on the pinned 64-bit target, and object addresses never move. Hash key
canonicalization, frozen state, identity, aliases and byte semantics are unchanged.

Growth beyond embedded capacity allocates an external buffer, copies the old
bytes, and retains the original embedded extent until the String is collected.
Later growth uses realloc. The same doubling/minimum-32-byte growth policy applies
to both layouts. Clear preserves storage. Replacement can reuse original embedded
capacity, including moving a spilled String back into it; overlapping source bytes
are copied before the external allocation is freed. Failed growth/replacement
preserves existing bytes, identity and storage accounting.

Owned storage includes the header, any permanently attached embedded extent, and
any current external buffer. The implementation derives that extent from exact
object size and capacity accounting; it does not enlarge the header or reuse
canonical-key/GC flags. The new runtime fields are appended after the existing
RTState prefix. The older writer fixture is regenerated against the current ABI;
unchanged HTTP and forwarding fragments are relinked with the new runtime.

`string_buffer_allocations` counts successful initial-buffer malloc, growth
malloc/realloc and replacement malloc calls. `string_inline_allocations` counts
fresh embedded Strings. Spill and reembedding counters record storage transitions.
Packing removes host allocator calls, not managed objects. These counters do not
include object-header calloc, BigInteger scratch, or container storage calls.

## Verification

The standalone storage probe checks empty Strings and both sides of the packing
bound, binary bytes/NUL termination, constructor/join agreement, self append,
multi-fragment aliases, spill/reembed, overlapping replacement, retained clear,
frozen errors, and exact reclamation under forced GC. Allocator fault injection
covers initial external buffers, inline spill, external realloc and replacement.
Every linked object contributes to the checked storage ledger. Optimized static
and ASan/UBSan builds execute both layouts.

The existing HTTP tests now run separate/packed controls both with and without
cached CGI keys, while preserving scatter/gather. Existing baseline controls remain
in verification. Retained input buffers, canonical key identity, binary uploads,
partial writes, resource budgets, body close, inactive consumers, malformed framing,
reset, timeout and cancellation are checked in optimized and sanitizer builds.
The complete writer and forwarding corpora compare both layouts against ordinary
Ruby and YJIT, with live dispatch changes, aliases and forced collections.

## Measurements

HTTP measurements compare `borrow-vectors` with `borrow-vectors-packed`, and
`borrow-keys-vectors` with `borrow-keys-vectors-packed`. The suffix selects the
layout through the environment; it does not change compiled Ruby or other runtime
optimization flags. Ruby without JIT and with YJIT remain contextual controls.
Six balanced rotations use fresh processes, 1000 warmup and 12,000 timed requests
per batch, CPU 4, concurrency one and the unchanged 1 ms p99 budget. Client and
server share the CPU and isolated loopback. Server CPU excludes client work;
throughput includes client scheduling/verification. These are bounded Rack fixture
measurements, not Rails or fixed-arrival-rate capacity results.

A second storage-only component retains 32,768 distinct Strings in a rooted Array
per fresh process. `fixed` creates twenty-byte Strings; `spill` creates a one-byte
String then appends twenty bytes. Both check every retained byte after collection
and reclaim the entire graph. Setup allocates the Array and shared append operand
before timing. Construction CPU includes GC; these component batches have no
warmup. Exact retained String storage excludes the common Array/operand baseline.
Peak RSS is the executable's post-exec `/proc/self/status` VmHWM, including setup;
managed byte accounting excludes allocator metadata and rounding. Report the two
separately, including any growth penalty from stranded embedded bytes.

## Measured results, 2026-10-11

Six rotations cover **864,000 timed HTTP requests plus 72,000 warmup requests**.
These are fresh paired controls in one binary, not comparisons against historical
binary layouts or absolute RSS values from earlier reports.

| Native control | Small CPU, µs/request | Small peak RSS, KiB | Streamed CPU, µs/request | Streamed peak RSS, KiB |
| --- | ---: | ---: | ---: | ---: |
| Vector writes, separate Strings | 52.81 | 550 | 73.80 | 544 |
| Vector writes, packed Strings | 51.29 | 544 | 71.98 | 544 |
| Cached keys + vectors, separate Strings | 45.15 | 582 | 63.23 | 586 |
| Cached keys + vectors, packed Strings | 44.79 | 572 | 62.55 | 572 |

With cached keys, packing reduces median peak RSS by **10 / 14 KiB** on the
small/streamed paths, about **1.7% / 2.4%**. The paired sample ranges do not overlap:
580–584 versus 572–576 KiB small, and 584–588 versus 572–576 streamed. Without
cached keys, the small median falls 6 KiB and the streamed median is unchanged.
The packed cache-enabled path still uses 28 KiB more median RSS than the packed
uncached path. Packing does not eliminate the cache premium.

**There is no established HTTP CPU gain from packing.** Cache-enabled medians fall
0.8% / 1.1%, and uncached medians 2.9% / 2.5%, but every paired CPU range overlaps.
Cached/packed median throughput is 3973 / 3448 requests/s, versus 3980 / 3461 for
cached/separate; median p99 is 0.323 / 0.387 ms, versus 0.310 / 0.372 ms. All 72
batches meet the common 1 ms p99 budget, with a maximum observed p99 of 0.619 ms.
These measurements do not establish a throughput or latency improvement.

Cached paths retain exactly **19 managed allocations/request**, the same 374
collections per 12,000 requests, and the same roughly 65.5 KiB accounted managed
heap peak. Packing changes the **eleven separate String-buffer allocator calls
per ordinary request to zero**. Without caching it changes approximately 22
buffer calls/request to zero, while managed allocations remain about 30/request.
No timed HTTP batch spills a String: mutable values still have distinct headers,
and larger response payloads are existing frozen literals created before timing.
The zero counter is specific to String byte buffers, not all allocator activity.

Twenty-four fresh storage-component samples retain 32,768 Strings each:

| Storage component | Separate | Packed | Interpretation |
| --- | ---: | ---: | --- |
| Fixed: retained String bytes | 2,785,280 | 2,785,280 | Same managed storage |
| Fixed: separate buffer calls | 32,768 | 0 | One host call removed per String |
| Fixed: peak RSS, KiB | 4198 | 3604 | **594 KiB / 14.1% lower RSS** |
| Spill: retained String bytes | 3,145,728 | 3,211,264 | **65,536 extra bytes**, two per String |
| Spill: buffer calls | 65,536 | 32,768 | Initial call removed; growth still allocates |
| Spill: peak RSS, KiB | 4800 | 4800 | No median resident saving |

Fixed-graph RSS ranges do not overlap: 4192–4200 versus 3604–3608 KiB. The common
setup peak is 512 KiB. This is evidence that physical allocation layout can lower
RSS while managed objects and byte accounting remain identical. It is a
storage-only component, not a Rails application prediction.

Fixed-graph median construction CPU falls from 3.186 to 2.598 ms (18.5%), with
slightly overlapping ranges. Spill construction falls from 4.833 to 4.004 ms
(17.1%), with separated ranges. These are short, cold construction measurements;
they do not establish sustained application throughput. Every retained byte and
complete graph reclamation is checked outside timing.

The separate layout remains the default and packing remains selectable. The
results support a bounded memory-layout option, not an assumption that every
initially short String stays short. A next memory experiment can examine the
64-byte object header itself, including metadata density; that would require
regenerating all native fragments and repeating ABI/lifetime checks.

Selected records preserve all samples and provenance:
[build](results/owned-string-layout-2026-10-11-build.json),
[storage/HTTP verification](results/owned-string-layout-2026-10-11-verify.json),
[differential regressions](results/owned-string-layout-2026-10-11-regressions.json),
[measurements](results/owned-string-layout-2026-10-11-benchmark.json), and
[independent Rails baseline](results/owned-string-layout-2026-10-11-rails.json).
Verification covers 1860 application/protocol requests across 28 configurations,
nine Rack::Lint cases, twelve cancellation processes, four IO/key/budget probe
configurations, and twelve layout/retained-graph probe rows. **215,484 differential
comparisons** (138,460 writer plus 77,024 forwarding) and **32 forwarding/root
configurations** pass in both layouts and optimized/sanitized builds. Leak detection
and UBSan remain clean. The CRuby Rails baseline passes twelve tests and 48
assertions; native Rails compatibility is still future work.

## Reproduction

Use the pinned compiler image from the native HTTP report, without installing a
host Ruby/compiler. Commands run sequentially:

```sh
python3 tools/owned_string_layout.py build
python3 tools/owned_string_layout.py verify
python3 tools/owned_string_layout.py regressions
python3 tools/owned_string_layout.py benchmark --repeat 6 --requests 12000
python3 tools/rails.py upstream-test --runtime compiler
```

The build reuses existing HTTP/forwarding generated artifacts, after checking their
fixture hashes. Regenerate all fragments whenever the object/state-prefix ABI
changes; fixture hashes alone do not prove ABI compatibility. From a fresh
checkout, generate those first with
`python3 tools/owned_http.py build` and `python3 tools/owned_object_forward.py build`.
Optimized native binaries use O3 and static linking; sanitizer binaries use O1,
address/undefined sanitizers and leak detection. Containers use the pinned Ruby
4.0.7/LLVM 22.1.3/Rack 3.2.4 image, read-only mounts during verification/timing,
network isolation, a 1 GiB memory limit and user 1000:1000. Records include source,
generated-program/LLVM, and all tested binary hashes.
