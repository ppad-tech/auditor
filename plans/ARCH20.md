# ARCH20: AArch64 Acquire/Release and Exclusive Memory Ops

## Goal

Extend the parser, instruction set, and checker to recognize AArch64
load/store variants that carry acquire/release or exclusive semantics,
so they are not silently ignored during auditing.

## Context

The current parser only handles basic `ldr/str` families. Instructions
like `ldar`, `stlr`, `ldaxr`, `stlxr` appear in GHC output and represent
memory accesses that should be taint-checked. Missing them results in
false negatives.

## Approach

Treat these as normal memory accesses for the purposes of taint
propagation and violation checks:

- Acquire loads: `ldar`, `ldarb`, `ldarh`
- Release stores: `stlr`, `stlrb`, `stlrh`
- Exclusive loads: `ldxr`, `ldxrb`, `ldxrh`
- Exclusive stores: `stxr`, `stxrb`, `stxrh`
- Acquire-exclusive loads: `ldaxr`, `ldaxrb`, `ldaxrh`
- Release-exclusive stores: `stlxr`, `stlxrb`, `stlxrh`

Semantics:

- Load variants update taint of destination register using the same
  rules as `ldr` / `ldrb` / `ldrh`.
- Store variants update stack/heap tracking using the same rules as
  `str` / `strb` / `strh`.
- The exclusive result register (e.g., `stxr wX, wY, [xZ]`) does not
  carry taint from the store; it is a scalar status. Treat it as
  Public/ProvPublic/KindScalar.

## Scope

- Update `Instr` constructors, parser, and checker.
- Update taint transfer for new instructions.
- Update memory access extraction for `checkLineStrict`.

## Risks

- Slightly increased parser/transfer surface area.
- If we miss an opcode in the family, it will remain untracked.

## Out of Scope

- Atomic RMW instructions (`ldadd`, `swp`, `cas`, etc.).
  Consider in a later iteration if needed.
