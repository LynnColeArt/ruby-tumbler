# Container host-allocation experiment

This experiment isolates initial Array/Hash storage from compiler execution and
root placement. All three policies run in the same executable, with live binding
masks, native methods/blocks, the same driver, and identical logical work budgets:

| CLI mode | Initial payload storage |
| --- | --- |
| `native` | Separate header and buffer |
| `inline` | Payload packed beside every container header |
| `inline-small` | Packed only for capacities of at most four entries |

The bounded policy is new. Array entries occupy one value slot and Hash entries
two. It bounds an inline Array's original payload at 32 bytes and a Hash's at
64 bytes on this 64-bit target. Larger initial capacities use separate buffers.
Empty containers keep their existing behavior: no initial buffer, then ordinary
growth. The policy is selectable through runtime mode, without changing Ruby
syntax or container identity.

Headers stay nonmoving. An inline container that outgrows its initial storage
spills into an external buffer and retains the original payload in its header
allocation. Subsequent growth uses realloc. Accounting includes both storage
regions, and tracing follows only the current logical elements, including after
clear. Bounded inline storage limits this stranded payload; it does not eliminate
spills for small containers that subsequently grow.

The `cell_allocations` counter counts successful initial-buffer malloc and growth
malloc/realloc calls, separately from managed-object allocations. Packing a fixed
container removes its buffer allocator call, while preserving its one header
allocation and its logical payload bytes. This is a host allocator cost change,
not object elimination. The streaming Rack adapter now selects these policies
explicitly too, allowing its delivery checks to exercise the intended storage.

## Storage and correctness probes

Standalone ASan/UBSan probes use collection stress for all three policies. They
check stable Array/Hash identity through growth, child
aliases, retained cycles, clear/reclamation, and exact owned storage accounting.
A masked-root check also exercises bit 63 and reads a binding after it is updated.

The growing-container probe starts a 32-element Array, grows it to 33 elements,
and fills a four-entry Hash with six references to that Array. Capacities grow to
64 and eight respectively. It retains the two objects and then checks complete
reclamation, including the self-referencing Array after the Hash is cleared:

| Policy | Buffer allocator calls | Retained owned bytes |
| --- | ---: | ---: |
| Separate | 4 | 768 |
| Unrestricted inline | 2 | 1,088 |
| Bounded inline | 3 | 832 |

Bounded inline avoids the large Array's stranded 256-byte initial payload; the
small Hash still strands 64 bytes after spilling. These are exact probe storage
counts, not process RSS. The compiled large-array fixture uses 16 initial entries
to stay within the current frontend's existing literal limit.

The compiled Ruby cases cover fixed/nested containers, small and large spills,
growth from empty, Hash growth, aliases, cycles, callback collection and failures.
The existing full graph corpus also runs in the bounded mode, including deep
chains, canonical keys, mutation, freezing and cyclic graphs.

The assembled corpus has 5,680 operations, compared to ordinary Ruby and YJIT
through 12 distinct controls in optimized and sanitizer builds: **136,320
comparisons**. Earlier rebuilt integer/graph/consumer suites contribute 60,926,
and the bounded policy adds 1,334 full graph comparisons, for **198,580 total**.
Streaming adapters pass **4,060 Rack::Lint cases**, including both inline policies
in both builds. Allocation/instruction/activation contracts, expansion-budget
rollback, syntax rejection, retained closures and cancellation probes pass. The
Rails baseline passes 12 tests and 48 assertions.

## Matched CPU measurements

One longer set has 120 timed samples: ten workloads, three policies, four rotated
fresh-process repetitions, CPU 4 on the shared host and 2,000 warmup calls.
Compilation and verification finished before timing. Each policy uses the same
binary and compiler/native/root strategy. Checksums match, and streaming output
hashes and byte counts match. These are in-memory components with an acyclic
checksum driver, not HTTP or Rails throughput measurements.

Median process CPU seconds:

| Workload | Calls | Separate | Inline all | Inline small |
| --- | ---: | ---: | ---: | ---: |
| stream-small | 1,600,000 | 1.957707 | 1.726460 | 1.689319 |
| stream-large | 240,000 | 0.382447 | 0.359599 | 0.345320 |
| stream-failure | 1,600,000 | 1.640721 | 1.356876 | 1.372265 |
| fixed-small | 4,000,000 | 0.856627 | 0.563474 | 0.571818 |
| nested-small | 2,000,000 | 1.387010 | 1.117805 | 1.079272 |
| grow-small | 800,000 | 0.541180 | 0.536638 | 0.530394 |
| fixed-large | 2,000,000 | 0.869470 | 0.810366 | 0.866588 |
| grow-large | 2,000,000 | 1.512080 | 1.805192 | 1.440571 |
| grow-empty | 800,000 | 0.481470 | 0.487155 | 0.482089 |
| grow-hash | 1,600,000 | 1.026022 | 1.065712 | 1.076602 |

Bounded inline reduces median small-stream CPU **13.71%** and failure CPU
**16.36%**. Their ranges do not overlap the separate-buffer control: small
1.599–1.769 versus 1.898–2.004 seconds, failure 1.331–1.410 versus
1.598–1.714. Nested-small CPU falls **22.19%**, also with non-overlapping ranges.
Fixed-small's median falls **33.25%**, although one bounded-policy sample raises
its range enough to overlap the separate control slightly. Large-stream's
median falls **9.71%**, with overlapping ranges, so that result is inconclusive.

Unrestricted inline improves fixed-large CPU **6.80%** with non-overlapping
ranges, but growing that Array reverses the benefit: **19.38% more CPU**,
128 extra retained bytes and 36 KiB more median peak RSS. Bounded inline keeps
the large allocation separate and preserves its original retained size; its
4.73% lower growth CPU median has slightly overlapping ranges. It does not
establish a separate growth optimization.

Growing a small Hash costs **4.93% more CPU** in bounded mode, with ranges
1.045–1.085 versus 1.013–1.040 seconds. Its initial four-entry payload remains
attached after spilling. Small-Array growth and growth from empty show no clear
CPU benefit. The bounded threshold is an implementation experiment, not a
proven universally profitable policy; per-allocation non-growth proofs are a
possible future refinement.

## Allocations and memory

Both inline policies remove two buffer allocator calls per streaming iteration;
managed allocations stay at two per call. Streaming peak/retained owned heap
and collection counts are identical across policies. Peak/retained owned bytes
are 65,519/2,247 for small and failure, and 65,527/26,631 for large. Median peak
RSS for separate/bounded is 740/728 KiB small, 776/768 large and 740/728 failure.
Those are small observed process-footprint differences, not managed-heap savings.

Fixed-small removes one buffer allocator call per return, nested-small four,
without eliminating any managed objects. Bounded fixed-large/grow-large uses
the same buffer call counts as separate storage. Growing-small retains 24 extra
owned bytes and peak RSS rises 20 KiB; growing Hash retains 64 extra bytes and
peak RSS rises 34 KiB. Growth from empty has identical retained bytes and buffer
calls. Peak managed heap is affected by collection timing and can stay flat
while retained payload and process RSS increase; the metrics are kept separate.

Keep all three controls available, with separate storage still the default.
Bounded inline is a useful option for measured fixed/small-container paths, but
its growth losses prevent a broad default recommendation. This closes the third
experiment in the current optimization round. Next work moves to general
object/class dispatch and a native Rack network milestone, rather than more
allocator parameter tuning. A complete Rails runtime remains future work.

## Reproduction and records

```sh
python3 tools/owned_allocations.py build
python3 tools/owned_allocations.py roots
python3 tools/owned_allocations.py regressions
python3 tools/owned_allocations.py verify
python3 tools/rails_milestone.py upstream-test
python3 tools/owned_allocations.py benchmark --repeat 4 --scale 4
```

The pinned image is
`sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`,
with Ruby 4.0.7, LLVM/Clang 22.1.3, GCC 15.2, musl and Rack 3.2.4.
Optimized binaries use LLVM O3/static linking; standalone probes use Clang O1
with ASan/UBSan. Containers are read-only and network-disabled, with 1 GiB
memory, 128 processes and user 1000:1000. The selected binary includes all
policies; its file size is 1,572,968 bytes, including debug data. It differs in
source from earlier binding fixtures, so absolute timings across those reports
must not be treated as a matched compiler-version comparison.

Selected records: [verification](results/owned-allocations-2026-10-06-verify.json),
[storage/root probes](results/owned-allocations-2026-10-06-roots.json),
[earlier and bounded graph regressions](results/owned-allocations-2026-10-06-regressions.json),
[timing](results/owned-allocations-2026-10-06-benchmark.json) and
[Rails baseline](results/owned-allocations-2026-10-06-rails.json). Records carry
source hashes, versions, samples and controls; compiler/runtime sources stay
unchanged throughout this experiment. Historical results are preserved.
