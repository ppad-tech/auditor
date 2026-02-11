# ARCH10: CFG Refactor for Indexed Blocks and Cached Metadata

## Goal

Make CFG construction and traversal more rigorous and efficient by
switching to indexed blocks and precomputing successor indices,
fallthrough, and function block ranges.

## Scope

- Replace list-based block storage with an indexed structure.
- Precompute and store successor indices in each block.
- Precompute function block ranges once per CFG.
- Preserve external API semantics where possible.

## Architecture

### Block Representation

- Store blocks in `Data.Primitive.Array.Array` for O(1) indexing.
- Use `Array` (not `SmallArray`) because block counts routinely exceed
  128; the card table improves GC performance on larger arrays.
- Extend `BasicBlock` with:
  - `bbLastInstr :: Maybe Instr`
  - `bbSuccIdxs :: [Int]`
  - `bbHasFallthrough :: Bool` (or derive once)

### CFG Caches

- Add `cfgFuncBlocks :: Map Text [Int]` computed once during CFG build.
- Add `cfgCallGraph :: Map Text [Text]` if needed for inter-proc.

### Function Boundaries

- Compute function ranges in a single pass over block labels using
  `isFunctionLabel`.
- Avoid repeated scans in `functionBlocks` and call graph building.

## Integration

- Update traversal functions to use cached successors and indexed blocks.
- Keep `functionBlocks` as a thin lookup into cached map.
- Adjust inter-proc analysis to use cached maps if not already.

## Risks

- API changes for `cfgBlocks` (list -> vector) may ripple into analysis.
- Function label heuristics remain; consider tightening in a follow-on.
