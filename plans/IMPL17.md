# IMPL17: Implement Heap Taint Propagation

## Summary

Add heap taint propagation so non-stack loads/stores transfer taint and
kind information, enabling detection of secret-indexed memory access.

## Steps

Stage 1 (coarse heap bucket):

1) Extend TaintState
- Add `tsHeapTaint`, `tsHeapProv`, `tsHeapKind`.

2) Update load/store logic
- In `loadFromStack` fallback path (non-stack), set dst taint/prov/kind
  from heap bucket.
- In store helpers, when address is not SP/X20-based, join source into
  heap bucket.

3) Preserve public roots
- If dst is a public root, continue to set it to Public/KindPtr.

4) Tests
- Add a test where a secret store to heap taints a later load.
- Add a test where secret-loaded value used as index triggers violation.

Stage 2 (refined map) is optional and can follow once Stage 1 is stable.

## Files to Touch

- `lib/Audit/AArch64/Taint.hs`
- `test/`

## Validation

- `cabal test`
- Run auditor on `mul_wnaf` with secret seed; expect secret-indexed
  access to be flagged.
