# IMPL6: Implement Def-Use Provenance

## Summary

Track simple provenance chains for registers and use them to upgrade
Unknown bases to Public when derived from public roots or constants.

## Steps

1) Extend taint state
- Add `tsProv :: Map Reg Provenance` to `TaintState`.
- Define `Provenance` type (Root/Const/Derive/Unknown).

2) Populate provenance
- `adr/adrp` -> `ProvConst` + Public taint.
- `mov dst, src` -> copy provenance from src.
- `add/sub dst, src, #imm` -> copy provenance from src.
- `add/sub dst, src1, src2` -> keep provenance only if both proven
  public and compatible; else clear.
- `orr/eor/and` with `xzr/wzr` -> preserve provenance.
- Loads -> clear provenance (unless GOT/stack rule sets Public).
- Calls -> clear provenance for caller-saved regs (same as taint).

3) Use provenance to upgrade taint
- When a base reg is Unknown, check provenance chain:
  if it resolves to public, treat as Public for address checks.
- Do not upgrade Secret.

4) Stack map interaction
- When storing to stack, optionally store provenance alongside taint.
- When loading from stack slot, restore provenance if known.

5) Tests
- Add fixtures for simple provenance chains:
  - adrp/add -> base used in ldr (should be public)
  - mov/add #imm from public root -> base used in ldr
  - provenance cleared after load from unknown memory

## Files to Touch

- `lib/Audit/AArch64/Taint.hs`
- `lib/Audit/AArch64/Types.hs` (if new types exposed)
- `test/`

## Validation

- Re-run on `etc/Curve.s`; expect fewer Unknown base hits.
