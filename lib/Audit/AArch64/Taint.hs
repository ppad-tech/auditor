{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64.Taint
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Taint analysis for AArch64 registers.
--
-- Implements forward dataflow analysis to track register "publicness".
-- Public registers are those derived from known-safe sources (stack
-- pointers, heap pointers, constants). Registers with unknown or
-- secret-derived values are flagged when used in memory addressing.

module Audit.AArch64.Taint (
    TaintState
  , initTaintState
  , analyzeLine
  , analyzeBlock
  , getTaint
  , setTaint
  , publicRoots
  , joinTaintState
  , runDataflow
    -- * Function summaries
  , FuncSummary(..)
  , initSummary
  , joinSummary
  , applySummary
  , runFunctionDataflow
  , runFunctionBlocks
  , runInterProc
  ) where

import Audit.AArch64.CFG
import Audit.AArch64.Types
import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IM
import Data.IntSet (IntSet)
import qualified Data.IntSet as IS
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)

-- | Taint state: maps registers to their publicness.
type TaintState = Map Reg Taint

-- | GHC 9.10.3 AArch64 public root registers.
--
-- These are known to be public (derived from stack/heap pointers or
-- constants):
--
-- - SP: hardware stack pointer
-- - X29/FP: frame pointer
-- - X19: GHC Base register
-- - X20: GHC Sp (STG stack pointer)
-- - X21: GHC Hp (heap pointer)
-- - X28: GHC SpLim (stack limit)
-- - X18: TLS/platform register (Darwin)
-- - XZR/WZR: zero registers
publicRoots :: [Reg]
publicRoots =
  [ SP, X29  -- Hardware stack/frame pointers
  , X19      -- GHC BaseReg (capabilities/TSO pointer)
  , X20      -- GHC Sp (STG stack pointer)
  , X21      -- GHC Hp (heap pointer)
  , X22      -- GHC HpLim (heap limit)
  , X28      -- GHC SpLim (stack limit)
  , X18      -- TLS (Darwin platform register)
  , XZR, WZR -- Zero registers
  ]

-- | Initial taint state with public roots marked.
initTaintState :: TaintState
initTaintState = Map.fromList [(r, Public) | r <- publicRoots]

-- | Get the taint of a register.
getTaint :: Reg -> TaintState -> Taint
getTaint r st = Map.findWithDefault Unknown r st

-- | Analyze a single line, updating taint state.
analyzeLine :: Line -> TaintState -> TaintState
analyzeLine l st = case lineInstr l of
  Nothing    -> st
  Just instr -> transfer instr st

-- | Analyze a basic block, threading taint state through.
analyzeBlock :: [Line] -> TaintState -> TaintState
analyzeBlock lns st = foldl (flip analyzeLine) st lns

-- | Transfer function for taint analysis.
--
-- For each instruction, determine how it affects register taints.
transfer :: Instr -> TaintState -> TaintState
transfer instr st = case instr of
  -- Move: destination gets source taint
  Mov dst op -> setTaint dst (operandTaint op st) st
  Movz dst _ _ -> setTaint dst Public st  -- Immediate is public
  Movk _ _ _ -> st  -- Keeps existing value, modifies bits
  Movn dst _ _ -> setTaint dst Public st  -- Immediate is public

  -- Arithmetic: result is join of operand taints
  Add dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Sub dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Adds dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Subs dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Adc dst r1 r2 -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Adcs dst r1 r2 -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Sbc dst r1 r2 -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Neg dst op -> setTaint dst (operandTaint op st) st
  Negs dst op -> setTaint dst (operandTaint op st) st
  Mul dst r1 r2 -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Mneg dst r1 r2 -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Madd dst r1 r2 r3 -> setTaint dst (join3 (getTaint r1 st) (getTaint r2 st)
                                           (getTaint r3 st)) st
  Msub dst r1 r2 r3 -> setTaint dst (join3 (getTaint r1 st) (getTaint r2 st)
                                           (getTaint r3 st)) st
  Umulh dst r1 r2 -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Smulh dst r1 r2 -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Udiv dst r1 r2 -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Sdiv dst r1 r2 -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st

  -- Logical: result is join of operand taints
  And dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Orr dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Eor dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Bic dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Mvn dst op -> setTaint dst (operandTaint op st) st
  Tst _ _ -> st  -- No destination

  -- Shifts: result is join of operand taints
  Lsl dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Lsr dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Asr dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st
  Ror dst r1 op -> setTaint dst (join2 (getTaint r1 st) (operandTaint op st)) st

  -- Bit manipulation
  Ubfx dst r1 _ _ -> setTaint dst (getTaint r1 st) st
  Sbfx dst r1 _ _ -> setTaint dst (getTaint r1 st) st
  Bfi dst r1 _ _ -> setTaint dst (join2 (getTaint dst st) (getTaint r1 st)) st
  Extr dst r1 r2 _ -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st

  -- Address generation: result is public (constant pool / PC-relative)
  Adr dst _ -> setTaint dst Public st
  Adrp dst _ -> setTaint dst Public st

  -- Loads: destination becomes Unknown (memory content is unknown)
  -- Exception: public roots stay public (GHC spills/restores them)
  Ldr dst _ -> setTaintLoad dst st
  Ldrb dst _ -> setTaintLoad dst st
  Ldrh dst _ -> setTaintLoad dst st
  Ldrsb dst _ -> setTaintLoad dst st
  Ldrsh dst _ -> setTaintLoad dst st
  Ldrsw dst _ -> setTaintLoad dst st
  Ldur dst _ -> setTaintLoad dst st
  Ldp dst1 dst2 _ -> setTaintLoad dst1 (setTaintLoad dst2 st)

  -- Stores: no destination register change
  Str _ _ -> st
  Strb _ _ -> st
  Strh _ _ -> st
  Stur _ _ -> st
  Stp _ _ _ -> st

  -- Conditionals: conservative join
  Cmp _ _ -> st
  Cmn _ _ -> st
  Csel dst r1 r2 _ -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Csinc dst r1 r2 _ -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Csinv dst r1 r2 _ -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Csneg dst r1 r2 _ -> setTaint dst (join2 (getTaint r1 st) (getTaint r2 st)) st
  Cset dst _ -> setTaint dst Public st  -- Condition flag derived
  Cinc dst r1 _ -> setTaint dst (getTaint r1 st) st

  -- Branches: no register change
  B _ -> st
  BCond _ _ -> st
  Bl _ -> invalidateCallerSaved st  -- Call may clobber
  Blr _ -> invalidateCallerSaved st
  Br _ -> st
  Ret _ -> st
  Cbz _ _ -> st
  Cbnz _ _ -> st
  Tbz _ _ _ -> st
  Tbnz _ _ _ -> st

  -- System
  Nop -> st
  Svc _ -> invalidateCallerSaved st

  -- Unknown instruction: conservative
  Other _ _ -> st

-- | Set taint for a register.
setTaint :: Reg -> Taint -> TaintState -> TaintState
setTaint = Map.insert

-- | Set taint for a loaded value, preserving public roots.
-- Public roots (SP, X19-X21, X28, etc.) stay public even when loaded
-- since GHC spills/restores them from the hardware stack.
setTaintLoad :: Reg -> TaintState -> TaintState
setTaintLoad dst st
  | isPublicRoot dst = setTaint dst Public st
  | otherwise        = setTaint dst Unknown st
  where
    isPublicRoot r = r `elem` publicRoots

-- | Get taint of an operand.
operandTaint :: Operand -> TaintState -> Taint
operandTaint op st = case op of
  OpReg r          -> getTaint r st
  OpImm _          -> Public
  OpShiftedReg r _ -> getTaint r st
  OpExtendedReg r _ -> getTaint r st
  OpLabel _        -> Public
  OpAddr addr      -> addrBaseTaint addr st

-- | Get taint of address base register.
addrBaseTaint :: AddrMode -> TaintState -> Taint
addrBaseTaint addr st = case addr of
  BaseImm r _         -> getTaint r st
  BaseReg r _         -> getTaint r st
  BaseRegShift r _ _  -> getTaint r st
  BaseRegExtend r _ _ -> getTaint r st
  BaseSymbol r _      -> getTaint r st
  PreIndex r _        -> getTaint r st
  PostIndex r _       -> getTaint r st
  Literal _           -> Public

-- | Join two taints.
join2 :: Taint -> Taint -> Taint
join2 = joinTaint

-- | Join three taints.
join3 :: Taint -> Taint -> Taint -> Taint
join3 a b c = joinTaint a (joinTaint b c)

-- | Invalidate caller-saved registers after a call.
-- Per AArch64 ABI, x0-x17 are caller-saved.
invalidateCallerSaved :: TaintState -> TaintState
invalidateCallerSaved st = foldr (\r -> Map.insert r Unknown) st callerSaved
  where
    callerSaved =
      [ X0, X1, X2, X3, X4, X5, X6, X7
      , X8, X9, X10, X11, X12, X13, X14, X15
      , X16, X17
      ]

-- | Join two taint states (element-wise join).
-- For registers in both, take the join. For registers in only one, keep.
joinTaintState :: TaintState -> TaintState -> TaintState
joinTaintState = Map.unionWith joinTaint

-- | Run forward dataflow analysis over a CFG.
-- Returns the IN taint state for each block (indexed by block number).
runDataflow :: CFG -> IntMap TaintState
runDataflow cfg
  | null (cfgBlocks cfg) = IM.empty
  | otherwise = go initWorklist initIn initOut
  where
    blocks = cfgBlocks cfg
    nBlocks = length blocks

    -- Initial states: all blocks start with public roots (GHC invariant)
    initIn = IM.fromList [(i, initTaintState) | i <- [0..nBlocks-1]]
    initOut = IM.empty
    initWorklist = IS.fromList [0..nBlocks-1]

    go :: IntSet -> IntMap TaintState -> IntMap TaintState -> IntMap TaintState
    go worklist inStates outStates
      | IS.null worklist = inStates
      | otherwise =
          let (idx, worklist') = IS.deleteFindMin worklist
              bb = blocks !! idx
              inState = IM.findWithDefault initTaintState idx inStates
              outState = analyzeBlock (bbLines bb) inState
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState outStates
              succs = blockSuccessors cfg idx
              (worklist'', inStates') = if changed
                then propagateToSuccs succs outState worklist' inStates
                else (worklist', inStates)
          in  go worklist'' inStates' outStates'

    propagateToSuccs :: [Int] -> TaintState -> IntSet -> IntMap TaintState
                     -> (IntSet, IntMap TaintState)
    propagateToSuccs [] _ wl ins = (wl, ins)
    propagateToSuccs (s:ss) out wl ins =
      let oldIn = IM.findWithDefault Map.empty s ins
          newIn = joinTaintState oldIn out
          changed = oldIn /= newIn
          ins' = IM.insert s newIn ins
          wl' = if changed then IS.insert s wl else wl
      in  propagateToSuccs ss out wl' ins'

-- ---------------------------------------------------------------------
-- Function summaries for inter-procedural analysis

-- | Function summary: taint state of caller-saved registers at return.
-- This captures what a function leaves in registers when it returns.
newtype FuncSummary = FuncSummary { summaryState :: TaintState }
  deriving (Eq, Show)

-- | Initial conservative summary: all caller-saved are Unknown.
initSummary :: FuncSummary
initSummary = FuncSummary $ Map.fromList
  [ (r, Unknown) | r <- callerSavedRegs ]

-- | Caller-saved registers per AArch64 ABI.
callerSavedRegs :: [Reg]
callerSavedRegs =
  [ X0, X1, X2, X3, X4, X5, X6, X7
  , X8, X9, X10, X11, X12, X13, X14, X15
  , X16, X17
  ]

-- | Join two summaries (element-wise join of taint states).
joinSummary :: FuncSummary -> FuncSummary -> FuncSummary
joinSummary (FuncSummary a) (FuncSummary b) =
  FuncSummary (joinTaintState a b)

-- | Apply a function summary at a call site.
-- Replaces caller-saved register taints with the summary's values.
applySummary :: FuncSummary -> TaintState -> TaintState
applySummary (FuncSummary summ) st =
  foldr applyReg st callerSavedRegs
  where
    applyReg r s = Map.insert r (Map.findWithDefault Unknown r summ) s

-- | Run dataflow analysis for a single function (subset of blocks).
-- Returns the OUT state at return points (joined).
runFunctionDataflow :: CFG -> [Int] -> Map Text FuncSummary -> TaintState
runFunctionDataflow cfg blockIndices summaries =
  let blocks = cfgBlocks cfg
      -- Run dataflow on just these blocks
      inStates = runFunctionBlocks cfg blockIndices summaries
      -- Collect OUT states at return instructions
      returnOuts = [ analyzeBlockWithSummaries bb inState summaries
                   | i <- blockIndices
                   , let bb = blocks !! i
                         inState = IM.findWithDefault initTaintState i inStates
                   , endsWithRet bb
                   ]
  in  case returnOuts of
        []     -> initTaintState  -- No return found, use init
        (o:os) -> foldl joinTaintState o os

-- | Check if block ends with a return instruction.
endsWithRet :: BasicBlock -> Bool
endsWithRet bb = case bbLines bb of
  [] -> False
  ls -> case lineInstr (last ls) of
    Just (Ret _) -> True
    _            -> False

-- | Run dataflow on a subset of blocks (one function).
runFunctionBlocks :: CFG -> [Int] -> Map Text FuncSummary
                  -> IntMap TaintState
runFunctionBlocks _ [] _ = IM.empty
runFunctionBlocks cfg (entryIdx:rest) summaries = go initWorklist initIn IM.empty
  where
    blocks = cfgBlocks cfg
    blockSet = IS.fromList (entryIdx:rest)

    initIn = IM.singleton entryIdx initTaintState
    initWorklist = IS.singleton entryIdx

    go wl inStates outStates
      | IS.null wl = inStates
      | otherwise =
          let (idx, wl') = IS.deleteFindMin wl
              bb = blocks !! idx
              inState = IM.findWithDefault initTaintState idx inStates
              outState = analyzeBlockWithSummaries bb inState summaries
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState outStates
              -- Only propagate to successors within this function
              succs = filter (`IS.member` blockSet) (blockSuccessors cfg idx)
              (wl'', inStates') = if changed
                then propagate succs outState wl' inStates
                else (wl', inStates)
          in  go wl'' inStates' outStates'

    propagate [] _ wl ins = (wl, ins)
    propagate (s:ss) out wl ins =
      let oldIn = IM.findWithDefault initTaintState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn then IS.insert s wl else wl
      in  propagate ss out wl' ins'

-- | Analyze a block, applying call summaries at bl instructions.
analyzeBlockWithSummaries :: BasicBlock -> TaintState -> Map Text FuncSummary
                          -> TaintState
analyzeBlockWithSummaries bb st0 summaries = foldl go st0 (bbLines bb)
  where
    go st l = case lineInstr l of
      Nothing -> st
      Just instr -> transferWithSummary instr st summaries

-- | Transfer with summary application for calls.
transferWithSummary :: Instr -> TaintState -> Map Text FuncSummary -> TaintState
transferWithSummary instr st summaries = case instr of
  Bl target ->
    case Map.lookup target summaries of
      Just summ -> applySummary summ st
      Nothing   -> invalidateCallerSaved st
  Blr _ -> invalidateCallerSaved st
  _ -> transfer instr st

-- | Run inter-procedural fixpoint analysis.
-- Returns summaries for all functions.
runInterProc :: CFG -> Map Text FuncSummary
runInterProc cfg = go initSummaries (Set.fromList funcs)
  where
    funcs = functionLabels cfg
    initSummaries = Map.fromList [(f, initSummary) | f <- funcs]

    go summaries worklist
      | Set.null worklist = summaries
      | otherwise =
          let (func, worklist') = Set.deleteFindMin worklist
              blockIdxs = functionBlocks cfg func
              outState = runFunctionDataflow cfg blockIdxs summaries
              newSumm = FuncSummary outState
              oldSumm = Map.findWithDefault initSummary func summaries
              changed = newSumm /= oldSumm
              summaries' = Map.insert func newSumm summaries
              -- If changed, re-analyze callers
              callers = findCallers cfg func
              worklist'' = if changed
                           then foldr Set.insert worklist' callers
                           else worklist'
          in  go summaries' worklist''

-- | Find functions that call the given target.
findCallers :: CFG -> Text -> [Text]
findCallers cfg target =
  [ caller | caller <- functionLabels cfg
           , target `elem` callees caller ]
  where
    callGraph = buildCallGraph cfg
    callees f = Map.findWithDefault [] f callGraph
