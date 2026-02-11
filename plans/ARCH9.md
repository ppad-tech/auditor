# ARCH9: Performance Benchmarks (Criterion + Weigh)

## Goal

Establish baseline performance measurement for parsing, CFG building, and
analysis with wall-clock timing (criterion) and allocation tracking
(weigh), so refactors can be validated quantitatively.

## Scope

- Benchmarks for parser, CFG construction, and taint analysis.
- Separate suites for timing (`bench/Main.hs`) and allocations
  (`bench/Weight.hs`).
- Use existing deps only (criterion, weigh already allowed in bench).

## Bench Targets

- Parse a representative large NCG assembly dump.
- Build CFG from parsed lines.
- Run dataflow (intra-proc) and inter-proc where applicable.

## Inputs

- Use fixtures from `etc/` (real assembly dumps).
- If needed, add a smaller fixture for quick local runs.

## Reporting

- Criterion: standard reports and regression comparison support.
- Weigh: allocation summaries per benchmark group.

## Risks

- Bench inputs can be large; keep at least one smaller fixture to avoid
  slow feedback loops.
