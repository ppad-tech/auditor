{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64.Check
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Memory access validation for constant-time properties.
--
-- Checks that all memory accesses use public base registers and
-- constant (or properly masked) offsets.

module Audit.AArch64.Check (
    checkLine
  , checkBlock
  , checkCFG
  , checkCFGInterProc
  , checkCFGWithConfig
  , checkCFGInterProcWithConfig
  , AuditResult(..)
  ) where

import Audit.AArch64.CFG (BasicBlock(..), CFG(..), cfgBlockCount, indexBlock,
                          functionLabels, functionBlocks)
import Audit.AArch64.Taint
import Audit.AArch64.Types
  ( Reg(..), Instr(..), Line(..), AddrMode(..)
  , Taint(..), Provenance(..), RegKind(..)
  , Violation(..), ViolationReason(..)
  , TaintConfig(..)
  )
import Control.DeepSeq (NFData)
import qualified Data.IntMap.Strict as IM
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import GHC.Generics (Generic)

-- | Result of auditing assembly.
data AuditResult = AuditResult
  { arViolations :: ![Violation]
  , arLinesChecked :: !Int
  , arMemoryAccesses :: !Int
  } deriving (Eq, Show, Generic, NFData)

instance Semigroup AuditResult where
  a <> b = AuditResult
    { arViolations = arViolations a ++ arViolations b
    , arLinesChecked = arLinesChecked a + arLinesChecked b
    , arMemoryAccesses = arMemoryAccesses a + arMemoryAccesses b
    }

instance Monoid AuditResult where
  mempty = AuditResult [] 0 0

-- | Check a single line for memory access violations.
checkLine :: Text -> TaintState -> Line -> AuditResult
checkLine sym st l = case lineInstr l of
  Nothing -> AuditResult [] 1 0
  Just instr -> case getMemoryAccess instr of
    Nothing -> AuditResult [] 1 0
    Just addr ->
      let violations = checkAddrMode sym (lineNum l) instr addr st
      in  AuditResult violations 1 1

-- | Check a basic block, threading taint state.
-- Uses strict counters and cons-accumulation for violations.
checkBlock :: Text -> TaintState -> [Line] -> (AuditResult, TaintState)
checkBlock sym st0 lns = go [] 0 0 st0 lns
  where
    go !vs !lc !ma st [] =
      (AuditResult (reverse vs) lc ma, st)
    go !vs !lc !ma st (l:ls) =
      let (vs', ma') = checkLineStrict sym st l
          st' = analyzeLine l st
      in  go (foldl' (flip (:)) vs vs') (lc + 1) (ma + ma') st' ls

-- | Check a single line, returning violations and memory access count.
checkLineStrict :: Text -> TaintState -> Line -> ([Violation], Int)
checkLineStrict sym st l = case lineInstr l of
  Nothing -> ([], 0)
  Just instr -> case getMemoryAccess instr of
    Nothing -> ([], 0)
    Just addr -> (checkAddrMode sym (lineNum l) instr addr st, 1)

-- | Check entire CFG with inter-block dataflow.
-- Runs fixpoint dataflow to propagate taint across blocks.
checkCFG :: Text -> CFG -> AuditResult
checkCFG sym cfg =
  let inStates = runDataflow cfg
      nBlocks = cfgBlockCount cfg
  in  mconcat
        [ fst (checkBlock blockSym inState (bbLines bb))
        | idx <- [0..nBlocks-1]
        , let bb = indexBlock cfg idx
              blockSym = maybe sym id (bbLabel bb)
              inState = IM.findWithDefault initTaintState idx inStates
        ]

-- | Extract memory address from a load/store instruction.
getMemoryAccess :: Instr -> Maybe AddrMode
getMemoryAccess instr = case instr of
  Ldr _ addr   -> Just addr
  Ldrb _ addr  -> Just addr
  Ldrh _ addr  -> Just addr
  Ldrsb _ addr -> Just addr
  Ldrsh _ addr -> Just addr
  Ldrsw _ addr -> Just addr
  Ldur _ addr  -> Just addr
  Str _ addr   -> Just addr
  Strb _ addr  -> Just addr
  Strh _ addr  -> Just addr
  Stur _ addr  -> Just addr
  Ldp _ _ addr -> Just addr
  Stp _ _ addr -> Just addr
  -- Acquire/release loads and stores
  Ldar _ addr   -> Just addr
  Ldarb _ addr  -> Just addr
  Ldarh _ addr  -> Just addr
  Stlr _ addr   -> Just addr
  Stlrb _ addr  -> Just addr
  Stlrh _ addr  -> Just addr
  -- Exclusive loads and stores
  Ldxr _ addr    -> Just addr
  Ldxrb _ addr   -> Just addr
  Ldxrh _ addr   -> Just addr
  Stxr _ _ addr  -> Just addr
  Stxrb _ _ addr -> Just addr
  Stxrh _ _ addr -> Just addr
  -- Acquire-exclusive and release-exclusive
  Ldaxr _ addr    -> Just addr
  Ldaxrb _ addr   -> Just addr
  Ldaxrh _ addr   -> Just addr
  Stlxr _ _ addr  -> Just addr
  Stlxrb _ _ addr -> Just addr
  Stlxrh _ _ addr -> Just addr
  _               -> Nothing

-- | Check an addressing mode for violations.
checkAddrMode :: Text -> Int -> Instr -> AddrMode -> TaintState -> [Violation]
checkAddrMode sym ln instr addr st = case addr of
  BaseImm base _ ->
    checkBase sym ln instr base st

  BaseReg base idx ->
    checkBase sym ln instr base st ++
    checkIndex sym ln instr idx st

  BaseRegShift base idx _ ->
    checkBase sym ln instr base st ++
    checkIndex sym ln instr idx st

  BaseRegExtend base idx _ ->
    checkBase sym ln instr base st ++
    checkIndex sym ln instr idx st

  BaseSymbol base _ ->
    -- Symbol offset is constant (compile-time), only check base
    checkBase sym ln instr base st

  PreIndex base _ ->
    checkBase sym ln instr base st

  PostIndex base _ ->
    checkBase sym ln instr base st

  Literal _ ->
    -- PC-relative literal: public
    []

-- | Check that base register is public.
-- If taint is Unknown, check provenance to see if we can upgrade to Public.
-- Provenance upgrade is only allowed for pointer-kind registers to prevent
-- laundering scalar indices through provenance.
checkBase :: Text -> Int -> Instr -> Reg -> TaintState -> [Violation]
checkBase sym ln instr base st =
  case getTaint base st of
    Public  -> []
    Secret  -> [Violation sym ln instr (SecretBase base)]
    Unknown ->
      -- Only upgrade via provenance if register has pointer kind
      case (getProvenance base st, getKind base st) of
        (ProvPublic, KindPtr) -> []  -- Pointer provenance proves safety
        _                     -> [Violation sym ln instr (UnknownBase base)]

-- | Check that index register is public.
-- If taint is Unknown, check provenance to see if we can upgrade to Public.
-- Index registers should never be upgraded via provenance since they are
-- typically scalars, not pointers.
checkIndex :: Text -> Int -> Instr -> Reg -> TaintState -> [Violation]
checkIndex sym ln instr idx st =
  case getTaint idx st of
    Public  -> []
    Secret  -> [Violation sym ln instr (SecretIndex idx)]
    Unknown -> [Violation sym ln instr (UnknownIndex idx)]
    -- No provenance upgrade for indices - they are scalar values

-- | Check entire CFG with inter-procedural analysis.
-- Computes function summaries via fixpoint, then checks each function.
checkCFGInterProc :: Text -> CFG -> AuditResult
checkCFGInterProc sym cfg =
  let summaries = runInterProc cfg
      funcs = functionLabels cfg
  in  mconcat
        [ checkFunction cfg sym func summaries
        | func <- funcs
        ]
  where
    checkFunction c s func summs =
      let blockIdxs = functionBlocks c func
          inStates = runFunctionBlocks c blockIdxs summs
      in  mconcat
            [ fst (checkBlockWithSummary s summs inState (bbLines bb))
            | idx <- blockIdxs
            , let bb = indexBlock c idx
                  inState = IM.findWithDefault initTaintState idx inStates
            ]

-- | Check a block using summaries for calls.
-- Uses strict counters and cons-accumulation for violations.
checkBlockWithSummary :: Text -> Map.Map Text FuncSummary -> TaintState
                      -> [Line] -> (AuditResult, TaintState)
checkBlockWithSummary sym summaries st0 lns = go [] 0 0 st0 lns
  where
    go !vs !lc !ma st [] =
      (AuditResult (reverse vs) lc ma, st)
    go !vs !lc !ma st (l:ls) =
      let (vs', ma') = checkLineStrict sym st l
          st' = case lineInstr l of
            Nothing -> st
            Just instr -> case instr of
              Bl target -> case Map.lookup target summaries of
                Just summ -> applySummary summ st
                Nothing   -> analyzeLine l st
              _ -> analyzeLine l st
      in  go (foldl' (flip (:)) vs vs') (lc + 1) (ma + ma') st' ls

-- | Check entire CFG with taint config.
checkCFGWithConfig :: TaintConfig -> Text -> CFG -> AuditResult
checkCFGWithConfig tcfg sym cfg =
  let inStates = runDataflowWithConfig tcfg cfg
      nBlocks = cfgBlockCount cfg
  in  mconcat
        [ fst (checkBlock blockSym inState (bbLines bb))
        | idx <- [0..nBlocks-1]
        , let bb = indexBlock cfg idx
              blockSym = fromMaybe sym (bbLabel bb)
              inState = IM.findWithDefault initTaintState idx inStates
        ]

-- | Check entire CFG with inter-procedural analysis and taint config.
checkCFGInterProcWithConfig :: TaintConfig -> Text -> CFG -> AuditResult
checkCFGInterProcWithConfig tcfg sym cfg =
  let summaries = runInterProcWithConfig tcfg cfg
      funcs = functionLabels cfg
  in  mconcat
        [ checkFunctionWithConfig cfg tcfg sym func summaries
        | func <- funcs
        ]
  where
    checkFunctionWithConfig c tc s func summs =
      let blockIdxs = functionBlocks c func
          -- Seed entry state with function policy
          baseEntry = initTaintState
          entryState = case Map.lookup func (tcPolicies tc) of
            Nothing -> baseEntry
            Just policy -> seedArgs policy baseEntry
          inStates = runFunctionBlocksWithEntry c blockIdxs summs entryState
      in  mconcat
            [ fst (checkBlockWithSummary s summs inState (bbLines bb))
            | idx <- blockIdxs
            , let bb = indexBlock c idx
                  inState = IM.findWithDefault entryState idx inStates
            ]
