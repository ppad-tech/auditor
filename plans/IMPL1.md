# IMPL1: Implement Symbol-Offset Addressing Support

## Summary

Implement `BaseSymbol` addressing for AArch64 loads/stores, update
parser, taint checks, JSON output, and tests. Track missing instruction
parsers as a follow-up task.

## Steps

1) Update core types
- Add `BaseSymbol Reg Text` to `AddrMode` in `Audit.AArch64.Types`.
- Extend the `ToJSON` instance to encode the new constructor.

2) Extend parser
- Add a `pAddrModeSymbol` or extend `pAddrModeInner` to parse a
  symbol reference after the comma inside brackets.
- Ensure `[xN, _symbol@GOTPAGEOFF]` parses as `BaseSymbol`.
- Keep existing address parsing behavior unchanged.

3) Update taint + checks
- `addrBaseTaint`: treat `BaseSymbol` like `BaseImm` (base reg only).
- `checkAddrMode`: accept `BaseSymbol` as a constant offset mode; only
  base-taint can trigger a violation.

4) Add fixtures + tests
- Add parser fixtures with symbol offsets:
  - `ldr x8, [x8, _symbol@GOTPAGEOFF]`
  - `ldr x0, [x1, _foo@PAGEOFF]`
- Add an analysis fixture that uses a public base reg and confirm no
  violation.
- Add a negative fixture where base reg is secret to ensure violation.

5) Follow-up (non-blocking)
- Add parser support for `ldur`, `stur`, `adcs`, `negs`, `mneg`.
- Update tests accordingly.

## Files to Touch

- `lib/Audit/AArch64/Types.hs`
- `lib/Audit/AArch64/Parser.hs`
- `lib/Audit/AArch64/Taint.hs`
- `lib/Audit/AArch64/Check.hs`
- `test/` fixtures and unit tests

## Validation

- Run the parser tests on symbol-offset fixtures.
- Run a small audit on a GHC aarch64 dump to confirm no parse errors.
