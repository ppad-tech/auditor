# ARCH3: Call Handling and Inter-Procedural Boundaries

## Problem

The tool claims "no inter-procedural analysis," but the CFG currently
adds successor edges for `bl` targets when the label is resolvable in
the same assembly file. This causes taint to flow into callee blocks as
if they were intra-procedural, which can under-report violations or
smear caller taint across unrelated code.

## Goal

Enforce a clear intra-procedural boundary for calls:
- Calls should not create CFG edges to callee blocks.
- Taint effects of calls should be modeled conservatively at the call
  site (caller-saved invalidation only, or a configurable summary).

## Approach

- Treat `bl`/`blr` as terminators for intra-procedural CFG purposes
  (no explicit successor labels).
- Preserve fallthrough after calls within the same block sequence.
- Keep the call-site taint model (invalidate caller-saved) as the sole
  effect of calls.

## Rationale

This aligns behavior with the stated limitation and avoids accidental
inter-procedural propagation when the callee label is present in the
same asm file.

## Future Extension

Introduce optional call summaries to model callee effects (e.g. JSON
summary per symbol), but keep it explicit and opt-in.
