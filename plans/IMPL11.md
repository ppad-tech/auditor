# IMPL11: Implement Configurable Public Roots

## Summary

Add a JSON-configurable public root register set and use it to seed the
initial taint state.

## Steps

1) Define config types
- Add a `PublicRootsConfig` with `public_roots :: Set Reg`.
- Implement FromJSON with register name validation.

2) CLI integration
- Add `--public-roots PATH` flag.
- Parse JSON and pass into analysis options.

3) Taint initialization
- Modify `initTaintState` to accept an optional public-roots set.
- Add `initTaintStateWithRoots :: Set Reg -> TaintState`.
- Thread config through `runDataflow`, `runInterProc`, and config-aware
  variants.

4) Tests
- Add tests for JSON parsing and override behavior.
- Add a small taint test with a custom root set.

## Files to Touch

- `lib/Audit/AArch64/Taint.hs`
- `lib/Audit/AArch64/Types.hs` (if new config types exported)
- `app/` CLI entrypoint
- `test/`

## Validation

- `cabal test`
- Run auditor with/without `--public-roots` to confirm behavior.
