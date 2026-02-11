# IMPL10: Implement Indexed CFG and Cached Metadata

## Summary

Refactor CFG to use indexed storage and precompute successor indices and
function block ranges, reducing traversal overhead and repeated scans.

## Steps

1) Update CFG data structures
- Change `cfgBlocks` to `Data.Primitive.Array.Array BasicBlock`.
- Add fields for cached successors and last-instr metadata.

2) Build caches during CFG construction
- Compute `bbSuccIdxs` and `bbHasFallthrough` once in `buildCFG`.
- Build `cfgFuncBlocks :: Map Text [Int]` in a single pass.

3) Update APIs
- `blockSuccessors` should return cached indices.
- `functionBlocks` should lookup in `cfgFuncBlocks`.
- `buildCallGraph` should use cached function blocks.

4) Update analysis callers
- Replace list indexing `blocks !! idx` with vector indexing.
- Ensure call sites in `Taint`, `Check`, and tests are updated.

5) Tests and benchmarks
- Add/adjust tests for CFG correctness (succ edges, function ranges).
- Use new benchmarks to quantify improvements.

## Files to Touch

- `lib/Audit/AArch64/CFG.hs`
- `lib/Audit/AArch64/Taint.hs`
- `lib/Audit/AArch64/Check.hs`
- `test/`

## Validation

- `cabal test`
- `cabal bench` (criterion + weigh)
