# ARCH16: Track STG Stack Slots (x20-relative)

## Goal

Extend stack-slot taint/kind tracking to the GHC STG stack pointer
(`x20`), so argument values passed via the STG stack are propagated.

## Scope

- Treat `[x20, #imm]` like `[sp, #imm]` for load/store tracking.
- Clear STG stack slot maps when `x20` is modified.
- Keep SP tracking unchanged.

## Rationale

GHC-generated code passes arguments via STG registers and the STG stack
(`x20`), not the hardware `sp`. Tracking only `[sp, #imm]` misses most
value flows in worker code.

## Design

- Maintain a separate `tsStgStack` map (and provenance/kind) keyed by
  `x20` offsets, or reuse existing maps with a tagged key space.
- Update `storeToStack`/`loadFromStack` to recognize `BaseImm X20 imm` and
  pre/post-index variants.
- Clear the STG stack map when `x20` is updated (similar to SP).

## Risks

- Misclassifying non-stack uses of `x20` (unlikely in GHC ABI).
- Pre/post-indexed updates must mirror SP handling to avoid stale data.
