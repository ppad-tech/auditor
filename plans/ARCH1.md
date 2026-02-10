# ARCH1: Symbol-Offset Addressing Support

## Problem

The parser rejects AArch64 address forms like:

  ldr x8, [x8, _symbol@GOTPAGEOFF]

because `pAddrModeInner` only accepts immediates or registers. This
blocks analysis of GHC aarch64 dumps that use symbol-offset addressing.

## Proposed Fix (Architecture)

Introduce a distinct address mode for symbol-offset addressing and
thread it through taint and checks.

### New address mode

- Add `BaseSymbol Reg Text` to `AddrMode` to represent:
  - [xN, _symbol@PAGEOFF]
  - [xN, _symbol@GOTPAGEOFF]
  - [xN, _symbol@PAGE]

### Parsing

- Extend `pAddrModeInner` to accept a symbol reference as the offset.
- Reuse `pSymbolRef` so suffixes like `@PAGEOFF` are preserved.
- `pBracketAddr` should map symbol offsets to `BaseSymbol`.

### Analysis impact

- Treat `BaseSymbol` as a *constant offset* with a symbolic name.
- `AddrMode` taint for `BaseSymbol` depends only on the base register.
- No change to dataflow rules for taint propagation.

### Reporting

- JSON encoding must include the new constructor.
- Violation checks should consider `BaseSymbol` equivalent to
  `BaseImm` for base-taint evaluation.

### Non-blocking follow-ups

- Add parsing support for `ldur`, `stur`, `adcs`, `negs`, `mneg`.
- These should be treated as standard instructions (not `Other`).

## Acceptance Criteria

- Parser accepts symbol-offset address modes in brackets.
- Address taint checks run without false parse errors.
- JSON output includes symbol-offset address modes.
- Existing fixtures continue to parse and analyze cleanly.
