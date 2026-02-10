# ARCH5: Provenance-Aware Auto-Suppression

## Goal

Reduce "unknown base" false positives by automatically proving more
bases as public, using local provenance and simple stack-slot tracking.
This is entirely automatic; no manual intervention required.

## Features

1) **Def-use backtrace**
- Track last definition of each register within a block (and across
  blocks when taint is known).
- If a base register is derived from a public root via simple
  arithmetic/moves, reclassify it as Public.

2) **Stack slot taint**
- Track `sp + imm` slots for `str/ldr` with constant offsets.
- If a slot is written with a Public value, then a later load from the
  same slot yields Public.

3) **GOT/constant pool address patterns**
- Recognize `adrp` + `ldr [xN, symbol@GOTPAGEOFF]` (and similar)
  patterns as public address derivations.
- Mark the destination register as Public.

## Design

- Extend the taint state with a small auxiliary provenance map:
  - last-def register source (simple ops only)
  - stack-slot taint map for `[sp, #imm]`
- Apply these enhancements during taint transfer, so violations see a
  more precise taint state without a second pass.

## Conservatism

- Only upgrade to Public on explicit, safe patterns.
- Unknown/Secret never upgrade unless a safe pattern proves it.

## Deliverables

- Fewer Unknown base violations on GHC dumps.
- Optional `--explain` output that shows the provenance chain.
