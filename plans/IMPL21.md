# IMPL21: Static Non-Constant-Time Instruction Scanner

## Changes

1. Add `Audit.AArch64.NCT` module:
   - `scanNct :: [Line] -> Map Text [NctFinding]`
   - `NctFinding` holds line number, instruction, and reason.
   - Maintain current function label while walking lines:
     - On label line, if `isFunctionLabel`, update current function.
     - Default symbol name to input file base or `"<unknown>"`.

2. Define `NctReason` enumeration:
   - `CondBranch`, `IndirectBranch`, `Div`, `Mul`, `VarShift`,
     `RegIndexAddr`.
   - Extendable in the future.

3. Implement instruction classifier:
   - Branches: `BCond`, `Cbz`, `Cbnz`, `Tbz`, `Tbnz` -> `CondBranch`.
   - `Br`, `Blr` -> `IndirectBranch`.
   - `Udiv`, `Sdiv` -> `Div`.
   - `Mul`, `Madd`, `Msub`, `Umulh`, `Smulh` -> `Mul`.
   - `Lsl`, `Lsr`, `Asr`, `Ror` -> `VarShift` when operand is
     `OpReg`, `OpShiftedReg`, or `OpExtendedReg`.
   - Loads/stores with `AddrMode` `BaseReg`, `BaseRegShift`,
     `BaseRegExtend` -> `RegIndexAddr`.

4. CLI integration (`app/Main.hs`):
   - Add `--scan-nct` flag to select scan mode.
   - If set, parse and run scanner instead of taint audit.
   - Add optional `--nct-detail` to print per-instruction details.

5. Output formatting:
   - Summary: `symbol: count`.
   - Detail lines: `symbol:line: reason: instr`.

6. Tests (`test/Main.hs`):
   - Parsing a small snippet and verifying findings grouped by symbol.
   - One positive per reason to ensure coverage.

## Notes

- Keep lines under 80 chars.
- No new dependencies.
