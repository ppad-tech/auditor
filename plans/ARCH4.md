# ARCH4: Whole-Program Inter-Procedural Fixpoint

## Goal

Add optional inter-procedural taint propagation by computing a
whole-program fixpoint over the call graph. This allows taint to flow
across function boundaries while remaining conservative.

## Scope

- Applies to calls with statically known labels in the same asm file.
- Indirect calls (blr) remain opaque unless a summary is provided.
- Default mode remains intra-procedural; inter-proc is opt-in.

## Approach

1) **Function partitioning**
- Partition the CFG into per-function sub-CFGs using top-level labels
  (entry labels) and call/return boundaries.
- Build a call graph from `bl` targets that resolve to known functions.

2) **Function summaries**
- For each function, compute a summary mapping:
  - `summaryIn`: required taint assumptions for arguments (optional)
  - `summaryOut`: taint effects on registers at function exit
- SummaryOut should describe, conservatively, the taint of all registers
  that might be observed by callers.

3) **Fixpoint iteration**
- Initialize all function summaries to conservative defaults
  (caller-saved Unknown, callee-saved Public/Unknown).
- Iterate over functions in any order, re-analyzing each function using
  the current summaries of its callees.
- Update its summary until stable; repeat until no summaries change.

4) **Call-site semantics**
- At `bl f`, apply the callee summary to the caller’s taint state
  instead of only invalidating caller-saved regs.
- Preserve fallthrough to the next instruction in the caller.

## Correctness/Conservatism

- Summaries must never upgrade taint (Secret -> Public).
- Join taints across all possible return paths.
- If any callee summary is missing, fall back to current conservative
  call handling for that call site.

## Deliverables

- Optional `--interproc` mode.
- Summary diagnostics (e.g., JSON dump) for inspection.
