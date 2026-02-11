# ARCH8: Inter-Procedural Performance Caches

## Goal

Eliminate avoidable recomputation in inter-procedural analysis by
caching call-graph and function block ranges, reducing worklist
iteration cost on large inputs.

## Scope

- Precompute call graph once per run.
- Precompute per-function block ranges/indices once per run.
- Keep analysis semantics unchanged.

## Hotspots

- `runInterProc` rebuilds call graph and rescans functions each
  iteration.
- `functionBlocks` linearly scans blocks every call.

## Architecture

### Call Graph Cache

- Build `callGraph :: Map Text [Text]` once.
- Build `callerMap :: Map Text [Text]` once by inverting the call graph.
- Inter-proc loop uses `callerMap` for worklist expansion.

### Function Block Cache

- Build `funcBlocks :: Map Text [Int]` once using a single pass through
  block labels.
- Optionally store `(startIdx, endIdx)` to avoid per-block membership
  sets where possible.

## Integration

- Add helper(s) in `CFG` or `Taint` to compute caches.
- Thread caches into `runInterProc` and config-aware variants.
- Preserve existing APIs where possible; add internal variants if
  needed.

## Risks

- Incorrect function boundary detection could change analysis coverage.
  Use existing `isFunctionLabel` semantics to derive ranges.
- Memory overhead is minimal compared to analysis state.
