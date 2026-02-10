# ARCH6: Def-Use Provenance for Base Registers

## Goal

Add lightweight def-use provenance so "Unknown base" can be upgraded to
Public when the base register is provably derived from public roots via
simple arithmetic/move chains.

## Scope

- Track only simple, local provenance within a function.
- No symbolic algebra; only safe, explicit patterns.
- Inter-proc summaries remain taint-only; provenance is local.

## Provenance Model

- Each register can carry an optional provenance tag:
  - `ProvRoot r` (public root)
  - `ProvConst` (adr/adrp/literal)
  - `ProvDerive r` (derived from another reg via safe op)
- A provenance chain resolves to Public if it ends in a public root or
  constant tag.

## Safe Ops

- mov reg, reg
- add/sub reg, reg, #imm
- add reg, reg, reg when both are proven public
- adrp/adr (constant pool)
- and/or/xor with zero register (preserve provenance)

## Integration

- Extend taint state with a provenance map.
- When setting taint to Public via provenance, also record provenance.
- When provenance is lost/unsafe, clear it.

## Reporting

- No output changes by default.
- Optional explain mode can show provenance chains for suppressed
  violations.
