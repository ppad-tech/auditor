# IMPL20: AArch64 Acquire/Release and Exclusive Memory Ops

## Changes

1. Update instruction set (`lib/Audit/AArch64/Types.hs`):
   - Add `Ldar/Ldarb/Ldarh`, `Stlr/Stlrb/Stlrh`.
   - Add `Ldxr/Ldxrb/Ldxrh`, `Stxr/Stxrb/Stxrh`.
   - Add `Ldaxr/Ldaxrb/Ldaxrh`, `Stlxr/Stlxrb/Stlxrh`.
   - Model exclusive stores as `Stxr status src addr` (status is a reg).

2. Update parser (`lib/Audit/AArch64/Parser.hs`):
   - Parse new mnemonics with the same address mode parser as `ldr/str`.
   - For `stxr` family, parse status reg, src reg, addr.

3. Update taint transfer (`lib/Audit/AArch64/Taint.hs`):
   - Treat new load variants like `Ldr/Ldrb/Ldrh`.
   - Treat new store variants like `Str/Strb/Strh`.
   - For `stxr`/`stlxr`, set status reg to Public/ProvPublic/KindScalar
     after the store tracking.

4. Update memory access extraction (`lib/Audit/AArch64/Check.hs`):
   - `getMemoryAccess` should include all new load/store variants.

5. Add tests (`test/Main.hs`):
   - Minimal parsing tests for `ldar` and `stlr`.
   - A taint test showing `ldar` from secret-derived address is flagged.
   - A `stxr` test that confirms the status reg is Public and that the
     store participates in stack tracking.

## Notes

- Keep lines under 80 chars.
- Avoid new dependencies.
