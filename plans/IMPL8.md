# IMPL8: Cache Callers and Function Blocks

## Summary

Precompute call graph and function block ranges/indices to avoid
rebuilding them during inter-procedural fixpoint iterations.

## Steps

1) Cache function block ranges
- Add a helper in `Audit.AArch64.CFG` to compute
  `funcBlocks :: Map Text [Int]` or `(start,end)` in a single pass.
- Use `isFunctionLabel` to detect boundaries.

2) Cache call graph and callers
- Build `callGraph` once per analysis run.
- Invert it to `callerMap` (callee -> [caller]).

3) Thread caches into inter-proc analysis
- Modify `runInterProc` and `runInterProcWithConfig` to accept caches or
  compute them once and close over them.
- Replace `findCallers` with `callerMap` lookup.
- Replace repeated `functionBlocks cfg func` with cached lookup.

4) Optional micro-optimizations
- When `funcBlocks` is contiguous, avoid `IntSet` membership checks in
  `runFunctionBlocks` by using bounds checks.

5) Tests/Validation
- Add a small unit test for cache correctness if feasible.
- Benchmark large assembly before/after if available.

## Files to Touch

- `lib/Audit/AArch64/CFG.hs`
- `lib/Audit/AArch64/Taint.hs`
- `test/` (optional)

## Validation

- `cabal test`
- Run auditor on large input with `--interproc` to confirm progress and
  improved runtime.
