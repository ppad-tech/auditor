# ARCH12: Array-Backed Taint State for Register Maps

## Goal

Reduce allocation and lookup overhead in taint analysis by replacing
`Map Reg Taint`/`Map Reg Provenance` with fixed-size arrays indexed by
register number, and by making folds strict.

## Scope

- Replace register maps with `Data.Primitive.Array.SmallArray` for taint
  and provenance (register count < 128).
- Keep stack slot maps as `IntMap`.
- Use strict folds (`foldl'`) in hot paths.

## Rationale

- Register set is small and fixed; maps add unnecessary overhead.
- `SmallArray` is more efficient for small arrays (no card table).
- Strict folds prevent buildup of thunks in long blocks.

## Architecture

### Register Indexing

- Add `regIndex :: Reg -> Int` and `regCount :: Int`.
- Store register taints/provenances in `SmallArray` indexed by
  `regIndex`.
- Provide helpers `getRegTaint`, `setRegTaint`, `getRegProv`,
  `setRegProv`.

### Initialization

- `initTaintState` builds arrays with default `Unknown/ProvUnknown` and
  writes `Public/ProvPublic` at `publicRoots` indices.

### Strictness

- Replace `foldl` with `foldl'` in `analyzeBlock` and
  `analyzeBlockWithSummaries`.

## Risks

- Must keep regIndex mapping in sync with `Reg` constructors.
- `SmallArray` is immutable; updates require copying. Use an update
  helper that writes via `runST`/`MutableArray` for batched updates where
  it pays off, or accept small copy cost for per-reg updates.
