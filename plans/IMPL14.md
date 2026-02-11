# IMPL14: Implement Stack Kind Tracking (Stage 2)

## Summary

Extend taint state with stack slot kinds so pointer/scalar classification
survives spills and reloads.

## Steps

1) Extend TaintState
- Add `tsStackKind :: IntMap RegKind`.
- Initialize empty; clear on SP modification.

2) Stack store/load updates
- `storeToStack`/`storePairToStack`: record source kinds.
- `loadFromStack`/`loadPairFromStack`: restore kinds for destinations.

3) Clear on SP changes
- Ensure `clearStackMap` clears stack kinds too.

4) Tests
- Add a test where a pointer is spilled and reloaded; ensure kind is
  preserved.
- Add a test where a scalar spill does not upgrade to pointer.

## Files to Touch

- `lib/Audit/AArch64/Taint.hs`
- `test/`

## Validation

- `cabal test`
