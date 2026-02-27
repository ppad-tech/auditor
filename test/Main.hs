{-# LANGUAGE OverloadedStrings #-}

module Main where

import Audit.AArch64
import Audit.AArch64.CallGraph
import Audit.AArch64.Parser
import Audit.AArch64.Taint
import Audit.AArch64.Types
import Data.Aeson (eitherDecodeStrict')
import qualified Data.ByteString.Char8 as B8
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import qualified Data.Text as T
import Test.Tasty
import Test.Tasty.HUnit

-- | Check if a violation is secret-derived (not unknown or structural).
isSecretViolation :: ViolationReason -> Bool
isSecretViolation r = case r of
  SecretBase _     -> True
  SecretIndex _    -> True
  UnknownBase _    -> False
  UnknownIndex _   -> False
  NonConstOffset   -> False  -- Structural violation, not secret-derived

main :: IO ()
main = defaultMain $ testGroup "ppad-auditor" [
    parserTests
  , taintTests
  , auditTests
  , interprocTests
  , provenanceTests
  , taintConfigTests
  , nctTests
  , callGraphTests
  , tailCallTests
  ]

-- Parser tests

parserTests :: TestTree
parserTests = testGroup "Parser" [
    testCase "parse label" $ do
      let src = "foo:\n"
      case parseAsm src of
        Left _ -> assertFailure "parse failed"
        Right lns -> do
          assertEqual "line count" 1 (length lns)
          assertEqual "label" (Just "foo") (lineLabel (head lns))

  , testCase "parse ldr base+imm" $ do
      let src = "ldr x0, [x20, #8]\n"
      case parseAsm src of
        Left _ -> assertFailure "parse failed"
        Right lns -> case lineInstr (head lns) of
          Just (Ldr X0 (BaseImm X20 8)) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse str base+reg" $ do
      let src = "str x1, [x21, x2]\n"
      case parseAsm src of
        Left _ -> assertFailure "parse failed"
        Right lns -> case lineInstr (head lns) of
          Just (Str X1 (BaseReg X21 X2)) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse add" $ do
      let src = "add x0, x1, x2\n"
      case parseAsm src of
        Left _ -> assertFailure "parse failed"
        Right lns -> case lineInstr (head lns) of
          Just (Add X0 X1 (OpReg X2)) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse adrp" $ do
      let src = "adrp x5, _symbol@PAGE\n"
      case parseAsm src of
        Left _ -> assertFailure "parse failed"
        Right lns -> case lineInstr (head lns) of
          Just (Adrp X5 _) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "skip directives" $ do
      let src = ".section __TEXT\n.globl _foo\n_foo:\n  ret\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          -- Should have 4 lines, first two are directives (no instr)
          let instrs = filter ((/= Nothing) . lineInstr) lns
          assertEqual "instruction count" 1 (length instrs)

  , testCase "parse ldr base+symbol" $ do
      let src = "ldr x8, [x8, _foo@GOTPAGEOFF]\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case lineInstr (safeHead lns) of
          Just (Ldr X8 (BaseSymbol X8 "_foo@GOTPAGEOFF")) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse shifted register operand" $ do
      let src = "add x0, x1, x2, lsl #3\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case lineInstr (safeHead lns) of
          Just (Add X0 X1 (OpShiftedReg X2 (LSL 3))) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse plain register operand" $ do
      let src = "add x0, x1, x2\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case lineInstr (safeHead lns) of
          Just (Add X0 X1 (OpReg X2)) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse literal address" $ do
      let src = "ldr x0, =foo\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case lineInstr (safeHead lns) of
          Just (Ldr X0 (Literal "foo")) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse all register types" $ do
      let src = T.unlines
            [ "mov x0, x1"
            , "mov w0, w1"
            , "mov d0, d1"
            , "mov s0, s1"
            , "mov q0, q1"
            , "mov x0, sp"
            , "mov x0, xzr"
            , "mov w0, wzr"
            , "mov x0, fp"
            , "mov x0, lr"
            ]
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> assertEqual "parsed all lines" 10 (length lns)

  , testCase "parse label with instruction" $ do
      let src = "foo: mov x0, x1\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case safeHead lns of
          Line _ (Just "foo") (Just (Mov X0 (OpReg X1))) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse instruction without label" $ do
      let src = "  mov x0, x1\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case safeHead lns of
          Line _ Nothing (Just (Mov X0 (OpReg X1))) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  -- Acquire/release and exclusive memory ops (IMPL20)
  , testCase "parse ldar" $ do
      let src = "ldar x0, [x1]\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case lineInstr (safeHead lns) of
          Just (Ldar X0 (BaseImm X1 0)) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse stlr" $ do
      let src = "stlr x0, [x1]\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case lineInstr (safeHead lns) of
          Just (Stlr X0 (BaseImm X1 0)) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse stxr" $ do
      let src = "stxr w0, x1, [x2]\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case lineInstr (safeHead lns) of
          Just (Stxr W0 X1 (BaseImm X2 0)) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse ldaxr" $ do
      let src = "ldaxr x0, [x1]\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case lineInstr (safeHead lns) of
          Just (Ldaxr X0 (BaseImm X1 0)) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other

  , testCase "parse stlxr" $ do
      let src = "stlxr w0, x1, [x2]\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> case lineInstr (safeHead lns) of
          Just (Stlxr W0 X1 (BaseImm X2 0)) -> pure ()
          other -> assertFailure $ "unexpected: " ++ show other
  ]

safeHead :: [a] -> a
safeHead (x:_) = x
safeHead []    = error "safeHead: empty list"

-- Taint tests

taintTests :: TestTree
taintTests = testGroup "Taint" [
    testCase "public roots" $ do
      let st = initTaintState
      assertEqual "X20 is public" Public (getTaint X20 st)
      assertEqual "X21 is public" Public (getTaint X21 st)
      assertEqual "SP is public" Public (getTaint SP st)

  , testCase "unknown register" $ do
      let st = initTaintState
      assertEqual "X0 is unknown" Unknown (getTaint X0 st)

  , testCase "mov propagates taint" $ do
      let st = initTaintState
          l = Line 1 Nothing (Just (Mov X0 (OpReg X20)))
          st' = analyzeLine l st
      assertEqual "X0 becomes public" Public (getTaint X0 st')

  , testCase "add joins taints" $ do
      let st = initTaintState
          -- X0 = X20 (public) + X1 (unknown) -> unknown
          l = Line 1 Nothing (Just (Add X0 X20 (OpReg X1)))
          st' = analyzeLine l st
      assertEqual "result is unknown" Unknown (getTaint X0 st')

  , testCase "load makes unknown" $ do
      -- Use initTaintStateWith False to test without STG-public assumption
      let st = initTaintStateWith False
          l = Line 1 Nothing (Just (Ldr X0 (BaseImm X20 0)))
          st' = analyzeLine l st
      assertEqual "loaded value is unknown" Unknown (getTaint X0 st')
  ]

-- Audit tests

auditTests :: TestTree
auditTests = testGroup "Audit" [
    testCase "good: public base" $ do
      let src = T.unlines
            [ "foo:"
            , "  ldr x0, [x20, #8]"
            , "  str x0, [x21]"
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "bad: unknown base" $ do
      let src = T.unlines
            [ "foo:"
            , "  ldr x0, [x0]"
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownBase X0 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "bad: secret-derived index" $ do
      let src = T.unlines
            [ "foo:"
            , "  ldr x0, [x21]"      -- x0 = unknown (loaded from heap)
            , "  ldr x1, [x20, x0]"  -- x0 as index -> violation
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownIndex X0 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "good: adrp+add pattern" $ do
      let src = T.unlines
            [ "foo:"
            , "  adrp x8, _const@PAGE"
            , "  add x8, x8, _const@PAGEOFF"
            , "  ldr x0, [x8]"
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "good: cross-block public taint" $ do
      -- x8 is made public in block A, used in block B
      let src = T.unlines
            [ "blockA:"
            , "  adrp x8, _const@PAGE"
            , "  cbz x0, blockB"
            , "blockB:"
            , "  ldr x1, [x8]"  -- x8 should be known public from block A
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "bad: cross-block unknown taint" $ do
      -- x8 is loaded from heap (unknown) in block A, used as base in block B
      let src = T.unlines
            [ "blockA:"
            , "  ldr x8, [x21]"  -- x8 becomes unknown (from heap)
            , "  cbz x0, blockB"
            , "blockB:"
            , "  ldr x1, [x8]"  -- x8 as base should trigger violation
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownBase X8 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "call: no taint propagation to callee" $ do
      -- Taint set before bl should NOT flow into the callee block
      -- The callee starts fresh with public roots only
      let src = T.unlines
            [ "caller:"
            , "  adrp x8, _const@PAGE"  -- x8 = public
            , "  bl callee"
            , "  ret"
            , "callee:"
            , "  ldr x0, [x8]"  -- x8 unknown here (fresh block)
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          -- Should have 1 violation: x8 unknown in callee
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> do
              assertEqual "violation in callee" "callee" (vSymbol v)
              case vReason v of
                UnknownBase X8 -> pure ()
                other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "call: caller-saved invalidation" $ do
      -- x0 is public before call, unknown after (caller-saved)
      let src = T.unlines
            [ "foo:"
            , "  adrp x0, _const@PAGE"  -- x0 = public
            , "  bl bar"
            , "  ldr x1, [x0]"  -- x0 unknown after call (caller-saved)
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownBase X0 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "call: callee-saved preserved" $ do
      -- x19 is callee-saved, stays public across call
      let src = T.unlines
            [ "foo:"
            , "  bl bar"
            , "  ldr x0, [x19]"  -- x19 public (callee-saved)
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "good: stack spill/reload preserves public" $ do
      -- Public value stored to stack, then reloaded, should stay public
      let src = T.unlines
            [ "foo:"
            , "  stp x20, x21, [sp]"    -- Store public roots to stack
            , "  ldr x8, [sp]"          -- Reload x20's value into x8
            , "  ldr x9, [sp, #8]"      -- Reload x21's value into x9
            , "  ldr x0, [x8]"          -- Use x8 as base (should be public)
            , "  ldr x1, [x9]"          -- Use x9 as base (should be public)
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "bad: stack spill/reload preserves unknown" $ do
      -- Unknown value stored to stack, then reloaded, should stay unknown
      let src = T.unlines
            [ "foo:"
            , "  ldr x8, [x21]"         -- x8 = unknown (loaded from heap)
            , "  str x8, [sp, #16]"     -- Store unknown to stack slot
            , "  ldr x9, [sp, #16]"     -- Reload the unknown value
            , "  ldr x0, [x9]"          -- Use as base - violation!
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownBase X9 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "good: pointer spill/reload preserves kind" $ do
      -- A pointer (from adrp) spilled and reloaded should stay KindPtr
      -- and be usable as a base via provenance upgrade
      let src = T.unlines
            [ "foo:"
            , "  adrp x8, _const@PAGE"   -- x8 = Public, ProvPublic, KindPtr
            , "  str x8, [sp, #16]"      -- Spill pointer to stack
            , "  ldr x9, [sp, #16]"      -- Reload: Unknown, ProvPublic, KindPtr
            , "  ldr x0, [x9]"           -- Use as base - allowed via provenance
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "bad: scalar spill/reload doesn't upgrade kind" $ do
      -- A scalar (loaded value) spilled and reloaded should stay KindScalar
      -- even with public provenance, should not be usable as base
      let src = T.unlines
            [ "foo:"
            , "  ldr x8, [x21]"          -- x8 = Unknown, ProvUnknown (from heap)
            , "  add x8, x20, x8"        -- x8 = Unknown, ProvPublic, KindScalar
            , "  str x8, [sp, #16]"      -- Spill scalar to stack
            , "  ldr x9, [sp, #16]"      -- Reload: Unknown, ProvPublic, KindScalar
            , "  ldr x0, [x9]"           -- Use as base - violation!
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownBase X9 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  -- STG stack (x20-relative) spill/reload tests
  , testCase "good: STG stack spill/reload preserves public" $ do
      -- Public value stored to STG stack (x20), then reloaded, stays public
      let src = T.unlines
            [ "foo:"
            , "  adrp x8, _const@PAGE"   -- x8 = Public, ProvPublic, KindPtr
            , "  str x8, [x20, #8]"      -- Store to STG stack slot
            , "  ldr x9, [x20, #8]"      -- Reload from STG stack
            , "  ldr x0, [x9]"           -- Use as base - should be public
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "bad: STG stack spill/reload preserves unknown" $ do
      -- Unknown value stored to STG stack, then reloaded, stays unknown
      let src = T.unlines
            [ "foo:"
            , "  ldr x8, [x21]"          -- x8 = unknown (loaded from heap)
            , "  str x8, [x20, #16]"     -- Store unknown to STG stack slot
            , "  ldr x9, [x20, #16]"     -- Reload the unknown value
            , "  ldr x0, [x9]"           -- Use as base - violation!
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownBase X9 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "good: STG stack pointer spill preserves kind" $ do
      -- A pointer spilled to STG stack and reloaded should stay KindPtr
      let src = T.unlines
            [ "foo:"
            , "  adrp x8, _const@PAGE"   -- x8 = Public, ProvPublic, KindPtr
            , "  str x8, [x20, #24]"     -- Spill pointer to STG stack
            , "  ldr x9, [x20, #24]"     -- Reload: Unknown, ProvPublic, KindPtr
            , "  ldr x0, [x9]"           -- Use as base - allowed via provenance
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "good: STG stack pre-indexed load preserves taint" $ do
      -- Pre-indexed load from STG stack should restore tracked taint
      -- ldr x8, [x20, #16]! loads from x20+16, then updates x20
      let src = T.unlines
            [ "foo:"
            , "  adrp x8, _const@PAGE"   -- x8 = Public, ProvPublic, KindPtr
            , "  str x8, [x20, #16]"     -- Store pointer to STG stack slot 16
            , "  ldr x9, [x20, #16]!"    -- Pre-indexed load from slot 16
            , "  ldr x0, [x9]"           -- Use as base - should be public
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "good: GOT/PLT pattern" $ do
      -- GOTPAGEOFF pattern: adrp + ldr from GOT should produce public
      let src = T.unlines
            [ "foo:"
            , "  adrp x8, _sym@GOTPAGE"
            , "  ldr x8, [x8, _sym@GOTPAGEOFF]"  -- GOT entry -> address
            , "  ldr x0, [x8]"                   -- Use GOT result as base
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  -- Heap taint propagation tests
  , testCase "bad: heap store propagates secret to later load" $ do
      -- Secret stored to heap should taint subsequent heap loads
      -- Using public roots (x21 = Hp) as base addresses to avoid base violations
      let src = T.unlines
            [ "_foo:"
            , "  str x0, [x21]"        -- Store secret x0 to heap (via Hp)
            , "  ldr x9, [x21, #8]"    -- Load from heap -> gets heap taint
            , "  ldr x1, [x20, x9]"    -- Use loaded value as index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              SecretIndex X9 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "bad: heap taints join on multiple stores" $ do
      -- Multiple stores to heap join; one secret contaminates all loads
      -- Using public roots (x21 = Hp) as base addresses
      let src = T.unlines
            [ "_foo:"
            , "  adrp x8, _const@PAGE"  -- x8 = public pointer
            , "  str x8, [x21]"         -- Store public to heap
            , "  str x0, [x21, #8]"     -- Store secret x0 to heap
            , "  ldr x9, [x21, #16]"    -- Load from heap -> secret (joined)
            , "  ldr x1, [x20, x9]"     -- Use as index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              SecretIndex X9 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  -- Refined heap slot tests (Stage 2)
  , testCase "good: refined heap slot preserves public at different offset" $ do
      -- Store secret to offset 0, public to offset 8
      -- Load from offset 8 should get public (refined tracking)
      let src = T.unlines
            [ "_foo:"
            , "  adrp x8, _const@PAGE"  -- x8 = public pointer
            , "  str x0, [x21]"         -- Store secret to offset 0
            , "  str x8, [x21, #8]"     -- Store public pointer to offset 8
            , "  ldr x9, [x21, #8]"     -- Load from offset 8 -> should be public
            , "  ldr x10, [x9]"         -- Use as base - should be safe
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "bad: refined heap slot preserves secret at its offset" $ do
      -- Store public to offset 0, secret to offset 8
      -- Load from offset 8 should get secret (refined tracking)
      let src = T.unlines
            [ "_foo:"
            , "  adrp x8, _const@PAGE"  -- x8 = public pointer
            , "  str x8, [x21]"         -- Store public to offset 0
            , "  str x0, [x21, #8]"     -- Store secret to offset 8
            , "  ldr x9, [x21, #8]"     -- Load from offset 8 -> should be secret
            , "  ldr x10, [x20, x9]"    -- Use as index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              SecretIndex X9 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "bad: refined heap slot falls back for unknown offset" $ do
      -- Store secret at known offset, load from unknown offset
      -- Load should get coarse heap taint (secret)
      let src = T.unlines
            [ "_foo:"
            , "  str x0, [x21]"         -- Store secret to offset 0
            , "  ldr x9, [x21, #16]"    -- Load from offset 16 (no slot) -> coarse
            , "  ldr x10, [x20, x9]"    -- Use as index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              SecretIndex X9 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  -- Acquire/release and exclusive memory ops (IMPL20)
  , testCase "bad: ldar from unknown base" $ do
      -- ldar should be checked like ldr
      let src = T.unlines
            [ "_foo:"
            , "  ldar x8, [x0]"   -- x0 is unknown -> violation
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownBase X0 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "good: stlr to stack preserves taint" $ do
      -- stlr should track stack slots like str
      let src = T.unlines
            [ "_foo:"
            , "  adrp x8, _const@PAGE"  -- x8 = public
            , "  stlr x8, [sp]"         -- Store public to stack
            , "  ldr x9, [sp]"          -- Reload -> public
            , "  ldr x10, [x9]"         -- Use as base -> safe
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "good: stxr status register is public" $ do
      -- stxr status register should be Public, allowing use as index
      -- Note: w0 and x0 are separate in our model, so use w0 directly
      let src = T.unlines
            [ "_foo:"
            , "  stxr w0, x1, [x21]"   -- w0 = status (public scalar)
            , "  ldr x8, [x20, w0]"    -- Use w0 as index -> safe
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "good: stlxr status register is public" $ do
      -- stlxr status register should be Public
      let src = T.unlines
            [ "_foo:"
            , "  stlxr w0, x1, [x21]"  -- w0 = status (public scalar)
            , "  ldr x8, [x20, w0]"    -- Use w0 as index -> safe
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))
  ]

-- Inter-procedural tests

interprocTests :: TestTree
interprocTests = testGroup "InterProc" [
    testCase "interproc: callee sets x0 public" $ do
      -- callee sets x0 to a public value; caller uses x0 after call
      -- With interproc, the summary should show x0 is public
      let src = T.unlines
            [ "_callee:"
            , "  adrp x0, _const@PAGE"  -- x0 = public
            , "  ret"
            , "_caller:"
            , "  bl _callee"
            , "  ldr x1, [x0]"  -- x0 should be public via summary
            , "  ret"
            ]
      -- Default mode: x0 unknown after call (caller-saved invalidated)
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "default: 1 violation" 1 (length (arViolations ar))
      -- Interproc mode: x0 public via summary
      case auditInterProc "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "interproc: 0 violations" 0 (length (arViolations ar))

  , testCase "interproc: callee leaves x0 unknown" $ do
      -- callee loads into x0; caller uses x0 after call
      let src = T.unlines
            [ "_callee:"
            , "  ldr x0, [x21]"  -- x0 = unknown (loaded from heap)
            , "  ret"
            , "_caller:"
            , "  bl _callee"
            , "  ldr x1, [x0]"  -- x0 unknown in both modes
            , "  ret"
            ]
      -- Both modes should report violation
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "default: 1 violation" 1 (length (arViolations ar))
      case auditInterProc "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "interproc: 1 violation" 1 (length (arViolations ar))

  , testCase "interproc: default mode unchanged" $ do
      -- Verify default mode behavior is unchanged
      let src = T.unlines
            [ "foo:"
            , "  adrp x8, _const@PAGE"
            , "  bl bar"
            , "  ldr x0, [x8]"  -- x8 unknown after call (caller-saved)
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "1 violation" 1 (length (arViolations ar))
  ]

-- Provenance tests

provenanceTests :: TestTree
provenanceTests = testGroup "Provenance" [
    testCase "good: mov from public root preserves provenance" $ do
      -- mov from public root should preserve public provenance
      let src = T.unlines
            [ "foo:"
            , "  mov x8, x20"      -- x8 = copy of public root
            , "  ldr x0, [x8]"     -- x8 should be public via provenance
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "good: add #imm preserves provenance" $ do
      -- add with immediate preserves provenance from source
      let src = T.unlines
            [ "foo:"
            , "  add x8, x20, #16"  -- x8 = public root + offset
            , "  ldr x0, [x8]"      -- x8 should be public via provenance
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "bad: load clears provenance" $ do
      -- Loading from memory should clear provenance
      let src = T.unlines
            [ "foo:"
            , "  mov x8, x20"       -- x8 = public
            , "  ldr x8, [x8]"      -- x8 = unknown (loaded from memory)
            , "  ldr x0, [x8]"      -- x8 as base should be violation
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownBase X8 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "good: orr with xzr preserves provenance" $ do
      -- orr with zero register should preserve provenance
      let src = T.unlines
            [ "foo:"
            , "  mov x8, x20"       -- x8 = public
            , "  orr x9, x8, xzr"   -- x9 = x8 | 0 = copy with provenance
            , "  ldr x0, [x9]"      -- x9 should be public
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "good: pointer untagging preserves public provenance" $ do
      -- Untagging a register with ProvPublic preserves provenance
      let src = T.unlines
            [ "foo:"
            , "  mov x8, x20"                     -- x8 = Public, ProvPublic
            , "  and x8, x8, #0xfffffffffffffff8" -- untag preserves ProvPublic
            , "  ldr x0, [x8]"                    -- should be safe
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "bad: pointer untagging doesn't upgrade unknown provenance" $ do
      -- Untagging a register with ProvUnknown doesn't make it safe
      let src = T.unlines
            [ "foo:"
            , "  ldr x8, [x21]"    -- x8 = Unknown, ProvUnknown (from heap)
            , "  and x8, x8, #-8"  -- untag doesn't upgrade ProvUnknown
            , "  ldr x0, [x8]"     -- violation: x8 is Unknown, ProvUnknown
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "one violation" 1 (length (arViolations ar))

  , testCase "bad: scalar cannot be laundered via provenance" $ do
      -- A scalar value added to a public pointer should NOT become a valid
      -- base register, even though the result has public provenance.
      -- This is the key case that kind tracking prevents.
      let src = T.unlines
            [ "foo:"
            , "  ldr x8, [x21]"    -- x8 = Unknown, ProvUnknown (from heap)
            , "  add x9, x20, x8"  -- x9 = Unknown, ProvPublic, KindScalar
            , "  ldr x0, [x9]"     -- violation: x9 is scalar, not pointer
            , "  ret"
            ]
      case audit "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              UnknownBase X9 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"
  ]

-- Taint config tests

taintConfigTests :: TestTree
taintConfigTests = testGroup "TaintConfig" [
    testCase "parse valid config" $ do
      let json = B8.pack "{\"foo\": {\"secret\": [\"X0\"], \"public\": [\"X1\"]}}"
      case eitherDecodeStrict' json :: Either String TaintConfig of
        Left e -> assertFailure $ "parse failed: " ++ e
        Right cfg -> do
          let policy = Map.lookup "foo" (tcPolicies cfg)
          case policy of
            Nothing -> assertFailure "missing policy for 'foo'"
            Just p -> do
              assertEqual "secret regs" (Set.singleton X0) (apSecret p)
              assertEqual "public regs" (Set.singleton X1) (apPublic p)

  , testCase "parse invalid register" $ do
      let json = B8.pack "{\"foo\": {\"secret\": [\"INVALID\"]}}"
      case eitherDecodeStrict' json :: Either String TaintConfig of
        Left _ -> pure ()  -- Expected to fail
        Right _ -> assertFailure "should have failed on invalid register"

  , testCase "seedArgs marks secret" $ do
      let policy = ArgPolicy (Set.singleton X0) Set.empty Set.empty Set.empty Set.empty
          st = seedArgs policy initTaintState
      assertEqual "X0 is secret" Secret (getTaint X0 st)

  , testCase "seedArgs marks public" $ do
      let policy = ArgPolicy Set.empty (Set.singleton X0) Set.empty Set.empty Set.empty
          st = seedArgs policy initTaintState
      assertEqual "X0 is public" Public (getTaint X0 st)

  , testCase "secret takes precedence over public" $ do
      let policy = ArgPolicy (Set.singleton X0) (Set.singleton X0) Set.empty Set.empty Set.empty
          st = seedArgs policy initTaintState
      assertEqual "X0 is secret" Secret (getTaint X0 st)

  , testCase "secret_pointee load with imm offset produces Secret" $ do
      -- x0 is pointer to secret data; ldr through it produces Secret
      let src = T.unlines
            [ "_foo:"
            , "  ldr x1, [x0, #8]"   -- Load through secret_pointee
            , "  ldr x2, [x21, x1]"  -- Use as index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty (Set.singleton X0)
                    Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> assertEqual "secret index" (SecretIndex X1) (vReason v)
            _   -> assertFailure "expected exactly one violation"

  , testCase "secret_pointee load with reg offset produces Secret" $ do
      -- x0 is pointer to secret data; ldr [x0, x1] produces Secret
      -- x1 is unknown, so we get: unknown index x1 + secret index x2
      let src = T.unlines
            [ "_foo:"
            , "  ldr x2, [x0, x1]"   -- Load through secret_pointee with reg idx
            , "  ldr x3, [x21, x2]"  -- Use as index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty (Set.singleton X0)
                    Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          -- Two violations: unknown x1 index, secret x2 index
          assertEqual "two violations" 2 (length (arViolations ar))
          let reasons = map vReason (arViolations ar)
          assertBool "has secret index x2" (SecretIndex X2 `elem` reasons)

  , testCase "secret takes precedence over secret_pointee" $ do
      -- If both secret and secret_pointee, secret wins (scalar, not pointer)
      let policy = ArgPolicy (Set.singleton X0) Set.empty (Set.singleton X0)
                     Set.empty Set.empty
          st = seedArgs policy initTaintState
      assertEqual "X0 is secret" Secret (getTaint X0 st)
      -- Secret scalar is not a secret_pointee (provenance is ProvUnknown)
      assertEqual "X0 provenance" ProvUnknown (getProvenance X0 st)

  , testCase "non-pointer arithmetic invalidates secret_pointee" $ do
      -- mul produces KindScalar, so x0 is no longer a valid pointer
      -- Loads through it go to coarse heap bucket (Unknown), not Secret
      let src = T.unlines
            [ "_foo:"
            , "  mul x0, x0, x1"     -- Multiply -> KindScalar
            , "  ldr x2, [x0, #0]"   -- Load from heap bucket (not secret)
            , "  ldr x3, [x21, x2]"  -- Use as index -> unknown, not secret
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty (Set.singleton X0)
                    Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          -- No secret violations (x2 is Unknown from heap, not Secret)
          assertEqual "no secret violations" 0
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  , testCase "pointer arithmetic preserves secret_pointee" $ do
      -- add with immediate keeps KindPtr, so x0 is still secret_pointee
      let src = T.unlines
            [ "_foo:"
            , "  add x0, x0, #8"     -- Pointer arithmetic -> KindPtr
            , "  ldr x1, [x0, #0]"   -- Load through secret_pointee -> Secret
            , "  ldr x2, [x21, x1]"  -- Use as index -> secret violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty (Set.singleton X0)
                    Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one secret violation" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  , testCase "secret arg causes violation on indexed access" $ do
      let src = T.unlines
            [ "_mul_wnaf:"
            , "  ldr x8, [x20, x0]"  -- x0 as index
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_mul_wnaf"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              SecretIndex X0 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "public arg allows indexed access" $ do
      let src = T.unlines
            [ "_foo:"
            , "  ldr x8, [x20, x0]"  -- x0 as index
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty (Set.singleton X0) Set.empty Set.empty Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "interproc with config" $ do
      let src = T.unlines
            [ "_mul_wnaf:"
            , "  ldr x8, [x20, x0]"  -- x0 as secret index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_mul_wnaf"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))

  -- STG stack slot seeding tests
  , testCase "parse stg_secret/stg_public in config" $ do
      let json = B8.pack $ unlines
            [ "{"
            , "  \"_foo\": {"
            , "    \"secret\": [\"X0\"],"
            , "    \"stg_secret\": [8, 152],"
            , "    \"stg_public\": [24]"
            , "  }"
            , "}"
            ]
      case eitherDecodeStrict' json :: Either String TaintConfig of
        Left e -> assertFailure $ "parse failed: " ++ e
        Right cfg -> do
          let policy = Map.lookup "_foo" (tcPolicies cfg)
          case policy of
            Nothing -> assertFailure "missing policy for '_foo'"
            Just p -> do
              assertEqual "stg_secret" (Set.fromList [8, 152]) (apStgSecret p)
              assertEqual "stg_public" (Set.singleton 24) (apStgPublic p)

  , testCase "stg_secret seeds STG stack slot as secret" $ do
      -- Load from seeded secret STG stack slot should yield secret
      let src = T.unlines
            [ "_foo:"
            , "  ldr x8, [x20, #8]"   -- Load from secret STG slot
            , "  ldr x9, [x21, x8]"   -- Use as index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty Set.empty (Set.singleton 8) Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              SecretIndex X8 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "stg_public seeds STG stack slot as public" $ do
      -- Load from seeded public STG stack slot should yield public
      let src = T.unlines
            [ "_foo:"
            , "  ldr x8, [x20, #16]"  -- Load from public STG slot
            , "  ldr x9, [x21, x8]"   -- Use as index -> should be safe
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty Set.empty Set.empty (Set.singleton 16))) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  , testCase "stg_secret takes precedence over stg_public" $ do
      -- If same offset in both lists, secret wins
      let src = T.unlines
            [ "_foo:"
            , "  ldr x8, [x20, #8]"   -- Load from slot in both lists
            , "  ldr x9, [x21, x8]"   -- Use as index -> violation (secret wins)
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty Set.empty
                    (Set.singleton 8) (Set.singleton 8))) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              SecretIndex X8 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  -- STG stack delta tracking tests (IMPL19)
  , testCase "stg_secret preserved after sub x20" $ do
      -- Seed secret at offset 8, then sub x20, x20, #16
      -- After sub, old offset 8 maps to new offset 24
      let src = T.unlines
            [ "_foo:"
            , "  sub x20, x20, #16"   -- x20 -= 16, shift slots by +16
            , "  ldr x8, [x20, #24]"  -- Load from new offset 24 (was 8)
            , "  ldr x9, [x21, x8]"   -- Use as index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty Set.empty (Set.singleton 8) Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              SecretIndex X8 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "stg_secret preserved after add x20" $ do
      -- Seed secret at offset 24, then add x20, x20, #16
      -- After add, old offset 24 maps to new offset 8
      let src = T.unlines
            [ "_foo:"
            , "  add x20, x20, #16"   -- x20 += 16, shift slots by -16
            , "  ldr x8, [x20, #8]"   -- Load from new offset 8 (was 24)
            , "  ldr x9, [x21, x8]"   -- Use as index -> violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty Set.empty (Set.singleton 24) Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          assertEqual "one violation" 1 (length (arViolations ar))
          case arViolations ar of
            [v] -> case vReason v of
              SecretIndex X8 -> pure ()
              other -> assertFailure $ "wrong reason: " ++ show other
            _ -> assertFailure "expected one violation"

  , testCase "stg slot cleared on non-constant x20 update" $ do
      -- Secret at offset 8, then x20 updated non-constantly
      -- Should clear slot map. With STG-public assumption, load yields public.
      -- Note: x20 itself becomes unknown, causing a base violation
      let src = T.unlines
            [ "_foo:"
            , "  add x20, x20, x1"    -- Non-constant update clears map, x20 unknown
            , "  ldr x8, [x20, #8]"   -- Unknown base x20, load yields public (STG)
            , "  ldr x9, [x21, x8]"   -- x8 is public, no index violation
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy Set.empty Set.empty Set.empty (Set.singleton 8) Set.empty)) True
      case auditWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> do
          -- One violation: unknown base x20
          -- (x8 is public due to STG-public assumption after map clear)
          assertEqual "one violation" 1 (length (arViolations ar))
  ]

-- NCT scanner tests

nctTests :: TestTree
nctTests = testGroup "NCT" [
    testCase "cond branch: bcond" $ do
      let src = T.unlines
            [ "_foo:"
            , "  cmp x0, x1"
            , "  b.eq target"
            , "target:"
            , "  ret"
            ]
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          case Map.lookup "_foo" m of
            Nothing -> assertFailure "no findings for _foo"
            Just fs -> do
              assertEqual "one finding" 1 (length fs)
              case fs of
                [f] -> assertEqual "reason" CondBranch (nctReason f)
                _ -> assertFailure "expected one finding"

  , testCase "cond branch: cbz" $ do
      let src = "foo:\n  cbz x0, target\ntarget:\n  ret\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          case Map.lookup "foo" m of
            Nothing -> assertFailure "no findings"
            Just fs -> case fs of
              [f] -> assertEqual "reason" CondBranch (nctReason f)
              _ -> assertFailure $ "expected 1 finding, got " ++ show (length fs)

  , testCase "cond branch: tbz" $ do
      let src = "foo:\n  tbz x0, #5, target\ntarget:\n  ret\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          case Map.lookup "foo" m of
            Nothing -> assertFailure "no findings"
            Just fs -> case fs of
              [f] -> assertEqual "reason" CondBranch (nctReason f)
              _ -> assertFailure $ "expected 1 finding"

  , testCase "indirect branch: br" $ do
      let src = "foo:\n  br x8\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          case Map.lookup "foo" m of
            Nothing -> assertFailure "no findings"
            Just fs -> case fs of
              [f] -> assertEqual "reason" IndirectBranch (nctReason f)
              _ -> assertFailure "expected 1 finding"

  , testCase "indirect branch: blr" $ do
      let src = "foo:\n  blr x8\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          case Map.lookup "foo" m of
            Nothing -> assertFailure "no findings"
            Just fs -> case fs of
              [f] -> assertEqual "reason" IndirectBranch (nctReason f)
              _ -> assertFailure "expected 1 finding"

  , testCase "div: udiv" $ do
      let src = "foo:\n  udiv x0, x1, x2\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          case Map.lookup "foo" m of
            Nothing -> assertFailure "no findings"
            Just fs -> case fs of
              [f] -> assertEqual "reason" Div (nctReason f)
              _ -> assertFailure "expected 1 finding"

  , testCase "div: sdiv" $ do
      let src = "foo:\n  sdiv x0, x1, x2\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          case Map.lookup "foo" m of
            Nothing -> assertFailure "no findings"
            Just fs -> case fs of
              [f] -> assertEqual "reason" Div (nctReason f)
              _ -> assertFailure "expected 1 finding"

  , testCase "no finding: mul (DIT)" $ do
      -- mul is DIT per ARM docs
      let src = "foo:\n  mul x0, x1, x2\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          assertEqual "no findings" Nothing (Map.lookup "foo" m)

  , testCase "no finding: madd (DIT)" $ do
      -- madd is DIT per ARM docs
      let src = "foo:\n  madd x0, x1, x2, x3\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          assertEqual "no findings" Nothing (Map.lookup "foo" m)

  , testCase "no finding: umulh (DIT)" $ do
      -- umulh is DIT per ARM docs
      let src = "foo:\n  umulh x0, x1, x2\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          assertEqual "no findings" Nothing (Map.lookup "foo" m)

  , testCase "no finding: lsl with reg (DIT)" $ do
      -- variable shifts are DIT per ARM docs
      let src = "foo:\n  lsl x0, x1, x2\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          assertEqual "no findings" Nothing (Map.lookup "foo" m)

  , testCase "no finding: lsr with reg (DIT)" $ do
      -- variable shifts are DIT per ARM docs
      let src = "foo:\n  lsr x0, x1, x2\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          assertEqual "no findings" Nothing (Map.lookup "foo" m)

  , testCase "no finding: lsl with imm" $ do
      -- lsl x0, x1, #5 should NOT flag (immediate shift)
      let src = "foo:\n  lsl x0, x1, #5\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          assertEqual "no findings" Nothing (Map.lookup "foo" m)

  , testCase "reg-index: ldr [xN, xM]" $ do
      let src = "foo:\n  ldr x0, [x1, x2]\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          case Map.lookup "foo" m of
            Nothing -> assertFailure "no findings"
            Just fs -> case fs of
              [f] -> assertEqual "reason" RegIndexAddr (nctReason f)
              _ -> assertFailure "expected 1 finding"

  , testCase "reg-index: str [xN, xM, lsl #3]" $ do
      let src = "foo:\n  str x0, [x1, x2, lsl #3]\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          case Map.lookup "foo" m of
            Nothing -> assertFailure "no findings"
            Just fs -> case fs of
              [f] -> assertEqual "reason" RegIndexAddr (nctReason f)
              _ -> assertFailure "expected 1 finding"

  , testCase "no finding: ldr [xN, #imm]" $ do
      -- Immediate offset is safe
      let src = "foo:\n  ldr x0, [x1, #8]\n"
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          assertEqual "no findings" Nothing (Map.lookup "foo" m)

  , testCase "grouping by function symbol" $ do
      let src = T.unlines
            [ "_foo:"
            , "  cbz x0, L1"
            , "L1:"
            , "  ret"
            , "_bar:"
            , "  udiv x0, x1, x2"
            , "  br x8"
            , "  ret"
            ]
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let m = scanNct lns
          assertEqual "foo: 1 finding" (Just 1) (fmap length (Map.lookup "_foo" m))
          assertEqual "bar: 2 findings" (Just 2) (fmap length (Map.lookup "_bar" m))
          -- L1 is local, findings should stay with _foo
          assertEqual "L1 not a key" Nothing (Map.lookup "L1" m)
  ]

-- Call graph tests

callGraphTests :: TestTree
callGraphTests = testGroup "CallGraph" [
    testCase "symbolExists: existing symbol" $ do
      let src = T.unlines
            [ "_foo:"
            , "  ret"
            ]
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let cg = buildCallGraph lns
          assertEqual "symbol exists" True (symbolExists "_foo" cg)

  , testCase "symbolExists: missing symbol" $ do
      let src = T.unlines
            [ "_foo:"
            , "  ret"
            ]
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let cg = buildCallGraph lns
          assertEqual "symbol missing" False (symbolExists "_bar" cg)

  , testCase "reachableSymbols: direct call" $ do
      let src = T.unlines
            [ "_foo:"
            , "  bl _bar"
            , "  ret"
            , "_bar:"
            , "  ret"
            ]
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let cg = buildCallGraph lns
              reachable = reachableSymbols "_foo" cg
          assertEqual "foo reachable" True (Set.member "_foo" reachable)
          assertEqual "bar reachable" True (Set.member "_bar" reachable)
          assertEqual "count" 2 (Set.size reachable)

  , testCase "reachableSymbols: transitive call" $ do
      let src = T.unlines
            [ "_foo:"
            , "  bl _bar"
            , "  ret"
            , "_bar:"
            , "  bl _baz"
            , "  ret"
            , "_baz:"
            , "  ret"
            ]
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let cg = buildCallGraph lns
              reachable = reachableSymbols "_foo" cg
          assertEqual "baz reachable from foo" True (Set.member "_baz" reachable)
          assertEqual "count" 3 (Set.size reachable)

  , testCase "reachableSymbols: no callees" $ do
      let src = T.unlines
            [ "_foo:"
            , "  ret"
            , "_bar:"
            , "  ret"
            ]
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let cg = buildCallGraph lns
              reachable = reachableSymbols "_foo" cg
          assertEqual "only foo reachable" (Set.singleton "_foo") reachable

  , testCase "reachableSymbols: missing root returns empty" $ do
      let src = T.unlines
            [ "_foo:"
            , "  ret"
            ]
      case parseAsm src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right lns -> do
          let cg = buildCallGraph lns
              reachable = reachableSymbols "_missing" cg
          assertEqual "empty set" Set.empty reachable
  ]

-- Tail call inter-procedural tests

tailCallTests :: TestTree
tailCallTests = testGroup "TailCall" [

  -- Basic tail call taint propagation
  -- Uses x23 (R2 in STG) since x22 (HpLim) is a public root
    testCase "tail call propagates unknown taint" $ do
      let src = T.unlines
            [ "_caller:"
            , "  ldr x23, [x21]"
            , "  b _callee_info"
            , "_callee_info:"
            , "  ldr x0, [x20, x23]"
            , "  ret"
            ]
      case auditInterProc "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "one violation" 1 (length (arViolations ar))

  , testCase "tail call propagates secret taint" $ do
      let src = T.unlines
            [ "_caller:"
            , "  mov x22, x0"
            , "  b _callee_info"
            , "_callee_info:"
            , "  ldr x1, [x20, x22]"
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_caller"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          assertEqual "secret violation" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  -- Local branches still work
  , testCase "local branch is intra-procedural" $ do
      let src = T.unlines
            [ "_foo:"
            , "  mov x0, x1"
            , "  b Llocal"
            , "Llocal:"
            , "  ldr x2, [x20, x0]"
            , "  ret"
            ]
      case auditInterProc "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "one unknown violation" 1 (length (arViolations ar))

  , testCase "NCG local branch (Lc prefix) is intra-procedural" $ do
      let src = T.unlines
            [ "_foo:"
            , "  mov x22, x0"
            , "  b LcaB"
            , "LcaB:"
            , "  ldr x1, [x20, x22]"
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          assertEqual "secret violation" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  -- Chain of tail calls
  , testCase "chain of tail calls propagates taint" $ do
      let src = T.unlines
            [ "_a:"
            , "  mov x22, x0"
            , "  b _b_info"
            , "_b_info:"
            , "  mov x23, x22"
            , "  b _c_info"
            , "_c_info:"
            , "  ldr x1, [x20, x23]"
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_a"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          assertEqual "secret violation" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  -- Indirect call preserves callee-saved (ABI requirement)
  , testCase "indirect call preserves callee-saved taint" $ do
      let src = T.unlines
            [ "_foo:"
            , "  mov x23, x0"
            , "  ldr x8, [x19]"
            , "  blr x8"
            , "  ldr x1, [x20, x23]"
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          -- x23 is callee-saved, so taint preserved across blr
          assertEqual "x23 secret preserved" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  -- Tail call to unknown function
  , testCase "tail call to unknown function is conservative" $ do
      let src = T.unlines
            [ "_foo:"
            , "  mov x22, x0"
            , "  b _unknown_info"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar -> assertEqual "no violations" 0 (length (arViolations ar))

  -- Secret pointee across tail call
  , testCase "secret_pointee propagates across tail call" $ do
      let src = T.unlines
            [ "_caller:"
            , "  mov x22, x0"
            , "  b _callee_info"
            , "_callee_info:"
            , "  ldr x1, [x22, #0]"
            , "  ldr x2, [x20, x1]"
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_caller"
                  (ArgPolicy Set.empty Set.empty (Set.singleton X0)
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          assertEqual "secret violation" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  -- Mutual tail calls (fixpoint test)
  , testCase "mutual tail calls reach fixpoint" $ do
      let src = T.unlines
            [ "_a_info:"
            , "  cbnz x0, Lskip"
            , "  b _b_info"
            , "Lskip:"
            , "  ret"
            , "_b_info:"
            , "  ldr x1, [x20, x22]"
            , "  b _a_info"
            ]
          cfg = TaintConfig (Map.singleton "_a_info"
                  (ArgPolicy (Set.singleton X22) Set.empty Set.empty
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          assertEqual "secret violation in cycle" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  -- Mixed bl and b calls
  , testCase "bl followed by tail call" $ do
      let src = T.unlines
            [ "_caller:"
            , "  mov x22, x0"
            , "  bl _helper"
            , "  b _callee_info"
            , "_helper:"
            , "  ret"
            , "_callee_info:"
            , "  ldr x1, [x20, x22]"
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_caller"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          assertEqual "secret violation" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  -- ABI argument registers preserved across in-file tail calls
  , testCase "tail call preserves x0 argument taint" $ do
      let src = T.unlines
            [ "_caller:"
            , "  b _callee_info"
            , "_callee_info:"
            , "  ldr x1, [x20, x0]"
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_caller"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          assertEqual "x0 secret preserved" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  -- Callee-saved registers preserved across external bl calls
  , testCase "external bl preserves callee-saved taint" $ do
      let src = T.unlines
            [ "_foo:"
            , "  mov x23, x0"
            , "  bl _external_func"
            , "  ldr x1, [x20, x23]"
            , "  ret"
            ]
          cfg = TaintConfig (Map.singleton "_foo"
                  (ArgPolicy (Set.singleton X0) Set.empty Set.empty
                    Set.empty Set.empty)) True
      case auditInterProcWithConfig cfg "test" src of
        Left e -> assertFailure $ "parse failed: " ++ show e
        Right ar ->
          assertEqual "x23 secret preserved across external call" 1
            (length $ filter isSecretViolation (map vReason (arViolations ar)))

  ]
