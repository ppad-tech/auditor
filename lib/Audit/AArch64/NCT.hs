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
    -- * Filtering
  , filterGhcRuntime
  ) where

import Audit.AArch64.CFG (isFunctionLabel)
import Audit.AArch64.Types
import Control.DeepSeq (NFData)
import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IntMap
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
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
scanNct = finalize . foldl step (unknownSym, Map.empty)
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

-- | Filter out GHC runtime patterns from NCT findings.
--
-- Recognizes and removes:
--
-- * Heap checks: @cmp <reg>, x28@ followed by conditional branch
--   (x28 is GHC's heap limit register)
--
-- * Tag checks: @tst <reg>, #0x7@ followed by conditional branch
--   (pointer tagging for evaluation state)
--
-- * Closure entry: @ldr x8, [<reg>]@ followed by @blr x8@
--   (entering closure via info pointer)
filterGhcRuntime :: [Line] -> Map Text [NctFinding] -> Map Text [NctFinding]
filterGhcRuntime lns findings = Map.mapMaybe filterFindings findings
  where
    -- Build line number -> Line map for O(1) lookup
    lineMap :: IntMap Line
    lineMap = IntMap.fromList [(lineNum l, l) | l <- lns]

    filterFindings :: [NctFinding] -> Maybe [NctFinding]
    filterFindings fs =
      let fs' = filter (not . isGhcRuntime) fs
      in  if null fs' then Nothing else Just fs'

    isGhcRuntime :: NctFinding -> Bool
    isGhcRuntime f = case nctReason f of
      CondBranch     -> isHeapCheck f || isTagCheck f
      IndirectBranch -> isClosureEntry f
      _              -> False

    -- Check if conditional branch is a heap check (prev: cmp <r>, x28)
    isHeapCheck :: NctFinding -> Bool
    isHeapCheck f = case prevInstr f of
      Just (Cmp _ (OpReg X28)) -> True
      _                        -> False

    -- Check if conditional branch is a tag check (prev: tst <r>, #7)
    isTagCheck :: NctFinding -> Bool
    isTagCheck f = case prevInstr f of
      Just (Tst _ (OpImm 7)) -> True
      _                      -> False

    -- Check if blr x8 is closure entry (recent: ldr/ldur x8, [...])
    -- Look back up to 3 instructions to account for intervening loads
    isClosureEntry :: NctFinding -> Bool
    isClosureEntry f = case nctInstr f of
      Blr X8 -> any isX8Load (recentInstrs 3 f)
      _      -> False

    isX8Load :: Instr -> Bool
    isX8Load instr = case instr of
      Ldr X8 _  -> True
      Ldur X8 _ -> True
      _         -> False

    -- Get instruction from preceding line
    prevInstr :: NctFinding -> Maybe Instr
    prevInstr f = do
      prevLine <- IntMap.lookup (nctLine f - 1) lineMap
      lineInstr prevLine

    -- Get up to n recent instructions before finding
    recentInstrs :: Int -> NctFinding -> [Instr]
    recentInstrs n f =
      [ instr
      | offset <- [1..n]
      , Just ln <- [IntMap.lookup (nctLine f - offset) lineMap]
      , Just instr <- [lineInstr ln]
      ]
