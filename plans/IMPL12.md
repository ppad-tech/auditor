# IMPL12: Implement Array-Backed Register Taint/Provenance

## Summary

Refactor `TaintState` to use `SmallArray` for register taint and
provenance, and make block analysis folds strict.

## Steps

1) Add register indexing
- Define `regIndex :: Reg -> Int` and `regCount :: Int`.
- Provide total mapping for all `Reg` constructors.

2) Update TaintState
- Replace `tsRegs :: Map Reg Taint` with `tsRegs :: SmallArray Taint`.
- Replace `tsProv :: Map Reg Provenance` with `tsProv :: SmallArray Provenance`.
- Keep `tsStack`/`tsStackProv` unchanged.

3) Access helpers
- Add `getRegTaint`, `setRegTaint`, `getRegProv`, `setRegProv`.
- Update `getTaint`/`setTaint`/`getProvenance` and call sites.

4) Initialization
- Build arrays with defaults (Unknown/ProvUnknown).
- Overwrite `publicRoots` indices to Public/ProvPublic.

5) Strict folds
- Use `foldl'` in `analyzeBlock` and `analyzeBlockWithSummaries`.

6) Update joins
- Implement `joinTaintState` with element-wise array zip.
- Consider an ST-based update for fewer allocations if needed.

7) Tests/Validation
- Re-run taint tests; add a small test for register array indexing.
- `cabal test` and (optionally) benchmark deltas.

## Files to Touch

- `lib/Audit/AArch64/Taint.hs`
- `lib/Audit/AArch64/Types.hs` (if Reg mapping helpers live there)
- `test/`

## Validation

- `cabal test`
- `cabal bench`
