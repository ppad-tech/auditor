# ARCH14: Stack Spill Kind Tracking (Stage 2)

## Goal

Preserve pointer vs scalar kind information across spills and reloads by
tracking kind for stack slots.

## Scope

- Extend taint state with `tsStackKind :: IntMap RegKind`.
- Update stack store/load logic to propagate kind.

## Kind Propagation Rules (Stage 2)

- Store to `[sp, #imm]`: record source register kind in stack kind map.
- Load from `[sp, #imm]`: restore kind from stack map; default Unknown.
- Any SP adjustment clears stack kind map (same as taint/provenance).

## Address Checks

- Base/index checks remain pointer-aware using `RegKind` for registers.

## Risks

- Stack offset tracking is approximate; incorrect SP adjustments can
  lead to stale kinds. The existing SP-clear heuristic helps.
