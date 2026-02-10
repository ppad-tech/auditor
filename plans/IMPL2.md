# IMPL2: Implement Inter-Block Taint Propagation

## Summary

Implement forward dataflow over the CFG so taint flows across basic
blocks, eliminating the intra-block limitation.

## Steps

1) Inspect CFG and block representation
- Confirm block structure in `Audit.AArch64.CFG` and how successors are
  computed.
- Ensure each block has a stable label and list of lines/instructions.

2) Add dataflow driver
- Implement a worklist fixpoint over blocks:
  - Maintain IN/OUT taint maps per block.
  - Initialize entry IN with whitelist; others Unknown.
  - Recompute OUT via existing per-instruction transfer.
  - Propagate OUT to successors; repeat until stable.

3) Integrate with checking
- When emitting violations, use the per-instruction taint state from
  the dataflow walk within each block.
- Preserve existing output and JSON shapes.

4) Tests
- Add a fixture with two blocks where taint is set in block A and used
  in block B; confirm no false positive at B entry.
- Add a fixture where taint becomes Secret in A and is used in B; ensure
  violation is reported in B.

## Files to Touch

- `lib/Audit/AArch64/CFG.hs`
- `lib/Audit/AArch64/Taint.hs`
- `lib/Audit/AArch64/Check.hs`
- `test/` fixtures and unit tests

## Validation

- Run tests.
- Re-run audit on a known GHC dump and compare violation count before
  and after; expect fewer false positives at block entries.
