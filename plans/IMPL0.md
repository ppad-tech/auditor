# IMPL0: AArch64 ASM Constant-Time Memory Access Audit Tool

## Goal

Implement a Haskell (GHC 9.10.3) prototype static analyzer for
AArch64 GHC+LLVM assembly that enforces a strict memory-access policy
(public base register + constant offset or whitelisted addressing).

## Inputs and References

- Model project structure, flake layout, and cabal style after
  `../sha256/flake.nix` and `../sha256/ppad-sha256.cabal`.
- Figure out the register map to use for GHC 9.10.3 by locating the
  public AArch64 calling-convention details in GHC headers.

## Implementation Steps

1) Scaffold project layout
- Mirror ppad project structure (lib/, test/, bench/, etc.).
- Draft `flake.nix` patterned after `../sha256/flake.nix`, tailored to
  this tool (GHC 9.10.3, LLVM 19, cabal).
- Draft the `.cabal` file patterned after `../sha256/ppad-sha256.cabal`.

2) Register map research (GHC 9.10.3)
- Locate the AArch64 calling convention definitions in GHC source,
  likely in RTS headers or codegen headers (e.g. `rts/include/` or
  `compiler/`), and confirm register roles for:
  - STG stack pointer, heap pointer, TLS, base reg, etc.
- Produce a concrete register whitelist and document it in code and
  README.

3) Parser and instruction model
- Implement a minimal assembly tokenizer/parser for AArch64 `.s`.
- Normalize addressing modes into a small sum type.
- Represent labels, instructions, and operands with explicit types.

4) CFG and dataflow engine
- Build basic blocks and a CFG.
- Implement a simple forward dataflow analysis with a 3-point lattice:
  Public | Secret | Unknown.
- Initialize public roots using the GHC register map.

5) Memory access audit rules
- Check all loads/stores for base/index publicness and constant offset.
- Add a configurable whitelist for safe symbols and addressing patterns.
- Emit structured findings (symbol, line, reason).

6) CLI and reporting
- Provide a small CLI (input asm path, config path, output format).
- Emit both a human summary and JSON output for automation.

7) Tests and fixtures
- Create small assembly fixtures with known-good and known-bad accesses.
- Add unit tests for parser, CFG builder, and audit rules.

## Deliverables

- Haskell library with core analysis logic in `lib/`.
- CLI executable in `app/`.
- Initial config file (TOML or YAML) with register map and whitelist.
- Tests under `test/` and minimal fixtures under `test/fixtures/`.

## Open Questions

- Exact GHC 9.10.3 AArch64 register map and public-root definitions.
- Whether to depend on a parsing library (megaparsec) or keep it minimal
  with hand-rolled parsing to avoid extra deps.
