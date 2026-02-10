# IMPL3: Enforce Intra-Procedural Call Boundaries

## Summary

Ensure calls do not create CFG edges to callees, aligning behavior with
"no inter-procedural analysis" and preventing taint flow into callee
blocks via `bl` labels.

## Steps

1) Update CFG successor labeling
- Remove `Bl` from `successorLabels` in `Audit.AArch64.CFG`.
- Leave fallthrough behavior unchanged so execution continues after
  calls within the same function.

2) Confirm call-site taint model
- Keep `Bl`/`Blr` handling in `Audit.AArch64.Taint.transfer` as
  caller-saved invalidation only.
- Ensure no additional propagation from a callee block occurs.

3) Tests
- Add a fixture with a `bl` to a local label and verify no CFG edge is
  created (taint should not propagate into the callee block).
- Add a fixture where taint is set before a `bl` and used after it,
  ensuring caller-saved invalidation still applies.

4) Docs
- Update README limitations if needed to clarify that call targets in
  the same file are not traversed.

## Files to Touch

- `lib/Audit/AArch64/CFG.hs`
- `test/` fixtures and unit tests
- `README.md` (if clarification needed)
