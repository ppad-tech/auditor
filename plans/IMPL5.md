# IMPL5: Implement Provenance-Aware Auto-Suppression

## Summary

Implement automatic provenance tracking to reclassify Unknown bases as
Public when safe patterns are detected (def-use, stack slots, GOT).

## Steps

1) Extend taint state
- Add `RegProvenance` map (Reg -> simple origin) and
  `StackSlots` map (Int offset -> Taint).
- Keep maps minimal: only track cases needed for auto-suppression.

2) Def-use tracking
- For simple ops (`mov`, `add/sub` with imm, `adr/adrp`, `orr` with
  zero, etc.), record that dst is derived from a public root.
- When base reg is Unknown, consult provenance: if provenance chain
  resolves to Public, upgrade taint.

3) Stack slot tracking
- On `str/strb/strh/stp` to `[sp, #imm]`, store taint of source in slot.
- On `ldr/ldrb/ldrh/ldp` from `[sp, #imm]`, restore slot taint into dst.
- Only handle constant offsets; ignore indexed addressing.

4) GOT/constant pool patterns
- When seeing `adrp r, sym@GOTPAGE` then `ldr r, [r, sym@GOTPAGEOFF]`,
  mark `r` Public (and record provenance).
- Same for `adrp` + `add` + `ldr` patterns as needed.

5) Integrate with inter-proc
- Ensure provenance and stack-slot maps are per-function analysis state.
- Preserve summaries as taint-only; do not export provenance across
  function boundaries.

6) Tests
- Add fixtures for:
  - register derived from public root via mov/add
  - stack spill/reload from `sp, #imm`
  - GOTPAGE+GOTPAGEOFF pattern
- Verify violations are suppressed where expected.

## Files to Touch

- `lib/Audit/AArch64/Taint.hs`
- `lib/Audit/AArch64/Check.hs` (if explanation is emitted)
- `test/`

## Validation

- Re-run on `etc/Curve.s` and compare violation count.
