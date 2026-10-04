# Tumbler semantic diagnostics

**Status: proposed, not implemented.** Scheduled after the current performance
optimization work in the [roadmap](roadmap.md). Runtime CPU and memory remain
the immediate priority; this proposal does not start a diagnostic implementation.

## Objective

Expose Ruby execution facts and Tumbler's optimization decisions through a stable,
structured interface useful to humans and coding agents. Render readable messages
deterministically from the same records used for machine output. No embedded LLM
or probabilistic explanation service belongs in the trusted diagnostic path.

Dynamic failures can require substantial reconstruction: which value reached a
call, which assumption failed, whether an effect changed a dependency, and how
execution resumed. Tumbler's semantic IR, guards, and continuation contracts can
provide some of this evidence directly. Better feedback may shorten repair loops;
language-generation cost and agent productivity remain hypotheses to measure.

The first target is semantic diagnostics, not an interactive debugger. The records
may later support debugger work without requiring a graphical interface,
breakpoints, time travel, arbitrary object inspection, or full execution tracing.

## Three kinds of evidence

Keep these distinct in the schema and renderer:

| Evidence | Example | What it establishes |
| --- | --- | --- |
| Compiler decision | Borrowed identity prevents returning a newly materialized String. | Why a candidate was rejected during analysis. |
| Runtime observation | An input's encoding fails a String guard at a checkpoint. | What was checked and observed during this execution. |
| Ruby outcome | Generic execution raised an exception at a call. | What execution actually did, where observable. |

A failed guard is not a Ruby error. Safe fallback is normal execution and usually
does not require changing the source. Classify actionability separately as a
performance opportunity, compatibility limitation, correctness problem, or
informational event. Ordinary successful fallback belongs in explain mode rather
than flooding default output.

Do not claim the selected owner of a method that has not been dispatched. A
built-in dependency check failing does not by itself reveal the replacement's
owner, visibility, alias history, or implementation. Unsupported or unavailable
facts must remain explicit rather than inferred.

## Observation and causality

Current String guards inspect state at the checkpoint after effects. They do not
record a before-callback snapshot of method definitions or input metadata.
Consequently, an initial event may report:

```text
The String#+ dependency did not satisfy the compiled assumption at the
checkpoint following this callback. The original Ruby suffix was selected.
The callback was not repeated.
```

It must not claim that String#+ changed during that callback. Before-and-after
observations would support a later statement that a change was observed across
the effect boundary. Direct attribution to the callback needs additional evidence:
execution may yield, and another thread may change a global dependency.

Also distinguish a local binding being replaced, an object's bytes or encoding
being mutated, and a singleton class changing lookup. Avoid the generic claim
that an input object "changed class" when the evidence only shows a different
value in its local slot.

General nil-origin tracking, exact lookup explanations, refinements, and complete
mutation history exceed the current machinery. Add them only when the compiler or
runtime can collect the corresponding evidence safely.

## Compiler contracts as diagnostic metadata

Attach structured proof obligations and fallback contracts to compiled regions:

- source operations and candidate identities;
- required method definitions, input shapes, encodings, and arithmetic bounds;
- effects, checkpoints, live values, snapshots, and identity requirements;
- virtual constructions, materialization points, and commit boundaries;
- where generic execution can resume and which effects must not be repeated.

Runtime events reference this metadata. Optimization reports, diagnostics,
compatibility tests, and a future debugger should share these facts rather than
maintaining separate explanations that can drift from implementation.

Multiple candidates may exist for one continuation. An Integer candidate rejecting
a String followed by a successful String candidate is not an overall fallback.
Distinguish candidate rejection, selected specialization, and all-candidates
rejected. Report the first guard that actually rejected each candidate; do not
evaluate extra guards solely to gather more reasons.

## Event schema and source mapping

Use stable semantic codes, a versioned schema, and explicit evidence categories.
The following is illustrative, not a published schema or existing CLI output:

```json
{
  "schema_version": 1,
  "code": "TMB2001",
  "kind": "candidate_rejected",
  "evidence": "runtime_observation",
  "source": {
    "file": "app/services/header.rb",
    "byte_start": 410,
    "byte_end": 423,
    "line": 18,
    "column": 3
  },
  "region_id": "region-2",
  "candidate_id": "string-return-1",
  "guard_id": "guard-4",
  "reason": "builtin_method_dependency_unsatisfied",
  "facts": {
    "expected_definition": "builtin:String#+"
  },
  "action": "try_next_candidate",
  "actionability": "performance_opportunity",
  "source_change_required": false
}
```

A correlated continuation event records the selected path, including generic
suffix selection and prefix-replay policy. Distinguish selecting a fallback from
the fallback completing successfully; Ruby execution can still raise or throw.
Likewise, selecting materialization is different from allocation completing.

Preserve Ruby AST byte spans through analysis and lowering, with mappings for
calls, effect boundaries, guards, constructions, and materialization. Existing
line-oriented metadata needs extension. Define columns explicitly, such as
one-based UTF-8 byte columns; byte ranges should be zero-based and end-exclusive.

Identify source content and compiled artifacts separately from source paths. Use
deterministic region/value/guard IDs and invocation-local event sequences. Do not
use object addresses as stable IDs or promise a deterministic total ordering
across threads. Record facts as observed, proven by the compiler contract, or
unknown; causal assertions need their supporting observations.

Codes name semantic conditions rather than wording. Proposed groups are TMB1xxx
for execution observations, TMB2xxx for guard/candidate decisions, TMB3xxx for
representation, TMB4xxx for lookup dependencies, and TMB-COMPAT-xxx for compatibility
boundaries. Freeze meanings once published and document schema evolution.

## Collection and rendering

```text
compile-time contracts and source table
                 +
bounded runtime event collection
                 |
       structured semantic records
                 |
       deterministic text / JSONL renderers
```

Separate verbosity from format. Proposed verbosity modes are default and explain;
formats are text and JSON Lines. CLI names such as `--explain` and
`--diagnostics=jsonl` are provisional. Default output covers actual errors and
actionable compatibility issues. Explain includes rejected candidates, selected
paths, guard outcomes, representation decisions, and materialization.

Collection must obey the optimized region's effect discipline:

- Never call arbitrary Ruby `inspect`, `to_s`, or user lookup hooks for diagnostics.
- Collect bounded primitive facts through trusted operations already justified
  at that boundary; do not add Ruby allocations, callbacks, or safepoints inside
  a region relying on their absence.
- Prefer a preallocated buffer owned by the execution context, with rendering at
  a safe outer boundary. Bound storage and report saturation/dropped-event counts.
- Preserve roots and lifetimes. Do not retain raw object pointers for later
  inspection or collect application values by default.
- Preserve exceptions and cleanup. Once final String allocation begins, logging
  must not enable bailout or effect replay. Diagnostic transport failure must not
  replace the application's result or exception.

Detailed snapshots may scan strings, change cached metadata, or add retention
costs. Treat them as a separately measured opt-in capability. Aim to eliminate
disabled instrumentation where practical; otherwise measure its branch/storage
cost. Neither disabled nor enabled overhead should be assumed negligible.

## Compatibility boundaries

Preserve observable Ruby semantics, or document an explicitly selected deployment
restriction. Allocation elimination can differ under ObjectSpace, allocation
tracing, finalizers, allocation failure, and implementation-specific GC or tracing
observations. These are observable behaviors, not automatically accidental ones.

Document supported observations, detection coverage, and the available fallback
or restriction in machine-readable compatibility metadata. Prefer automatic
fallback where a known observer mode can be reliably detected and handled. Do not
promise detection of every observer, including indirect calls or native extensions.
Distinguish an observer actually enabled from a statically possible observation.

An optimization-success event describes the selected transformation, not a claim
of application speed or RAM improvement. Current materialized continuations save
objects against their staged control without establishing an end-to-end Rails
CPU or memory win; diagnostic wording must retain that distinction.

## First implementation milestone

After performance optimization, start with the current scalar and String-returning
continuations. Keep candidate selection, guard order, and fallback behavior intact.

1. Preserve source spans and stable region/candidate/guard identities.
2. Expose structured compile-time rejection reasons, including borrowed identity,
   snapshot requirements, and unsupported terminal-region shapes where known.
3. Give existing runtime guards bounded reasons: unsupported String shape,
   unsatisfied built-in dependency, encoding mismatch/dummy encoding, unsupported
   code range, and arithmetic/construction overflow.
4. Record selected specialization, generic suffix selection, commit boundary,
   materialization completion, and no-prefix-replay contracts where established.
5. Add bounded opt-in collection and deterministic text/JSONL rendering.

Before-and-after mutation history, richer method ownership, value provenance,
general exception explanations, and additional compatibility observers are later
milestones. They must not delay exposing facts already available.

## Verification and acceptance

Keep semantic event assertions separate from renderer fixtures. Trigger each
supported condition and assert its code, evidence, source span, candidate identity,
and actual runtime response. Include multiple-candidate success, generic fallback,
callback-once behavior, singleton lookup, encoding changes, snapshots, identity,
exceptions/throws, GC/compaction, and bounded-buffer saturation. Concurrent tests
should verify isolation without assuming a global event order.

Run existing continuation and Rails behavior checks with diagnostics disabled and
enabled. Compare application outputs, identities, effects, exceptions, and cleanup;
account separately for diagnostic storage costs. Replay known records through both
renderers and verify that they expose the same facts. Measure CPU, allocations,
RSS/peak RSS, artifact size, and disabled/enabled overhead against identical
compiled controls under pinned runtime settings. Establish an overhead budget from
those controls before accepting the implementation.

The milestone succeeds when an agent can determine which assumption failed,
where, what was observed, which path Tumbler selected, and whether a source change
is required without parsing prose or reading compiler internals. Unknown history
must remain unknown, and no new optimization or compatibility claim is implied.

Longer term, extend the existing pinned-CRuby differential harness with a defined
set of semantic observations. A mismatch report should identify the earliest
observed divergence, without claiming it is the first divergence in unobserved
execution. This can support fuzzing and gem compatibility work without becoming
a general tracing engine.
