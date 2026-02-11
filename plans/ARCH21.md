# ARCH21: Static Non-Constant-Time Instruction Scanner

## Goal

Add a parser-only scan mode that flags non-constant-time instructions
in AArch64 assembly and groups findings by function symbol.

## Motivation

When full taint tracking is too complex or under-specified, a coarse
instruction-level scanner still provides actionable signals. This mode
should be fast, require no dataflow, and rely only on the existing
parser and symbol labeling.

## Scope

- New scan pass over parsed `Line` list.
- Group results by function label (symbol) using the same label
  heuristics as CFG (`isFunctionLabel`).
- No CFG or taint analysis; strictly syntactic inspection.

## Heuristic: Non-Constant-Time Instruction Set

Flag instructions that typically introduce secret-dependent control
flow or memory timing when operands are data-dependent. Proposed set:

- Conditional branches: `b.<cond>`, `cbz`, `cbnz`, `tbz`, `tbnz`
- Indirect branches: `br`, `blr` (control flow depends on register)
- Variable-latency arithmetic:
  - `udiv`, `sdiv`
  - `mul`, `madd`, `msub`, `umull`, `smull`, `umulh`, `smulh`
- Variable-latency shift/rotate when shift amount is register:
  - `lsl`, `lsr`, `asr`, `ror` with `OpReg`/`OpShiftedReg` operands
- Table/indirect memory access patterns:
  - Any load/store with `BaseReg`/`BaseRegShift`/`BaseRegExtend`
    (indexing by register rather than immediate)

Note: This is deliberately conservative and does not prove
non-constant-time behavior; it highlights likely sources.

## Output

- A summary listing count of flagged instructions per function.
- Optional detail mode listing line numbers and instruction text.

## Integration

- Add a new CLI flag: `--scan-nct` (or `--nct`) to run this mode.
- Implement scanner in a new module `Audit.AArch64.NCT`.
- Reuse `isFunctionLabel` to group by symbol while traversing lines.

## Risks

- High false positive rate by design.
- Requires maintenance of the opcode list as parser expands.
