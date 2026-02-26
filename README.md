# ppad-auditor

![](https://img.shields.io/badge/license-MIT-brightgreen)

A Haskell tool for static analysis of GHC-generated AArch64 assembly,
focused on constant-time auditing for cryptographic code.

## Overview

ppad-auditor provides two analysis modes:

1. **Taint analysis** (default): Tracks how secret data flows through
   registers and memory, flagging loads/stores where the address may
   depend on secret values (cache timing side-channels).

2. **NCT scan** (`--scan-nct`): Identifies non-constant-time
   instructions (variable-time division, conditional branches, etc.)
   that may leak secrets through execution timing.

The tool understands GHC's calling conventions, treating registers like
X19-X22 and SP as public pointers, and tracking taint propagation
through arithmetic, data movement, and function calls.

## Taint Analysis

Basic usage:

```
$ auditor -i input.s
```

Sample output:

```
LBB0_4:42: unknown base register x8
Lloh5:62: unknown base register x9

Lines checked:    202
Memory accesses:  37
Violations:       2
```

### Inter-procedural Analysis

Use `-p` to enable inter-procedural analysis, which computes function
summaries and propagates taint across call boundaries:

```
$ auditor -i input.s -p
```

### Taint Configuration

Seed specific registers or STG stack slots as secret using a JSON
config file:

```json
{
  "_my_function_info$def": {
    "secret": ["X0", "X1"],
    "public": ["X2"],
    "secret_pointee": ["X3"],
    "stg_secret": [8, 16],
    "stg_public": [24]
  }
}
```

- `secret`: Registers containing secret scalar values
- `public`: Registers to mark as public
- `secret_pointee`: Registers that are public pointers to secret data
  (loads through them produce secret values)
- `stg_secret` / `stg_public`: STG stack slot offsets (X20-relative)

Apply with:

```
$ auditor -i input.s -p --taint-config config.json
```

### Display Options

- `-u`: Show unknown violations (only secret violations shown by
  default)
- `-q`: Quiet mode (violations only, no summary)
- `-j`: JSON output format
- `--assume-stg-private`: Treat untracked STG stack slots as private
  (default assumes they're public closure pointers)

## NCT Scan

Scan for non-constant-time instructions without taint analysis:

```
$ auditor -i input.s --scan-nct
```

This identifies:
- Variable-time arithmetic (udiv, sdiv without DIT)
- Conditional branches (b.cond, cbz, cbnz, tbz, tbnz)
- Register-indexed memory accesses

### Symbol-Focused Scanning

Analyze a specific function and its callees:

```
$ auditor -i input.s --scan-nct --symbol _my_func_info
```

Or use human-readable z-encoded symbols:

```
$ auditor -i input.s --scan-nct --zsymbol "pkg-1.0:Module.Name:function"
```

Use `-c` to show callers instead of callees (reverse reachability).

### GHC Runtime Filtering

GHC runtime patterns (heap checks, stack checks, closure evaluation)
are hidden by default. Show them with:

```
$ auditor -i input.s --scan-nct --show-ghc-runtime
```

## Utility Commands

List all function symbols:

```
$ auditor -i input.s --list-symbols
```

Filter symbols by pattern:

```
$ auditor -i input.s --list-symbols --filter "multiply"
```

## Limitations

- **Conservative analysis**: Unknown taint is treated as potentially
  secret, which may cause over-reporting
- **GHC-specific**: Assumes GHC's STG calling convention and register
  usage; may not work well with other compilers
- **No alias analysis**: Heap accesses use coarse tracking; complex
  pointer aliasing may cause false positives/negatives

Manual review of flagged accesses is recommended.

## Development

Requires [Nix][nixos] with [flake][flake] support. Enter a development
shell:

```
$ nix develop
```

Build and test:

```
$ cabal build
$ cabal test
```

Audit some assembly:

```
$ cabal run auditor -- -i path/to/file.s
```

[nixos]: https://nixos.org/
[flake]: https://nixos.org/manual/nix/unstable/command-ref/new-cli/nix3-flake.html
