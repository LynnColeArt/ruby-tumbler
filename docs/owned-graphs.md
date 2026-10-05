# Shared containers and native response graphs

The standalone runtime now supports Arrays, ordered Hashes, shared children, and
cycles. Interpreted and compiled methods use the same objects and collector.
An unchanged Ruby `response(value)` method produces status, headers, and body in
a static executable without CRuby. This is a bounded data-construction milestone;
Rack and Rails execution, an embedded server, and general Ruby remain future work.

## Semantics before optimization

Array literals preserve element evaluation order and aliases. Supported operations
are single-Integer indexing and assignment, `<<`, `size`, `length`, `clear`,
`equal?`, `freeze`, `frozen?`, and structural `==`. Assignment preserves holes as
nil, negative indexing, and the tested exception precedence on frozen Arrays.
Integer indices fitting a signed machine word are accepted even when represented
as managed big integers; larger indices raise RangeError. Oversized stores raise
IndexError before attempting an impossible buffer allocation.

Hash literals and operations preserve insertion order, existing-key identity,
value aliases, lookup, replacement, `keys`, sizes, clearing, freezing, identity,
and recursive structural equality. This implementation deliberately uses linear
lookup and supports String, Integer, nil, and boolean keys. Hash/Array/custom
object keys and arbitrary `hash`/`eql?` overrides are outside the current domain.
They fail explicitly rather than selecting a different equality convention.

Two differential failures established details worth retaining as regression tests:

- CRuby evaluates all expressions in a Hash literal before inserting its keys.
  A later callback can change an earlier String key before its frozen copy is
  made. Literal insertion bypasses the public `Hash#[]=` method.
- Copied mutable String keys are canonicalized, so two Hashes can share the same
  frozen key. Caller-frozen Strings keep their original identity. Tumbler uses a
  weak scan of current heap objects and canonical literals for this bounded case;
  it does not introduce a permanent pool retaining every key ever encountered.

Index assignment parsing is enabled only in the owned backend's frontend subclass.
The existing CRuby backend's conservative assignment policy stays intact. Runtime
coverage remains explicit: accepted Ruby syntax does not mean every receiver type
or overload implements the named method. Integer and String `to_s` are supported;
other conversions and unsupported String APIs produce `TumblerUnsupportedOperand`.

## Tracing and retained ownership

Collection marks Array elements and both Hash keys and values. An intrusive gray
link in each object provides an iterative work list: no recursive C traversal or
GC scratch allocation is needed. Already marked objects are skipped, which handles
cycles and shared children. Exact roots include frame slots, native construction
slots, temporary primitive operands, external inputs, retained handles, the last
result, and literals. Generic slots still overestimate liveness.

Container capacity is included in owned byte accounting. Buffer growth can trigger
collection, so its owner and insertion operands must be rooted first. Mutable key
copying preserves both the original key and the new canonical key across allocation.
A separate sanitizer probe calls the C primitives with operands held only on the
C stack, establishing their rooting contract independently of VM/external roots.

The retained-chain test holds 20,001 Array objects, collects, and checks that all
survive. Dropping the handle restores the exact literal-only heap baseline. The
same contract covers Array cycles, Hash cycles, mixed cycles, and retained response
graphs. Unreachable cycles are reclaimed; clearing a container stops tracing its
old buffer contents. This remains a single-thread nonmoving mark/sweep collector,
without finalizers, closures, barriers, native gem pointers, or moving GC.

## Compiling construction

The compiler recognizes a bounded straight-line construction region containing
literals, local reads/writes, Array/Hash construction, String byte length,
Integer-to-decimal-String conversion, and proven pure String callees. Static slot
types are derived under String input guards. Other input types or unsupported
regions execute the generic bytecode body.

Generated C keeps all intermediate values in a published root frame. It constructs
real mutable containers and preserves shared references; it does not flatten
identity away. Errors leave that frame once. There is no restart after allocation
or executed effects. Effectful callers continue in the VM and may enter a compiled
response callee after a callback.

A graph candidate records its root, transitive method dependencies, and core
operators. Method replacement, removal, visibility, and supported core changes
select current generic execution when needed. This work also fixes a prior tagged
forwarding shortcut that omitted its callee dependency. Replacing `identity` now
invalidates `forward`, including the graph that calls it.

The test fixture includes a small `call(env)` route over Hash values. Its responses
are compared to Ruby. Three native response graphs are additionally decoded by an
explicit Ruby host adapter and passed through Rack 3.2.4's `Rack::Lint`, including
body enumeration and exact Content-Length checks. This verifies response data;
Rack is executing in the host adapter, not inside the owned runtime. Streaming,
`close`, middleware, Rack environment completeness, I/O, and concurrency are not
implemented by this milestone.

## Independent controls

| Mode | Execution | Initial container storage |
| --- | --- | --- |
| `generic` | Bytecode only | Separate header and cells |
| `leaf` | Native scalar/String/tagged callees; bytecode constructor | Separate header and cells |
| `uncached` | Native graphs; rescanned proofs | Separate header and cells |
| `native` | Native graphs; cached proofs | Separate header and cells |
| `inline` | Same native graphs and cached proofs | Cells packed beside the header |

The `leaf` control isolates native construction from earlier String optimization.
For the response fixture, bytecode executes 20 root instructions while its native
constructor executes zero VM instructions. Both retain five managed result objects.
The completely generic renderer constructs eight managed objects per response;
the three removed objects come from existing String fusion, not the new constructor.
Input token allocation is excluded from benchmark counts.

Packing initial cells beside their container removes three separate cell-buffer
allocator calls per response, without changing five managed object allocations or
logical retained bytes. Objects remain nonmoving. Growth spills to an external
buffer and leaves the original inline storage in the object; accounting includes
both. This can increase retained capacity for growing containers. The layout is
opt-in because removing allocator calls alone has not established a consistent
CPU/RSS improvement.

## Measured costs

The final run contains **72 fresh-process samples**. Median process CPU seconds
per batch follow; full CPU/wall ranges, checksums, allocation counters, collection
counts, RSS, and retained owned bytes are in the timing record.

| Workload | Calls | VM | Native leaves, VM constructor | Native constructor | Inline cells | Ruby, JIT off | Ruby, YJIT |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Response, 64 input bytes | 1,000,000 | 1.449797 | 0.920410 | 0.862883 | 0.939012 | 1.751371 | 1.316446 |
| Response, 8,192 input bytes | 100,000 | 1.497762 | 0.444963 | 0.443186 | 0.473921 | 1.311472 | 1.297247 |
| String identity, 64 bytes | 5,000,000 | 0.087662 | 0.039165 | 0.038551 | 0.038354 | 0.862394 | 0.463941 |

Compiling the small constructor reduces its median CPU by about **6%** versus the
native-leaf control with the same C driver (0.920410 to 0.862883 seconds). Their
four-run CPU ranges do not overlap in this run. The large response shows no
meaningful constructor benefit (0.444963 versus 0.443186); copying and collection
dominate. The earlier String optimization supplies most of the improvement from
the fully interpreted response and removes three managed objects per call.

Inline cells remove three separate buffer allocator calls per response, but the
small fixture's median CPU is higher than ordinary native construction and large
ranges overlap. Peak RSS does not consistently improve. Keep this layout opt-in.
Native leaves and constructors retain the same five result objects; packing their
cells does not reduce logical payload bytes. An inline-to-external spill retains
its initial storage as well as the new buffer, which can worsen memory for growth.

Identity controls show the different C/Ruby driver floors. Their ratios must not
be reported as compiler-only gains or subtracted from other timings. Ruby's graph
checksum additionally allocates bookkeeping objects included in GC.stat. The owned
managed-object counter excludes its C driver scratch. These are scoped fixture
measurements, not compatible-runtime or Rails memory comparisons.

## Evidence and reproduction

The [graph verification record](results/owned-graphs-2026-10-04-verify.json),
[prior-runtime regression record](results/owned-graphs-base-2026-10-04-verify.json),
and [timing record](results/owned-graphs-2026-10-04-benchmark.json) contain the image
ID, source hashes, checks, tool versions, and all samples. The initial runtime's
older results remain preserved separately.

The graph corpus contains **667 operations**, producing **6,670 comparisons**.
The prior-runtime corpus contributes **13,040**, for **19,710 total**. The optimized
static executable is **558,968 bytes** including debug information.

Verification compares unchanged fixture methods against CRuby 4.0.7 with YJIT off
and on, across all five owned modes and both optimized and ASan/UBSan builds.
Sanitizer runs enable leak detection; intentional fault probes verify the installed
sanitizer libraries. The diagnostic graph transport uses breadth-first IDs to
observe aliases and cycles without recursive serialization. Deep graphs use a
retained handle to avoid conflating GC behavior with transport cost.

Timing uses fresh processes on CPU 4, four rotating repetitions, 2,000 warmup calls,
and the pinned LLVM/Clang 22.1.3 image. Each batch includes execution and a matched
acyclic response checksum. The C driver is identical across owned variants. The
Ruby driver and its graph-checksum bookkeeping have different costs, so comparisons
to Ruby describe complete fixtures rather than isolated compiler performance.
There is no new Rails CPU, memory, latency, or network-throughput result here.

```sh
python3 tools/owned_runtime.py build
python3 tools/owned_runtime.py verify --cpu 4
python3 tools/owned_graphs.py verify --cpu 4
python3 tools/owned_graphs.py benchmark --cpu 4 --repeat 4
printf 'save 0 response s:6869\nforget\ncollect\ncall identity v:0\n' | build/owned-runtime/tumbler_owned native
```

The subsequent [consumer experiment](owned-consumption.md) now checks partial
byte accounting and retained chunks, compiles the reduction, and eliminates
construction when a pure terminal scalar consumer needs only derived lengths.
The [output-writer experiment](owned-writer.md) now copies actual body fragments
into retained String destinations with alias and partial-write controls. Network
byte delivery remains open. Grow
Ruby-defined closures, exception unwinding, and class/method lookup before claiming
a compatible Rack executor. Keep the production Rails corpus as the application
gate. Representation experiments should preserve dynamic behavior and demonstrate
CPU or memory improvements with these independent controls before becoming defaults.
