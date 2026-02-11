# ARCH18: STG Stack Slot Seeding via Taint Config

## Goal

Allow taint configuration to seed STG stack slots (x20-relative offsets)
so secrets passed on the STG stack can be introduced into the analysis.

## Scope

- Extend taint config JSON schema with optional STG stack slot lists.
- Apply seeding at function entry alongside register seeding.

## Config Model

Example:

{
  "_mul_wnaf_info": {
    "secret": ["X23"],
    "stg_secret": [8, 152],
    "stg_public": [24]
  }
}

Semantics:

- `stg_secret`: mark `tsStgStack` at those offsets as Secret.
- `stg_public`: mark `tsStgStack` at those offsets as Public.
- If an offset appears in both, secret wins.
- Offsets are signed integers (bytes) relative to `x20`.

## Integration Points

- Extend `ArgPolicy` to include STG stack slot lists.
- Update JSON parsing and validation.
- Update `seedArgs` (or add `seedStgStack`) to apply slot seeding.
- Apply seeding at function entry for config-aware runs.

## Risks

- Incorrect offsets cause false positives or missed findings.
- Stack slot tracking assumes `x20` is stable until modified; SP-like
  clearing already handles `x20` updates.
