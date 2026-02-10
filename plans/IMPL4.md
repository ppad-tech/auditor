# IMPL4: Whole-Program Inter-Procedural Fixpoint

## Summary

Implement an opt-in inter-procedural analysis by computing function
summaries and iterating to a fixpoint across the call graph.

## Steps

1) Partition into functions
- Identify function entry labels (top-level labels preceding blocks).
- Assign each basic block to a function based on entry labels.
- Build a per-function CFG (or a block index list per function).

2) Call graph construction
- For each function, scan instructions to find `bl target`.
- Resolve `target` to a known function label (if present).
- Build a call graph adjacency list.

3) Define summary type
- Summary should at minimum include `outTaint :: Map Reg Taint`.
- Provide a join operation for summaries.
- Encode a conservative initial summary.

4) Per-function analysis with call summaries
- Extend taint transfer for `bl` to apply summary if `--interproc`
  and summary exists for the target.
- For `blr` or unresolved `bl`, fall back to caller-saved invalidation.

5) Fixpoint loop
- Iterate: analyze each function using current summaries of callees,
  update its summary, repeat until no summary changes.
- Use a worklist keyed by function label for efficiency.

6) Integrate with reporting
- Use the stabilized summaries for taint propagation during checking.
- Ensure inter-proc mode does not alter output format.

7) Tests
- Add fixtures with two functions where taint is set in caller and
  used in callee, verifying inter-proc mode suppresses false positives.
- Add fixtures where callee taints caller-saved and check caller uses.
- Ensure default mode retains current behavior.

## Files to Touch

- `lib/Audit/AArch64/CFG.hs` (function partitioning utilities)
- `lib/Audit/AArch64/Taint.hs` (call-summary application)
- `lib/Audit/AArch64/Check.hs` (mode switch + analysis driver)
- `app/Main.hs` (CLI flag)
- `test/`

## Validation

- Run test suite in default and inter-proc modes.
- Compare violation counts on known dumps.
