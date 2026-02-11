# IMPL19: STG Stack Delta Tracking

## Changes

1. Add `shiftStgStackMap :: Int -> TaintState -> TaintState` in
   `lib/Audit/AArch64/Taint.hs`:
   - If delta is 0, return input.
   - Otherwise rebuild `tsStgStack`, `tsStgStackProv`, `tsStgStackKind`
     by shifting keys by `delta`.
   - Preserve values; drop any collisions by `IM.insert` semantics
     (last wins) or use `IM.fromList` (stable order is fine).

2. Update transfer for `Add/Sub`:
   - In `Add dst r1 op` and `Sub dst r1 op`, if `dst == X20`, `r1 == X20`,
     and `op` is `OpImm imm`, use `shiftStgStackMap` instead of
     `clearStgStackMap` when updating `x20`.
   - Preserve existing taint/prov/kind updates for `x20`.
   - For any other `x20` update, keep `clearStgStackMap` behavior.

3. Update pre/post-index handling in load/store helpers:
   - In `storeToStack` and `storePairToStack`, for `PreIndex X20 imm`
     and `PostIndex X20 imm`, replace `clearStgStackMap` with
     `shiftStgStackMap` using `imm` (post-index applies after access,
     so shift after storing).
   - In `loadFromStack` and `loadPairFromStack`, do the same for
     `PreIndex X20 imm` and `PostIndex X20 imm` after loading.

## Tests

- Add a small fixture and unit test that seeds `stg_secret` at offset 8,
  then processes `sub x20, x20, #16` followed by `ldr x1, [x20, #24]` and
  asserts the load is tainted.
- Add a symmetric test for `add x20, x20, #16` shifting the other way.

## Notes

- Keep lines under 80 chars.
- Avoid new dependencies.
