# ARCH13: Register Kind Tracking (Pointer vs Scalar)

## Goal

Prevent provenance from "laundering" secret-derived scalars by
introducing a register kind lattice (pointer vs scalar) and only using
provenance upgrades for pointer kinds.

## Scope

Stage 1 (registers only):
- Track kind for registers (`Ptr`/`Scalar`/`Unknown`).
- Apply pointer-kind checks when upgrading via provenance.

Stage 2 (with spills):
- Extend kind tracking to stack slots to preserve pointer/scalar intent
  across spills and reloads.

## Rationale

Provenance is safe for pointer bases but unsafe for scalar indices.
Kind tracking separates these cases and avoids false negatives in
secret-indexed memory accesses.

## Kind Propagation Rules (Stage 1)

- `adr/adrp` -> `Ptr`.
- `mov dst, src` -> copy kind.
- `add/sub dst, src, #imm` -> `Ptr` if src is `Ptr`, else `Scalar`.
- `and` with pointer-untag mask -> preserve `Ptr`.
- Loads -> `Scalar` by default.
- Other arithmetic/logical ops -> `Scalar`.

## Address Checks

- Base registers: allow provenance upgrade only if kind is `Ptr`.
- Index registers: never upgrade via provenance (or only if kind is
  `Ptr`, which should be rare for indices).

## Risks

- Misclassifying pointer-preserving ops may increase false positives.
- Without spill tracking, kind info can be lost across stack stores.
