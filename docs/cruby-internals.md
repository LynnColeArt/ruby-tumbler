# CRuby boundary investigation

The candidates below are now implemented and compared in the subsequent
[production boundary experiment](rails-boundary.md). Its results supersede these
isolated measurements for application performance decisions.

On 2026-10-04 we inspected the exact CRuby revision used by the Rails milestone,
then ran isolated C API kernels and an untimed probe of the existing tag binaries.
The strongest next candidate is **removing the ancestors Array from Tumbler's
SafeBuffer guard**. A public CRuby predicate is about **41x faster** in the isolated
comparison and allocates no Ruby object. Another candidate is selecting ordinary
call APIs for sends without keywords. These are diagnostic kernels and proposed
compiler changes; **no new whole-request improvement is established**.

## What the pinned implementation does

Revision `229531a6cfbf07e3caef30dbac24a2a3f3fed482` matches CRuby 4.0.7's runtime
description. Downloaded files, URLs, and hashes are retained in
[the source manifest](results/cruby-internals-source.json). The actual loaded
library's relevant functions are retained as
[disassembly](results/cruby-internals-api-disassembly.txt).

Constant instructions already have inline caches keyed to lexical context. A hit
returns the stored value; mutations clear affected caches by constant ID. Tumbler's
constant-only Proc retains that VM machinery. The warm constant Proc records
**zero constant-cache misses** over 2.2 million calls per JIT configuration and
observes a later replacement. This points toward the Proc/VM transition as a
target rather than repeated namespace search. It does not justify caching values
independently of CRuby's invalidation. See
[the cache implementation](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/vm_insnhelper.c#L6566)
and [constant invalidation](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/vm_method.c#L330).

Ordinary C method calls also use a global call cache. Here, `rb_funcallv` and
`rb_funcallv_public` take a direct fast path when the cached method is callable,
while keyword-capable variants enter `rb_call0` even with `RB_NO_KEYWORDS`.
Both families have caches; their successful dispatch paths differ. Tumbler
currently uses keyword-capable APIs for every direct bridge, preceded by another
lookup for its visibility/missing-call check. See
[the call paths](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/vm_eval.c#L1051).

`rb_mod_ancestors` builds an Array and fills it by walking the class chain.
Tumbler calls it on every successful SafeBuffer fusion guard to detect a shadowing
`ActiveSupport` binding. That allocation comes from our guard choice. See
[Array construction](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/class.c#L2088).

`rb_const_defined_from` walks the chain directly, accepts private bindings, and
excludes a binding found on Object when starting from another class. It avoids
an ancestors Array. It is a candidate shadowing predicate **while a valid Object
binding exists**. Without that precondition, traversal can continue beyond Object
and differ from our loop's explicit stop. A replacement must retain root identity,
autoload checks, and all other SafeBuffer guards. See
[the predicate](https://github.com/ruby/ruby/blob/229531a6cfbf07e3caef30dbac24a2a3f3fed482/variable.c#L3796).

## Isolated measurements

The C extension runs 200,000 calls per operation after 2,000 warmup calls.
Eleven fresh processes per configuration rotate eleven operations through every
position. Measurement functions are captured ahead of the region to avoid
unrelated cold constant instructions in the cache census. CPU is process CPU
time; collection remains enabled. Object counts are distinct from retained memory.

| Operation | YJIT median ms / 200k | JIT-off median ms / 200k | Ruby objects / call |
| --- | ---: | ---: | ---: |
| Public keyword API, no keywords | 3.773 | 3.817 | 0 |
| Public ordinary API | 3.029 | 2.910 | 0 |
| Visibility guard + public keyword API | 5.127 | 5.176 | 0 |
| Visibility guard + public ordinary API | 4.320 | 4.332 | 0 |
| Implicit keyword API, no keywords | 3.756 | 3.742 | 0 |
| Implicit ordinary API | 2.867 | 2.931 | 0 |
| Literal Proc through C API | 4.355 | 5.287 | 0 |
| Warm constant Proc through C API | 4.368 | 5.725 | 0 |
| String ancestors Array | 87.606 | 90.157 | 1 |
| Current Array-based shadow predicate | 92.782 | 92.085 | 1 |
| Candidate direct shadow predicate | 2.277 | 2.224 | 0 |

Keeping the visibility check, ordinary public dispatch uses about **16% less CPU
in this boundary kernel**. The shadow predicate uses **40.7x / 41.4x less CPU**,
eliminating one Array. Kernels use core String's chain and a trivial attribute
reader; Rails has more modules and larger method bodies. Some dispatch timing
ranges overlap. These ratios cannot be multiplied into an application speedup
or interpreted as a RAM reduction. Full ranges and processes are in
[YJIT results](results/cruby-internals-api-yjit.json) and
[JIT-off results](results/cruby-internals-api-off.json).

Predicate cases cover a direct String binding, private binding, included module,
prepended module, pending autoload, and inherited Object binding. Each mutation
runs in a fork. The autoload file raises if executed: neither predicate loads it.
A constant replacement check verifies that the Proc sees the new object and
invalidation occurs. The 22 processes pass **660 API/result assertions**. These
are scoped checks, not the full tag/dispatch compatibility suite.

## Count the existing compiled path

The untimed LD_PRELOAD diagnostic counts selected API calls whose caller address
belongs to a `tumbler_class.so`. It runs the actual compiled
`content_tag_string('a', 'value', nil, false)` and checks output, class, encoding,
and safety against original Ruby. Each mode runs 200 warmup calls, then 5,000
checked tags. All tags fuse and active frame counters return to zero.

| API or path / tag | Bridge | Lexical | Rooted |
| --- | ---: | ---: | ---: |
| Ancestors Array API | 1 | 1 | 1 |
| Basic-method checks | 2 | 2 | 2 |
| Direct public keyword API | 1 | 1 | 1 |
| Constant Proc API | 0 | 1 | 1 |
| Constant context bridge | 1 | 0 | 0 |
| Native frame-owner entry | 0 | 0 | 1 |

The runs pass **15,012 checks**, including **15,000 tags**. Binary hashes match the
preceding production milestone exactly. This counts selected boundaries, not
every function or Rails operation. Complex tags take different paths. Source
and counts establish one Array on this successful guard; the untimed diagnostic
does not establish its application CPU share. See [counts](results/cruby-internals-tags.json).

The first probe interposed `rb_method_boundp`, whose address anchors our ELF
lookup proof. That correctly disabled fusion; the all-fused assertion rejected
the run. The corrected probe leaves that symbol intact. Failed runs are not
used as evidence. No interposer is loaded during the isolated timing processes.

## Next experiment

1. Add an independent direct-shadow-predicate control. Validate the Object
   binding before the predicate; retain visibility, autoload, method-entry,
   allocation-function, and encoding guards. Run adversarial tag fixtures and
   compaction/stress-GC cases.
2. Independently select ordinary dispatch APIs only for sends without keywords.
   Retain keyword handling and the private/protected/missing context fallback.
   Reuse dispatch fixtures, including replacement and positional Hashes.
3. Measure each control and their combination with frozen production HTTP
   controls, matched load, source/binary hashes, CPU, allocations, latency, and
   RSS. Investigate supported constant-cache integration afterward if justified.

The inspection identifies concrete targets without establishing a new CRuby bug
or requiring a runtime fork. These candidates can use existing public APIs.

## Reproduction and environment

```sh
python3 tools/cruby_internals.py source
python3 tools/cruby_internals.py build
python3 tools/cruby_internals.py api --jit yjit
python3 tools/cruby_internals.py api --jit off
python3 tools/cruby_internals.py tags
python3 tools/cruby_internals_audit.py
```

Tag diagnostics require existing `build/rails-entry/tag-{bridge,lexical,rooted}`
units and prepared `work/rails-production`. See [the preceding milestone](rails-entry.md).
Disassembly uses `llvm-objdump --disassemble-symbols=rb_funcallv_public,rb_funcallv_public_kw,rb_funcallv,rb_funcallv_kw,rb_mod_ancestors`
on `/usr/local/lib/libruby.so.4.0` in the same image.

Image: `sha256:aeeb70b16a379d119ac15c63aa097e41b3b2c63f1fe27d4235f5470ae53d569e`.
CRuby 4.0.7, Prism, x86_64-linux-musl; Clang/LLVM 22.1.3. Diagnostic extensions
use `-O2 -fPIC`, public headers, and the same shared Ruby library, SHA-256
`99a0f56297c9b5f39b0fc75119e74842e49685a370aaa9acaa5399cb51d675f0`.
Host: AMD Ryzen 5 5600X, Linux 7.0.0-38-generic, x86_64, CPU unpinned. Containers
use the existing no-network, read-only, 1 GiB setup. Source download uses network
access separately. The unchanged fixture remains `mfmfuyu/store` at
`32aa59370d4dd010ee2a5e21beea12adfc2bc9c4`, Rails 8.1.2.
This study adds no HTTP measurements or runtime/compiler behavior changes.
See [the audit](results/cruby-internals-audit.json) for hashes and checks.
