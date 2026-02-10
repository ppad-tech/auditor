# ppad-auditor

![](https://img.shields.io/badge/license-MIT-brightgreen)

A Haskell tool for static analysis of GHC-generated AArch64 assembly,
focused on constant-time memory access auditing for cryptographic code.

## Overview

ppad-auditor parses AArch64 assembly and performs taint analysis to
identify memory accesses that may leak secret data through
timing side-channels. It flags loads and stores where:

- The base register may contain secret-derived data
- An index register may contain secret-derived data

The tool assumes GHC's calling convention, where certain registers
(X19-X22, SP) are treated as public (stack/heap pointers), and tracks
how taint propagates through arithmetic and data movement instructions
across basic blocks.

## Usage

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

Use `-q` for quiet mode (violations only), `-j` for JSON output, or
`-p` for inter-procedural analysis (computes function summaries).

## Limitations

This is an early-stage tool with known limitations:

- **No inter-procedural analysis**: Function calls reset taint state
  for caller-saved registers; callees are analyzed independently even
  when defined in the same file
- **Conservative**: Unknown taint is treated as potentially secret

These limitations mean the tool may over-report violations. Manual
review of flagged accesses is required.

## Development

You'll require [Nix][nixos] with [flake][flake] support enabled. Enter a
development shell with:

```
$ nix develop
```

Then build and test:

```
$ cabal build
$ cabal test
```

To audit some assembly:

```
$ cabal run auditor -- -i path/to/file.s
```

[nixos]: https://nixos.org/
[flake]: https://nixos.org/manual/nix/unstable/command-ref/new-cli/nix3-flake.html
