{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64.NCT
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Static non-constant-time instruction scanner for AArch64 assembly.
-- Flags instructions that typically introduce timing variability.

module Audit.AArch64.NCT (
    -- * Types
    NctReason(..)
  , NctFinding(..)
    -- * Scanner
  , scanNct
    -- * GHC runtime classification
  , LineMap
  , buildLineMap
  , isGhcRuntimeFinding
  , filterGhcRuntime
  ) where

import Audit.AArch64.CFG (isFunctionLabel)
import Audit.AArch64.Types
import Control.DeepSeq (NFData)
import Data.IntMap.Strict (IntMap)
import Data.List (foldl')
import qualified Data.IntMap.Strict as IntMap
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Text (Text, isInfixOf, isPrefixOf, isSuffixOf)
import GHC.Generics (Generic)

-- | Reason for flagging an instruction as non-constant-time.
data NctReason
  = CondBranch      -- ^ Conditional branch (b.<cond>, cbz, cbnz, tbz, tbnz)
  | IndirectBranch  -- ^ Indirect branch (br, blr)
  | Div             -- ^ Division (udiv, sdiv)
  | RegIndexAddr    -- ^ Register-indexed memory access
  deriving (Eq, Ord, Show, Generic, NFData)

-- | A non-constant-time finding.
data NctFinding = NctFinding
  { nctLine   :: !Int       -- ^ Source line number
  , nctInstr  :: !Instr     -- ^ The flagged instruction
  , nctReason :: !NctReason -- ^ Why it was flagged
  } deriving (Eq, Show, Generic, NFData)

-- | Scan parsed lines for non-constant-time instructions.
-- Returns findings grouped by function symbol.
scanNct :: [Line] -> Map Text [NctFinding]
scanNct = finalize . foldl' step (unknownSym, Map.empty)
  where
    unknownSym = "<unknown>"

    step (curSym, acc) ln =
      let sym' = case lineLabel ln of
            Just lbl | isFunctionLabel lbl -> lbl
            _ -> curSym
          findings = classifyLine ln
          acc' = case findings of
            [] -> acc
            _  -> Map.insertWith (++) sym' findings acc
      in  (sym', acc')

    finalize (_, acc) = fmap reverse acc

-- | Classify a line, returning any NCT findings.
classifyLine :: Line -> [NctFinding]
classifyLine ln = case lineInstr ln of
  Nothing -> []
  Just instr -> case classifyInstr instr of
    Nothing -> []
    Just reason -> [NctFinding (lineNum ln) instr reason]

-- | Classify an instruction for NCT concerns.
classifyInstr :: Instr -> Maybe NctReason
classifyInstr instr = case instr of
  -- Conditional branches
  BCond _ _   -> Just CondBranch
  Cbz _ _     -> Just CondBranch
  Cbnz _ _    -> Just CondBranch
  Tbz _ _ _   -> Just CondBranch
  Tbnz _ _ _  -> Just CondBranch

  -- Indirect branches
  Br _        -> Just IndirectBranch
  Blr _       -> Just IndirectBranch

  -- Division (not DIT per ARM docs)
  Udiv _ _ _  -> Just Div
  Sdiv _ _ _  -> Just Div

  -- Load/store with register index
  Ldr _ addr   -> checkRegIndexAddr addr
  Ldrb _ addr  -> checkRegIndexAddr addr
  Ldrh _ addr  -> checkRegIndexAddr addr
  Ldrsb _ addr -> checkRegIndexAddr addr
  Ldrsh _ addr -> checkRegIndexAddr addr
  Ldrsw _ addr -> checkRegIndexAddr addr
  Ldur _ addr  -> checkRegIndexAddr addr
  Str _ addr   -> checkRegIndexAddr addr
  Strb _ addr  -> checkRegIndexAddr addr
  Strh _ addr  -> checkRegIndexAddr addr
  Stur _ addr  -> checkRegIndexAddr addr
  Ldp _ _ addr -> checkRegIndexAddr addr
  Stp _ _ addr -> checkRegIndexAddr addr

  -- Acquire/release loads
  Ldar _ addr   -> checkRegIndexAddr addr
  Ldarb _ addr  -> checkRegIndexAddr addr
  Ldarh _ addr  -> checkRegIndexAddr addr
  Stlr _ addr   -> checkRegIndexAddr addr
  Stlrb _ addr  -> checkRegIndexAddr addr
  Stlrh _ addr  -> checkRegIndexAddr addr

  -- Exclusive loads/stores
  Ldxr _ addr    -> checkRegIndexAddr addr
  Ldxrb _ addr   -> checkRegIndexAddr addr
  Ldxrh _ addr   -> checkRegIndexAddr addr
  Stxr _ _ addr  -> checkRegIndexAddr addr
  Stxrb _ _ addr -> checkRegIndexAddr addr
  Stxrh _ _ addr -> checkRegIndexAddr addr

  -- Acquire-exclusive loads and release-exclusive stores
  Ldaxr _ addr    -> checkRegIndexAddr addr
  Ldaxrb _ addr   -> checkRegIndexAddr addr
  Ldaxrh _ addr   -> checkRegIndexAddr addr
  Stlxr _ _ addr  -> checkRegIndexAddr addr
  Stlxrb _ _ addr -> checkRegIndexAddr addr
  Stlxrh _ _ addr -> checkRegIndexAddr addr

  _ -> Nothing

-- | Check if address mode uses register indexing.
checkRegIndexAddr :: AddrMode -> Maybe NctReason
checkRegIndexAddr addr = case addr of
  BaseReg _ _       -> Just RegIndexAddr
  BaseRegShift _ _ _ -> Just RegIndexAddr
  BaseRegExtend _ _ _ -> Just RegIndexAddr
  _ -> Nothing

-- | Line number to Line map for efficient lookup.
type LineMap = IntMap Line

-- | Build a line map from parsed lines for O(1) lookup.
buildLineMap :: [Line] -> LineMap
buildLineMap lns = IntMap.fromList [(lineNum l, l) | l <- lns]

-- | Check if a finding is a GHC runtime pattern.
--
-- Recognizes:
--
-- * Heap checks: @cmp <reg>, x28@ followed by conditional branch
--   (x28 is GHC's heap limit register)
--
-- * Nursery checks: @cmp <reg>, [x19, #offset]@ followed by conditional
--   branch (x19 is BaseReg, offset 856 is typical nursery limit)
--
-- * Tag checks: @tst <reg>, #0x7@ followed by conditional branch
--   (pointer tagging for evaluation state)
--
-- * CAF checks: @cbz x0@ after @bl _newCAF@ (checking CAF init result)
--
-- * Closure entry: @ldr/ldur <reg>, [...]@ followed by @blr <reg>@
--   (entering closure via info pointer)
--
-- * Typeclass dictionary calls: @ldr <reg>, [<base>, #offset]@ followed
--   by @blr <reg>@ (calling through dictionary)
--
-- * RTS calls: @adrp <reg>, _stg_*@ (GHC runtime system symbols)
--   followed eventually by @blr <reg>@
isGhcRuntimeFinding :: LineMap -> NctFinding -> Bool
isGhcRuntimeFinding lineMap f = case nctReason f of
  CondBranch     -> isHeapCheck || isNurseryCheck || isTagCheck
                 || isCafCheck || isArityCheck
  IndirectBranch -> isClosureEntry || isDictCall || isRtsCall
  RegIndexAddr   -> isClosureTableLookup
  _              -> False
  where
    -- Check if conditional branch is a heap check (prev: cmp <r>, x28)
    isHeapCheck :: Bool
    isHeapCheck = case prevInstr of
      Just (Cmp _ (OpReg X28)) -> True
      _                        -> False

    -- Check if conditional branch is a nursery check
    -- (prev: cmp <r>, <r'> where one was loaded from BaseReg x19)
    isNurseryCheck :: Bool
    isNurseryCheck = case prevInstr of
      Just (Cmp _ (OpReg _)) ->
        -- Look for recent ldr from [x19, #offset] (BaseReg)
        any isBaseRegLoad recentInstrs5
      _ -> False

    isBaseRegLoad :: Instr -> Bool
    isBaseRegLoad instr = case instr of
      Ldr _ (BaseImm X19 _) -> True
      Ldur _ (BaseImm X19 _) -> True
      _ -> False

    -- Check if conditional branch is a tag check
    -- Pattern 1: tst <r>, #7 followed by branch (LLVM)
    -- Pattern 2: and <r>, <r2>, #7; cmp <r>, #N followed by branch (LLVM)
    -- Pattern 3: and <r>, <r2>, #7; cbnz/cbz <r> (NCG)
    -- Pattern 4: and <r>, <r2>, #7; movz <r3>, #N; cmp <r>, <r3> (NCG)
    isTagCheck :: Bool
    isTagCheck = case prevInstr of
      Just (Tst _ (OpImm 7)) -> True
      Just (Cmp _ (OpImm _)) -> any isTagMask recentInstrs5
      Just (Cmp r1 (OpReg r2)) ->
        -- NCG: cmp rA, rB where one was set by and #7
        any (isTagMaskFor r1) recentInstrs5
        || any (isTagMaskFor r2) recentInstrs5
      _ -> case nctInstr f of
        -- NCG: cbnz/cbz on register set by and #7
        Cbnz reg _ -> any (isTagMaskFor reg) recentInstrs5
        Cbz reg _  -> any (isTagMaskFor reg) recentInstrs5
        _          -> False

    isTagMask :: Instr -> Bool
    isTagMask instr = case instr of
      And _ _ (OpImm 7) -> True
      _                 -> False

    isTagMaskFor :: Reg -> Instr -> Bool
    isTagMaskFor reg instr = case instr of
      And r _ (OpImm 7) -> r == reg
      _                 -> False

    -- Check if conditional branch is an arity/closure-type check
    -- Pattern 1: ldur <r>, [<r2>, #-N]; cmp <r>, #M (LLVM)
    -- Pattern 2: ldr <r>, [<r2>, #-N]; cmp <r>, <r3> (NCG)
    -- Info tables are at negative offsets from info pointer
    isArityCheck :: Bool
    isArityCheck = case prevInstr of
      Just (Cmp _ (OpImm _)) -> any isInfoTableLoad recentInstrs5
      Just (Cmp r1 (OpReg r2)) ->
        -- NCG: cmp rA, rB where one was loaded from info table
        any (isInfoTableLoadFor r1) recentInstrs5
        || any (isInfoTableLoadFor r2) recentInstrs5
      _ -> False

    isInfoTableLoad :: Instr -> Bool
    isInfoTableLoad instr = case instr of
      -- Negative offset indicates info table field access
      Ldur _ (BaseImm _ off) -> off < 0
      Ldr _ (BaseImm _ off)  -> off < 0  -- NCG uses ldr, not ldur
      _                      -> False

    isInfoTableLoadFor :: Reg -> Instr -> Bool
    isInfoTableLoadFor reg instr = case instr of
      -- Use samePhysicalReg since ldr w10 and cmp x10 are same register
      Ldur r (BaseImm _ off) -> samePhysicalReg r reg && off < 0
      Ldr r (BaseImm _ off)  -> samePhysicalReg r reg && off < 0
      _                      -> False

    -- Check if cbz/cbnz is a CAF check (recent: bl _newCAF or similar)
    -- LLVM: cbz x0 after bl _newCAF
    -- NCG: mov xN, x0; cbz xN after bl _newCAF
    isCafCheck :: Bool
    isCafCheck = case nctInstr f of
      Cbz X0 _  -> any isCafCall recentInstrs5
      Cbnz X0 _ -> any isCafCall recentInstrs5
      Cbz reg _ -> any isCafCall recentInstrs5
                   && any (isCafResultMove reg) recentInstrs5
      Cbnz reg _ -> any isCafCall recentInstrs5
                    && any (isCafResultMove reg) recentInstrs5
      _ -> False

    isCafCall :: Instr -> Bool
    isCafCall instr = case instr of
      Bl label -> "_newCAF" `isSuffixOf` label
      _ -> False

    -- NCG moves x0 to another register before testing
    isCafResultMove :: Reg -> Instr -> Bool
    isCafResultMove reg instr = case instr of
      Mov r (OpReg X0) -> r == reg
      _ -> False

    -- Check if blr/br is closure entry (ldr/ldur to same reg in BB)
    -- LLVM uses blr, NCG uses br
    isClosureEntry :: Bool
    isClosureEntry = case nctInstr f of
      Blr reg -> any (isRegLoad reg) bbInstrs
      Br reg  -> any (isRegLoad reg) bbInstrs
      _ -> False

    -- Check if blr/br is a dictionary/vtable call
    -- (ldr from [base, #offset] pattern - calling through object field)
    isDictCall :: Bool
    isDictCall = case nctInstr f of
      Blr reg -> any (isDictLoad reg) bbInstrs
      Br reg  -> any (isDictLoad reg) bbInstrs
      _ -> False

    isRegLoad :: Reg -> Instr -> Bool
    isRegLoad reg instr = case instr of
      Ldr r (BaseImm _ _)   -> r == reg
      Ldr r (PreIndex _ _)  -> r == reg  -- [xN, #imm]!
      Ldr r (PostIndex _ _) -> r == reg  -- [xN], #imm
      Ldur r (BaseImm _ _)  -> r == reg
      Ldp r1 r2 (BaseImm _ _) -> r1 == reg || r2 == reg
      _ -> False

    isDictLoad :: Reg -> Instr -> Bool
    isDictLoad reg instr = case instr of
      -- ldr reg, [base, #offset] where offset > 0 (field access)
      Ldr r (BaseImm _ off)   -> r == reg && off > 0
      Ldr r (PreIndex _ off)  -> r == reg && off > 0
      Ldr r (PostIndex _ off) -> r == reg && off > 0
      _ -> False

    -- Check if blr/br is calling a GHC RTS function
    -- Scan backwards within basic block for adrp <reg>, _stg_* pattern
    -- Also check for return continuation via STG stack (x20) or BaseReg (x19)
    isRtsCall :: Bool
    isRtsCall = case nctInstr f of
      Blr reg -> any (isRtsSymbolLoad reg) bbInstrs
                 || any (isStgStackLoad reg) bbInstrs
      Br reg  -> any (isRtsSymbolLoad reg) bbInstrs
                 || any (isStgStackLoad reg) bbInstrs
      _ -> False

    isRtsSymbolLoad :: Reg -> Instr -> Bool
    isRtsSymbolLoad reg instr = case instr of
      -- adrp to _stg_* symbol (GHC RTS)
      Adrp r label -> r == reg && "_stg_" `isInfixOf` label
      _ -> False

    -- Check if register was loaded from STG stack (x20) or BaseReg (x19)
    -- These are return continuations / RTS dispatch
    isStgStackLoad :: Reg -> Instr -> Bool
    isStgStackLoad reg instr = case instr of
      Ldr r (BaseImm X20 _)   -> r == reg  -- STG stack return
      Ldr r (BaseImm X19 _)   -> r == reg  -- BaseReg dispatch
      Ldur r (BaseImm X20 _)  -> r == reg
      Ldur r (BaseImm X19 _)  -> r == reg
      _ -> False

    -- Check if register-indexed access is a GHC closure table lookup
    -- Pattern: adrp <base>, *_closure_tbl*; ldr <base>, [...]; ldr [base, idx]
    -- Used for boxing Bool, Maybe constructors, etc.
    isClosureTableLookup :: Bool
    isClosureTableLookup = case getBaseReg (nctInstr f) of
      Nothing  -> False
      Just reg -> any (isClosureTableLoad reg) bbInstrs

    -- Extract base register from a reg-indexed load/store
    getBaseReg :: Instr -> Maybe Reg
    getBaseReg instr = case instr of
      Ldr _ addr  -> baseOfRegIndex addr
      Ldrb _ addr -> baseOfRegIndex addr
      Ldrh _ addr -> baseOfRegIndex addr
      Str _ addr  -> baseOfRegIndex addr
      Strb _ addr -> baseOfRegIndex addr
      Strh _ addr -> baseOfRegIndex addr
      _ -> Nothing

    baseOfRegIndex :: AddrMode -> Maybe Reg
    baseOfRegIndex addr = case addr of
      BaseReg base _       -> Just base
      BaseRegShift base _ _ -> Just base
      BaseRegExtend base _ _ -> Just base
      _ -> Nothing

    -- Check if instruction loads closure table address into register
    isClosureTableLoad :: Reg -> Instr -> Bool
    isClosureTableLoad reg instr = case instr of
      Adrp r label -> samePhysicalReg r reg && "_closure_tbl" `isInfixOf` label
      _ -> False

    -- Get instruction from preceding line
    prevInstr :: Maybe Instr
    prevInstr = do
      prevLine <- IntMap.lookup (nctLine f - 1) lineMap
      lineInstr prevLine

    -- Get up to 5 recent instructions before finding
    recentInstrs5 :: [Instr]
    recentInstrs5 = recentInstrs 5

    recentInstrs :: Int -> [Instr]
    recentInstrs n =
      [ instr
      | offset <- [1..n]
      , Just ln <- [IntMap.lookup (nctLine f - offset) lineMap]
      , Just instr <- [lineInstr ln]
      ]

    -- Get all instructions in current basic block before finding
    -- Scans backwards until hitting a real BB label (LBB*)
    -- Ignores linker hints (Lloh*, ltmp*) which aren't BB boundaries
    bbInstrs :: [Instr]
    bbInstrs = go (nctLine f - 1)
      where
        go lineNum
          | lineNum <= 0 = []
          | otherwise = case IntMap.lookup lineNum lineMap of
              Nothing -> []
              Just ln -> case lineLabel ln of
                Just lbl | isBBLabel lbl -> []  -- Hit real BB, stop
                _ -> case lineInstr ln of
                  Just instr -> instr : go (lineNum - 1)
                  Nothing    -> go (lineNum - 1)  -- Skip non-instruction lines

    -- Real BB labels start with "LBB", linker hints are Lloh*, ltmp*, etc.
    isBBLabel :: Text -> Bool
    isBBLabel lbl = "LBB" `isPrefixOf` lbl

-- | Filter out GHC runtime patterns from NCT findings.
filterGhcRuntime :: [Line] -> Map Text [NctFinding] -> Map Text [NctFinding]
filterGhcRuntime lns findings = Map.mapMaybe filterFindings findings
  where
    lineMap = buildLineMap lns

    filterFindings :: [NctFinding] -> Maybe [NctFinding]
    filterFindings fs =
      let fs' = filter (not . isGhcRuntimeFinding lineMap) fs
      in  if null fs' then Nothing else Just fs'

-- | Check if two registers refer to the same physical register.
-- W and X variants of the same number are the same physical register.
samePhysicalReg :: Reg -> Reg -> Bool
samePhysicalReg r1 r2 = r1 == r2 || physNum r1 == physNum r2
  where
    physNum :: Reg -> Maybe Int
    physNum r = case r of
      X0  -> Just 0;  W0  -> Just 0
      X1  -> Just 1;  W1  -> Just 1
      X2  -> Just 2;  W2  -> Just 2
      X3  -> Just 3;  W3  -> Just 3
      X4  -> Just 4;  W4  -> Just 4
      X5  -> Just 5;  W5  -> Just 5
      X6  -> Just 6;  W6  -> Just 6
      X7  -> Just 7;  W7  -> Just 7
      X8  -> Just 8;  W8  -> Just 8
      X9  -> Just 9;  W9  -> Just 9
      X10 -> Just 10; W10 -> Just 10
      X11 -> Just 11; W11 -> Just 11
      X12 -> Just 12; W12 -> Just 12
      X13 -> Just 13; W13 -> Just 13
      X14 -> Just 14; W14 -> Just 14
      X15 -> Just 15; W15 -> Just 15
      X16 -> Just 16; W16 -> Just 16
      X17 -> Just 17; W17 -> Just 17
      X18 -> Just 18; W18 -> Just 18
      X19 -> Just 19; W19 -> Just 19
      X20 -> Just 20; W20 -> Just 20
      X21 -> Just 21; W21 -> Just 21
      X22 -> Just 22; W22 -> Just 22
      X23 -> Just 23; W23 -> Just 23
      X24 -> Just 24; W24 -> Just 24
      X25 -> Just 25; W25 -> Just 25
      X26 -> Just 26; W26 -> Just 26
      X27 -> Just 27; W27 -> Just 27
      X28 -> Just 28; W28 -> Just 28
      X29 -> Just 29; W29 -> Just 29
      X30 -> Just 30; W30 -> Just 30
      _   -> Nothing  -- SP, XZR, WZR, SIMD regs don't match