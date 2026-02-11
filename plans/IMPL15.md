# IMPL15: Implement Check Module Optimizations

## Summary

Make the check pass stricter and cheaper by using strict folds for
result accumulation and avoiding Map conversions in inter-proc checks.

## Steps

1) Strict accumulation
- Replace `checkBlock` loop to accumulate:
  - `violations :: [Violation]` (reverse + final reverse if needed)
  - `linesChecked :: Int`
  - `memAccesses :: Int`
- Use `foldl'` for strictness.

2) Inter-proc lookup cleanup
- Remove `inStatesMap` creation; use `IM.findWithDefault` directly when
  iterating block indices in `checkCFGInterProc` and
  `checkCFGInterProcWithConfig`.

3) Optional block filtering
- If `bbHasMemAccess` is available, skip `checkBlock` for blocks without
  loads/stores.

## Files to Touch

- `lib/Audit/AArch64/Check.hs`
- (Optional) `lib/Audit/AArch64/CFG.hs`

## Validation

- `cabal test`
- Benchmark check path if available.
