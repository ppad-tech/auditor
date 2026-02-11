# ARCH7: Sidecar Config for Secret/Public Arguments

## Goal

Allow users to declare, per function, which argument registers are
secret or public so the taint analysis can seed entry-state taint and
catch secret-dependent memory accesses.

## Scope

- Sidecar JSON config file supplied to the CLI.
- Per-symbol argument policies based on register names.
- No new dependencies beyond existing aeson/text/containers.

## Config Model

- JSON object mapping function symbol to argument policy.
- Each policy specifies optional `secret` and `public` lists of
  registers.

Example:

{
  "mul_wnaf": {
    "secret": ["X0"],
    "public": ["X1", "X2", "X3"]
  }
}

Semantics:

- `secret` registers are tainted Secret at function entry.
- `public` registers are tainted Public at function entry.
- Unlisted registers keep default init taint (public roots only).
- If a register appears in both lists, treat as Secret.

## Integration Points

- Extend the CLI to accept `--taint-config <path>`.
- Parse config once and map symbols to argument policies.
- Seed the entry TaintState for each function before dataflow.
- Inter-proc summaries stay taint-based; entry seeding applies at
  function boundaries.

## Reporting

- No output changes, but violations now include secret-indexed accesses
  when seeded.
- Optional warning if a function has a policy but is not found in the
  assembly.

## Risks

- Incorrect register naming in config -> no effect. Validate names and
  report errors early.
- Over-tainting can increase false positives, which is acceptable.
