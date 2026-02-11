# IMPL7: Implement Sidecar Arg Taint Config

## Summary

Add a JSON sidecar file that assigns secret/public taint to argument
registers per function, then seed entry taint states accordingly.

## Steps

1) Define config types
- Add a `TaintConfig` type (Map Text ArgPolicy).
- `ArgPolicy` holds `secret :: Set Reg` and `public :: Set Reg`.
- Add FromJSON instances; parse registers by name with validation.

2) CLI integration
- Extend `app/` CLI to accept `--taint-config PATH`.
- Load JSON with aeson; on error, print message and exit non-zero.
- Store parsed config in the analysis options.

3) Seed entry taint
- Add helper `seedArgs :: ArgPolicy -> TaintState -> TaintState`.
- Apply at function entry for both intra-proc and inter-proc analysis.
- Secret overrides public when both are present.

4) Function lookup
- When analyzing a function, lookup symbol in config map.
- If present, apply `seedArgs` to the entry state before dataflow.
- Optionally warn if config has a symbol not found in CFG.

5) Tests
- Add tests for JSON parsing (valid/invalid regs, overlap rules).
- Add an asm fixture where X0 is secret -> secret-index violation.
- Add a fixture where X0 is public -> no violation.

## Files to Touch

- `app/` CLI entrypoint
- `lib/Audit/AArch64/Taint.hs`
- `lib/Audit/AArch64/Types.hs` (if new types exported)
- `test/`

## Validation

- `cabal test`
- Run auditor on known vulnerable asm with config; expect a violation
  on secret-indexed loads.
