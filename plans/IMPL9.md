# IMPL9: Add Bench Suites for Parser/CFG/Analysis

## Summary

Implement criterion and weigh benchmark suites to measure parsing, CFG
construction, and taint analysis performance.

## Steps

1) Add benchmark entrypoints
- Create/extend `bench/Main.hs` using criterion.
- Create/extend `bench/Weight.hs` using weigh.

2) Select fixtures
- Use one large real dump from `etc/` (e.g., `secp256k1NCG.s`).
- Add a smaller fixture if needed for quick local iteration.

3) Benchmark groups
- `parse`: parse assembly into `[Line]`.
- `cfg`: build CFG from parsed lines.
- `taint`: run intra-proc dataflow and optionally inter-proc.

4) NFData instances
- Define NFData instances for core types if needed (Line, CFG, etc.) to
  ensure full evaluation in benchmarks.

5) Wire into cabal
- Ensure benchmark stanzas exist in `ppad-auditor.cabal` for criterion
  and weigh targets.

## Files to Touch

- `bench/Main.hs`
- `bench/Weight.hs`
- `ppad-auditor.cabal`
- `lib/` (NFData instances if required)

## Validation

- `cabal bench`
- Confirm criterion and weigh suites run and report results.
