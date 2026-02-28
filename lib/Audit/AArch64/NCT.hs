{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64.NCT
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Static non-constant-time instruction scanner for AArch64
-- assembly. Flags instructions that typically introduce
-- timing variability.

module Audit.AArch64.NCT (
    -- * Scanner
    scanNct
    -- * Runtime-aware filtering
  , buildLineMap
  , filterRuntimePatterns
  ) where

import Audit.AArch64.CFG (isFunctionLabel)
import Audit.AArch64.Runtime (RuntimeConfig(..))
import Audit.AArch64.Types
import qualified Data.IntMap.Strict as IntMap
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Text (Text)

-- | Scan parsed lines for non-constant-time instructions.
-- Returns findings grouped by function symbol.
scanNct :: RuntimeConfig -> [Line]
        -> Map Text [NctFinding]
scanNct rt = finalize . foldl' step (unknownSym, Map.empty)
  where
    unknownSym = "<unknown>"

    step (curSym, acc) ln =
      let sym' = case lineLabel ln of
            Just lbl | isFunctionLabel rt lbl -> lbl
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
    Just reason ->
      [NctFinding (lineNum ln) instr reason]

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

  -- Acquire-exclusive and release-exclusive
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
  BaseReg _ _        -> Just RegIndexAddr
  BaseRegShift _ _ _ -> Just RegIndexAddr
  BaseRegExtend _ _ _ -> Just RegIndexAddr
  _ -> Nothing

-- | Build a line map from parsed lines for O(1) lookup.
buildLineMap :: [Line] -> LineMap
buildLineMap lns =
  IntMap.fromList [(lineNum l, l) | l <- lns]

-- | Filter out runtime-specific patterns from NCT findings.
filterRuntimePatterns
  :: RuntimeConfig -> [Line]
  -> Map Text [NctFinding] -> Map Text [NctFinding]
filterRuntimePatterns rt lns findings =
  Map.mapMaybe filterFindings findings
  where
    lineMap = buildLineMap lns
    filterFn = rtFilterNct rt

    filterFindings :: [NctFinding] -> Maybe [NctFinding]
    filterFindings fs =
      let fs' = filter (not . filterFn lineMap) fs
      in  if null fs' then Nothing else Just fs'
