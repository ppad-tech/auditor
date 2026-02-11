# IMPL18: Implement STG Stack Slot Seeding

## Summary

Extend taint config and entry-state seeding to mark STG stack slots
(x20-relative offsets) as secret or public.

## Steps

1) Extend ArgPolicy
- Add `apStgSecret :: Set Int` and `apStgPublic :: Set Int`.
- Update JSON parsing to accept `stg_secret`/`stg_public` arrays.
- Validate offsets as integers.

2) Seeding logic
- Add `seedStgStack :: ArgPolicy -> TaintState -> TaintState`.
- Apply public first, then secret (secret wins).
- Set taint/prov/kind appropriately for each slot:
  - Secret -> Secret / ProvUnknown / KindUnknown (or KindScalar)
  - Public -> Public / ProvPublic / KindPtr? (likely KindScalar)

3) Entry-state integration
- Update `seedArgs` or entry seeding paths to include `seedStgStack`.
- Ensure both intra-proc and inter-proc config paths use it.

4) Tests
- JSON parsing for `stg_secret`/`stg_public`.
- Entry seeding yields secret on load from `[x20, #imm]`.

## Files to Touch

- `lib/Audit/AArch64/Types.hs`
- `lib/Audit/AArch64/Taint.hs`
- `test/`

## Validation

- `cabal test`
- Run `mul_wnaf` with `stg_secret` offsets [8, 152] and expect
  secret-indexed access to be flagged.
