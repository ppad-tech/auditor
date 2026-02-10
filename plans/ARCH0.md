# ARCH0: AArch64 ASM Constant-Time Memory Access Audit

## Goal

Prototype a static analyzer that ingests GHC+LLVM aarch64 assembly
and proves a narrow property: all memory accesses are based on public
registers plus constant offsets (or other whitelisted addressing
modes), and no loads/stores use secret-derived addresses.

This is an automated sanity check, not a full constant-time proof.

## Scope

- Target: aarch64-darwin GHC output (LLVM backend), no inline asm.
- Input: text assembly dumps (.s or llc output) with symbols.
- Property: memory access address derivations are public and bounded.
- Non-goals: micro-architectural timing proof, full CT branching proof.

## Assumptions

- GHC calling convention for aarch64 is stable enough to whitelist
  public base registers (e.g. sp, STG stack/heap pointers, RTS regs).
- LLVM does not introduce secret-dependent memory addressing without
  explicit arithmetic in the asm.
- External calls are treated as opaque unless summarized.

## Prototype Architecture

1) Parser
- Tokenize instructions, labels, and directives from .s.
- Extract instruction mnemonics and operands.
- Normalize addressing modes: [xN, #imm], [xN, xM], [xN, xM, lsl #k].

2) CFG and basic blocks
- Identify basic blocks by labels and control flow instructions.
- Build a simple CFG for forward dataflow; no SSA needed.

3) Taint lattice (publicness)
- States per register: Public, Secret, Unknown.
- Initialize public roots: sp, fp, STG stack/heap pointers, TLS regs,
  and known constant pools; all others Unknown.
- Propagate for arithmetic and moves (e.g. add, sub, mov, lsl, orr).
- Conservative joins across CFG edges.

4) Memory access rules
- For each load/store:
  - Base register must be Public.
  - Index register (if any) must be Public and either constant or
    masked to a fixed range (configurable).
  - Offset must be constant immediate unless whitelisted pattern.
- Flag any instruction that violates the above.

5) Whitelisting and summaries
- Config file for:
  - public root registers per platform and GHC version.
  - allowed addressing modes.
  - known-safe helper symbols (e.g. RTS/GC stubs).

6) Reporting
- Emit a report with:
  - first offending instruction per symbol,
  - reason (base not public, non-const offset, etc.),
  - suggested remediation.

## Prototype Rule Set (initial)

- Public roots: sp, fp/x29, x28 (STG stack ptr), x27 (STG heap ptr),
  x19-x26 when used as GHC-prescribed callee-saves, x18 (TLS).
- Public constants: literal pools, constant addresses from adrp/add.
- Allowed addr modes:
  - [xN, #imm]
  - [xN, xM] only if xM is Public and range-checked via and/lsr mask
  - [xN, xM, lsl #k] only if xM is Public and range-checked

## Prototype Flow

- Input: .s file
- Output: JSON + text summary
- CLI: arch-audit --ghc-aarch64 --input foo.s --config cfg.toml

## Validation Plan

- Create small, controlled asm fixtures:
  - known-good (stack and GHC heap accesses only)
  - known-bad (secret-derived base or index)
- Compare findings to manual inspection of ppad-fixed and ppad-secp256k1
  dumps; check for false positives and negatives.

## Risks and Limitations

- Register reuse across calls makes publicness hard to track without
  interprocedural summaries.
- LLVM may fold complex addressing in ways that require more semantics.
- This does not prove constant-time; it only enforces a strict memory
  access policy.

## Next Steps

- Confirm the exact GHC aarch64 register roles to seed the whitelist.
- Pick a parsing strategy (simple regex vs. small grammar).
- Implement a minimal dataflow engine and run on one target dump.
