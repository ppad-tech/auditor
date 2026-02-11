# IMPL13: Implement Register Kind Tracking (Stage 1)

## Summary

Add register kind tracking and restrict provenance upgrades to pointer
kinds, improving detection of secret-indexed memory access.

## Steps

1) Add kind type
- Introduce `RegKind` (Ptr/Scalar/Unknown) in `Types.hs`.
- Add ToJSON if required.

2) Extend TaintState
- Add `tsKind :: Map Reg RegKind`.
- Initialize public roots with `Ptr` (or a subset if needed).

3) Transfer updates
- For pointer-preserving ops, propagate `Ptr`.
- For loads and general arithmetic/logic, set `Scalar`.
- Keep `Unknown` when no information.

4) Provenance upgrade rules
- In `checkBase`, only treat `ProvPublic` as safe if `RegKind == Ptr`.
- In `checkIndex`, disallow provenance upgrades (or require Ptr).

5) Tests
- Add tests that previously upgraded a scalar index via provenance and
  now emit a violation.

## Files to Touch

- `lib/Audit/AArch64/Types.hs`
- `lib/Audit/AArch64/Taint.hs`
- `lib/Audit/AArch64/Check.hs`
- `test/`

## Validation

- `cabal test`
- Run auditor on known vulnerable asm to confirm detection.
