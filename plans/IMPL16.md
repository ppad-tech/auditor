# IMPL16: Implement STG Stack Slot Tracking

## Summary

Extend stack-slot taint/provenance/kind tracking to `[x20, #imm]` (STG
stack) to propagate taints through GHC worker code.

## Steps

1) Extend TaintState
- Add STG stack maps (e.g., `tsStgStack`, `tsStgStackProv`, `tsStgStackKind`).
- Keep SP maps as-is.

2) Update stack load/store helpers
- Recognize `BaseImm X20 imm` in `storeToStack`/`loadFromStack`.
- Mirror pre/post-index handling for `X20` similar to `SP`.

3) Clear on X20 updates
- When `x20` is modified, clear STG stack maps (similar to `clearStackMap`).

4) Tests
- Add tests for spill/reload via `[x20, #imm]` preserving taint and kind.

## Files to Touch

- `lib/Audit/AArch64/Taint.hs`
- `test/`

## Validation

- `cabal test`
- Re-run on `etc/Curve.s` with taint config for inv#; expect fewer
  unknown-base warnings in worker paths.
