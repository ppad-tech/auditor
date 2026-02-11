# ARCH19: STG Stack Delta Tracking

## Goal

Preserve STG stack slot taint across constant adjustments of `x20`
so seeding by offset remains valid after small prologues/epilogues.

## Context

We currently clear all `tsStgStack*` maps when `x20` changes. This is
safe but loses information for common prologue patterns like:

  sub x20, x20, #16

This wipes seeded `stg_secret` slots before later loads.

## Approach

Track constant deltas to `x20` by shifting STG stack slot maps:

- On `add x20, x20, #imm`: shift all offsets by `-imm`.
- On `sub x20, x20, #imm`: shift all offsets by `+imm`.

This matches the address mapping: after `sub x20, x20, #16`, the old
slot at offset `8` is now at offset `24` relative to the new `x20`.

For any non-constant update to `x20`, continue to clear all maps.

## Scope

- `tsStgStack`, `tsStgStackProv`, `tsStgStackKind` only.
- Do not change `tsStack*` (SP) logic.
- Keep taint/provenance/kind semantics unchanged for all other regs.

## Integration Points

- Add a helper to shift STG stack maps by a signed delta.
- Update transfer cases for `Add/Sub` where `dst == X20` and operand
  is an immediate.
- Update pre/post-indexed `[x20, #imm]` load/store handling to shift
  maps by `imm` instead of clearing after access.

## Risks

- Incorrect sign or shift direction causes false positives/negatives.
- Large deltas could overflow `Int`; treat as best-effort and allow
  the existing `Int` semantics.
