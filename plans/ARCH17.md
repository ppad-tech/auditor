# ARCH17: Heap/Memory Taint Propagation

## Goal

Propagate taint and kind information through heap/memory loads and
stores so secret values loaded from heap objects can influence address
checks (e.g., secret-indexed table lookups).

## Scope

Stage 1 (coarse heap bucket):
- Track a single heap taint/provenance/kind bucket for non-stack memory.
- Stores to non-stack memory join into the heap bucket.
- Loads from non-stack memory read from the heap bucket.

Stage 2 (refined base+offset tracking):
- Track taint/kind for addresses of the form `[base, #imm]` when `base`
  is a public pointer (or provably public). Use `(base, imm)` as key.
- Fallback to coarse heap bucket for other forms.

## Rationale

Current analysis treats non-stack loads as Unknown, preventing secrets
from flowing into index calculations. A shadow heap model enables secret
propagation without full alias analysis.

## Design

### Coarse Heap Bucket (Stage 1)

- Add `tsHeapTaint :: Taint`, `tsHeapProv :: Provenance`,
  `tsHeapKind :: RegKind`.
- On store to non-stack address: `heap := join heap (src)`.
- On load from non-stack address: `dst := heap` (unless public root).

### Refined Map (Stage 2)

- Add `tsHeapSlots :: Map (Reg, Int) (Taint, Provenance, RegKind)` for
  `[base, #imm]` with `base` KindPtr and public provenance.
- Stores to such addresses update the slot; loads read from it.
- Other heap accesses join into the coarse bucket.

## Risks

- Coarse bucket may over-taint (false positives).
- Refined map needs clear rules for when base is considered public.
- Aliasing is not solved; this is a conservative approximation.
