# ARCH15: Optimize Check Module Accumulation and Lookups

## Goal

Reduce allocation and overhead in the check pass by using strict folds,
O(1) accumulation for audit results, and avoiding unnecessary Map
conversions during inter-procedural checks.

## Scope

- Replace per-line `acc <> result` accumulation with strict counters and
  list accumulation.
- Avoid building `Map` from `IntMap` for per-block lookups.
- (Optional) Add a per-block memory-access flag to skip blocks with no
  loads/stores.

## Rationale

`AuditResult` uses list concatenation and aggregate updates that are
expensive when done per-line. Inter-proc check currently builds an extra
`Map` just to lookup by block index.

## Changes

- Introduce strict accumulator in `checkBlock`/`checkBlockWithSummary`.
- Use `IM.findWithDefault` directly in inter-proc checks.
- If desired, add `bbHasMemAccess :: Bool` to `BasicBlock` (or compute on
  the fly) to skip blocks with no memory accesses.
