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
    TaintState(..)
  , initTaintState
  , initTaintStateWith
  , analyzeLine
  , analyzeBlock
  , getTaint
  , setTaint
  , getProvenance
  , getKind
  , publicRoots
  , joinTaintState
  , runDataflow
  , runDataflowWithConfig
  , runDataflowWithConfigAndSummaries
    -- * Function summaries
  , FuncSummary(..)
  , initSummary
  , joinSummary
  , applySummary
  , runFunctionDataflow
  , runFunctionBlocks
  , runInterProc
  , runInterProcWithConfig
  , runFunctionBlocksWithEntry
    -- * Entry taint seeding
  , seedArgs
  ) where

import Audit.AArch64.CFG
  ( BasicBlock(..), CFG(..)
  , blockSuccessors, functionLabels, functionBlocks
  , buildFunctionBlocksMap, buildCallerMap
  , cfgBlockCount, indexBlock
  , isFunctionLabel
  )
import Audit.AArch64.Types
  ( Reg(..), Instr(..), Line(..), Operand(..), AddrMode(..)
  , Taint(..), joinTaint, Provenance(..), joinProvenance
  , RegKind(..), joinKind
  , TaintConfig(..), ArgPolicy(..)
  )
import Data.IntMap.Strict (IntMap)
import qualified Data.IntMap.Strict as IM
import Data.IntSet (IntSet)
import qualified Data.IntSet as IS
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)

-- | Taint state: maps registers to their publicness, plus stack slots.
-- Also tracks provenance for upgrading Unknown to Public when provable,
-- and register kinds (pointer vs scalar) for safe provenance upgrades.
-- Tracks both hardware stack (SP) and STG stack (X20) slots separately.
-- A coarse heap bucket captures taint for non-stack memory accesses.
-- A refined heap slot map tracks [base, #imm] accesses for public pointers.
data TaintState = TaintState
  { tsRegs        :: !(Map Reg Taint)
    -- ^ Register taints
  , tsStack       :: !(IntMap Taint)
    -- ^ Stack slot taints (keyed by SP offset)
  , tsProv        :: !(Map Reg Provenance)
    -- ^ Register provenance
  , tsStackProv   :: !(IntMap Provenance)
    -- ^ Stack slot provenance (keyed by SP offset)
  , tsKind        :: !(Map Reg RegKind)
    -- ^ Register kinds (pointer vs scalar)
  , tsStackKind   :: !(IntMap RegKind)
    -- ^ Stack slot kinds (keyed by SP offset)
  , tsStgStack    :: !(IntMap Taint)
    -- ^ STG stack slot taints (keyed by X20 offset)
  , tsStgStackProv :: !(IntMap Provenance)
    -- ^ STG stack slot provenance (keyed by X20 offset)
  , tsStgStackKind :: !(IntMap RegKind)
    -- ^ STG stack slot kinds (keyed by X20 offset)
  , tsHeapTaint   :: !Taint
    -- ^ Coarse heap taint bucket (joined from all non-stack stores)
  , tsHeapProv    :: !Provenance
    -- ^ Coarse heap provenance bucket
  , tsHeapKind    :: !RegKind
    -- ^ Coarse heap kind bucket
  , tsHeapSlots   :: !(Map (Reg, Int) (Taint, Provenance, RegKind))
    -- ^ Refined heap slots keyed by (base register, offset)
  , tsAssumeStgPublic :: !Bool
    -- ^ Assume untracked STG stack slots are public pointers
  } deriving (Eq, Show)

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

-- | Empty taint state (no known taints).
-- Assumes STG stack slots are public by default.
emptyTaintState :: TaintState
emptyTaintState = emptyTaintStateWith True

-- | Empty taint state with configurable STG assumption.
emptyTaintStateWith :: Bool -> TaintState
emptyTaintStateWith assumeStgPublic = TaintState
  { tsRegs            = Map.empty
  , tsStack           = IM.empty
  , tsProv            = Map.empty
  , tsStackProv       = IM.empty
  , tsKind            = Map.empty
  , tsStackKind       = IM.empty
  , tsStgStack        = IM.empty
  , tsStgStackProv    = IM.empty
  , tsStgStackKind    = IM.empty
  , tsHeapTaint       = Unknown
  , tsHeapProv        = ProvUnknown
  , tsHeapKind        = KindUnknown
  , tsHeapSlots       = Map.empty
  , tsAssumeStgPublic = assumeStgPublic
  }

-- | Initial taint state with public roots marked.
-- Public roots are marked as Ptr kind (they are pointers).
-- Heap bucket starts Unknown (conservative for untracked memory).
-- Assumes STG stack slots are public by default.
initTaintState :: TaintState
initTaintState = initTaintStateWith True

-- | Initial taint state with configurable STG assumption.
initTaintStateWith :: Bool -> TaintState
initTaintStateWith assumeStgPublic = TaintState
  { tsRegs            = Map.fromList [(r, Public) | r <- publicRoots]
  , tsStack           = IM.empty
  , tsProv            = Map.fromList [(r, ProvPublic) | r <- publicRoots]
  , tsStackProv       = IM.empty
  , tsKind            = Map.fromList [(r, KindPtr) | r <- publicRoots]
  , tsStackKind       = IM.empty
  , tsStgStack        = IM.empty
  , tsStgStackProv    = IM.empty
  , tsStgStackKind    = IM.empty
  , tsHeapTaint       = Unknown
  , tsHeapProv        = ProvUnknown
  , tsHeapKind        = KindUnknown
  , tsHeapSlots       = Map.empty
  , tsAssumeStgPublic = assumeStgPublic
  }

-- | Seed argument registers and STG stack slots according to policy.
-- Secret registers are marked Secret with ProvUnknown.
-- Public registers are marked Public with ProvPublic.
-- Secret pointee registers are marked Public/ProvSecretData/KindPtr.
-- If a register/slot appears in multiple lists, secret takes precedence.
seedArgs :: ArgPolicy -> TaintState -> TaintState
seedArgs policy st =
  let -- Apply public first, then secret pointee, then secret (so secret wins)
      st1 = Set.foldr markPublic st (apPublic policy)
      st2 = Set.foldr markSecretPointee st1 (apSecretPointee policy)
      st3 = Set.foldr markSecret st2 (apSecret policy)
      -- Seed STG stack slots
      st4 = Set.foldr markStgPublic st3 (apStgPublic policy)
      st5 = Set.foldr markStgSecret st4 (apStgSecret policy)
  in  st5
  where
    markPublic r s = s
      { tsRegs = Map.insert r Public (tsRegs s)
      , tsProv = Map.insert r ProvPublic (tsProv s)
      }
    markSecretPointee r s = s
      { tsRegs = Map.insert r Public (tsRegs s)
      , tsProv = Map.insert r ProvSecretData (tsProv s)
      , tsKind = Map.insert r KindPtr (tsKind s)
      }
    markSecret r s = s
      { tsRegs = Map.insert r Secret (tsRegs s)
      , tsProv = Map.insert r ProvUnknown (tsProv s)
      }
    markStgPublic off s = s
      { tsStgStack     = IM.insert off Public (tsStgStack s)
      , tsStgStackProv = IM.insert off ProvPublic (tsStgStackProv s)
      , tsStgStackKind = IM.insert off KindScalar (tsStgStackKind s)
      }
    markStgSecret off s = s
      { tsStgStack     = IM.insert off Secret (tsStgStack s)
      , tsStgStackProv = IM.insert off ProvUnknown (tsStgStackProv s)
      , tsStgStackKind = IM.insert off KindScalar (tsStgStackKind s)
      }

-- | Get the taint of a register.
getTaint :: Reg -> TaintState -> Taint
getTaint r st = Map.findWithDefault Unknown r (tsRegs st)

-- | Get the provenance of a register.
getProvenance :: Reg -> TaintState -> Provenance
getProvenance r st = Map.findWithDefault ProvUnknown r (tsProv st)

-- | Get the kind of a register.
getKind :: Reg -> TaintState -> RegKind
getKind r st = Map.findWithDefault KindUnknown r (tsKind st)

-- | Analyze a single line, updating taint state.
analyzeLine :: Line -> TaintState -> TaintState
analyzeLine l st = case lineInstr l of
  Nothing    -> st
  Just instr -> transfer instr st

-- | Analyze a basic block, threading taint state through.
analyzeBlock :: [Line] -> TaintState -> TaintState
analyzeBlock lns st = foldl' (flip analyzeLine) st lns

-- | Transfer function for taint analysis.
--
-- For each instruction, determine how it affects register taints.
-- Also tracks provenance for upgrading Unknown bases.
transfer :: Instr -> TaintState -> TaintState
transfer instr st = case instr of
  -- Move: destination gets source taint, provenance, and kind
  Mov dst op ->
    setTaintProvKind dst (operandTaint op st) (operandProv op st)
                     (operandKind op st) st
  Movz dst _ _ ->
    setTaintProvKind dst Public ProvPublic KindScalar st  -- Immediate is scalar
  Movk _ _ _ -> st  -- Keeps existing value, modifies bits
  Movn dst _ _ ->
    setTaintProvKind dst Public ProvPublic KindScalar st  -- Immediate is scalar

  -- Arithmetic: result is join of operand taints/provenances
  -- Clear stack map if SP is modified (offsets become stale)
  -- For X20 with immediate operand, shift STG stack map instead of clearing
  -- Pointer arithmetic (ptr + imm) preserves pointer kind
  Add dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
        k = pointerArithKind r1 op st
    in  updateWithX20ShiftAdd dst r1 op t p k st
  Sub dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
        k = pointerArithKind r1 op st
    in  updateWithX20ShiftSub dst r1 op t p k st
  Adds dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
        k = pointerArithKind r1 op st
    in  updateWithX20ShiftAdd dst r1 op t p k st
  Subs dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
        k = pointerArithKind r1 op st
    in  updateWithX20ShiftSub dst r1 op t p k st
  Adc dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Adcs dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Sbc dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Neg dst op ->
    setTaintProvKind dst (operandTaint op st) (operandProv op st) KindScalar st
  Negs dst op ->
    setTaintProvKind dst (operandTaint op st) (operandProv op st) KindScalar st
  Mul dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Mneg dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Madd dst r1 r2 r3 ->
    let t = join3 (getTaint r1 st) (getTaint r2 st) (getTaint r3 st)
        p = provJoin3 (getProvenance r1 st) (getProvenance r2 st)
                      (getProvenance r3 st)
    in  setTaintProvKind dst t p KindScalar st
  Msub dst r1 r2 r3 ->
    let t = join3 (getTaint r1 st) (getTaint r2 st) (getTaint r3 st)
        p = provJoin3 (getProvenance r1 st) (getProvenance r2 st)
                      (getProvenance r3 st)
    in  setTaintProvKind dst t p KindScalar st
  Umulh dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Smulh dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Udiv dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Sdiv dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st

  -- Logical: result is join of operand taints/provenances
  -- Special case: pointer untagging preserves ProvPublic and KindPtr
  And dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
        srcProv = getProvenance r1 st
        srcKind = getKind r1 st
        isUntag = isPointerUntagMask op
        -- Pointer untagging: preserve provenance and kind if source was Ptr
        p' = if isUntag && srcProv == ProvPublic then ProvPublic else p
        k  = if isUntag && srcKind == KindPtr then KindPtr else KindScalar
    in  setTaintProvKind dst t p' k st
  Orr dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Eor dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Bic dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Mvn dst op ->
    setTaintProvKind dst (operandTaint op st) (operandProv op st) KindScalar st
  Tst _ _ -> st  -- No destination

  -- Shifts: result is scalar
  Lsl dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Lsr dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Asr dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Ror dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st

  -- Bit manipulation: result is scalar
  Ubfx dst r1 _ _ ->
    setTaintProvKind dst (getTaint r1 st) (getProvenance r1 st) KindScalar st
  Sbfx dst r1 _ _ ->
    setTaintProvKind dst (getTaint r1 st) (getProvenance r1 st) KindScalar st
  Bfi dst r1 _ _ ->
    let t = join2 (getTaint dst st) (getTaint r1 st)
        p = provJoin2 (getProvenance dst st) (getProvenance r1 st)
    in  setTaintProvKind dst t p KindScalar st
  Extr dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st

  -- Address generation: result is public pointer (constant pool / PC-relative)
  Adr dst _ -> setTaintProvKind dst Public ProvPublic KindPtr st
  Adrp dst _ -> setTaintProvKind dst Public ProvPublic KindPtr st

  -- Loads: restore from stack slots if [sp, #imm], else Unknown
  -- Exception: public roots stay public (GHC spills/restores them)
  Ldr dst addr -> loadFromStack dst addr st
  Ldrb dst addr -> loadFromStack dst addr st
  Ldrh dst addr -> loadFromStack dst addr st
  Ldrsb dst addr -> loadFromStack dst addr st
  Ldrsh dst addr -> loadFromStack dst addr st
  Ldrsw dst addr -> loadFromStack dst addr st
  Ldur dst addr -> loadFromStack dst addr st
  Ldp dst1 dst2 addr -> loadPairFromStack dst1 dst2 addr st

  -- Stores: track stack slot taints for [sp, #imm] patterns
  Str src addr -> storeToStack src addr st
  Strb src addr -> storeToStack src addr st
  Strh src addr -> storeToStack src addr st
  Stur src addr -> storeToStack src addr st
  Stp src1 src2 addr -> storePairToStack src1 src2 addr st

  -- Acquire/release loads (same as regular loads)
  Ldar dst addr -> loadFromStack dst addr st
  Ldarb dst addr -> loadFromStack dst addr st
  Ldarh dst addr -> loadFromStack dst addr st

  -- Release stores (same as regular stores)
  Stlr src addr -> storeToStack src addr st
  Stlrb src addr -> storeToStack src addr st
  Stlrh src addr -> storeToStack src addr st

  -- Exclusive loads (same as regular loads)
  Ldxr dst addr -> loadFromStack dst addr st
  Ldxrb dst addr -> loadFromStack dst addr st
  Ldxrh dst addr -> loadFromStack dst addr st

  -- Exclusive stores: status reg is Public scalar, src participates in store
  Stxr status src addr ->
    let st' = storeToStack src addr st
    in  setTaintProvKind status Public ProvPublic KindScalar st'
  Stxrb status src addr ->
    let st' = storeToStack src addr st
    in  setTaintProvKind status Public ProvPublic KindScalar st'
  Stxrh status src addr ->
    let st' = storeToStack src addr st
    in  setTaintProvKind status Public ProvPublic KindScalar st'

  -- Acquire-exclusive loads (same as regular loads)
  Ldaxr dst addr -> loadFromStack dst addr st
  Ldaxrb dst addr -> loadFromStack dst addr st
  Ldaxrh dst addr -> loadFromStack dst addr st

  -- Release-exclusive stores: status reg is Public scalar
  Stlxr status src addr ->
    let st' = storeToStack src addr st
    in  setTaintProvKind status Public ProvPublic KindScalar st'
  Stlxrb status src addr ->
    let st' = storeToStack src addr st
    in  setTaintProvKind status Public ProvPublic KindScalar st'
  Stlxrh status src addr ->
    let st' = storeToStack src addr st
    in  setTaintProvKind status Public ProvPublic KindScalar st'

  -- Conditionals: result is scalar (conservative)
  Cmp _ _ -> st
  Cmn _ _ -> st
  Csel dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
        k = joinKind (getKind r1 st) (getKind r2 st)
    in  setTaintProvKind dst t p k st
  Csinc dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Csinv dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Csneg dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Cset dst _ ->
    setTaintProvKind dst Public ProvPublic KindScalar st  -- Condition flag
  Cinc dst r1 _ ->
    setTaintProvKind dst (getTaint r1 st) (getProvenance r1 st) KindScalar st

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
setTaint r t st = st { tsRegs = Map.insert r t (tsRegs st) }

-- | Set both taint and provenance for a register.
setTaintProv :: Reg -> Taint -> Provenance -> TaintState -> TaintState
setTaintProv r t p st = st
  { tsRegs = Map.insert r t (tsRegs st)
  , tsProv = Map.insert r p (tsProv st)
  }

-- | Set taint, provenance, and kind for a register.
setTaintProvKind :: Reg -> Taint -> Provenance -> RegKind -> TaintState
                 -> TaintState
setTaintProvKind r t p k st = st
  { tsRegs = Map.insert r t (tsRegs st)
  , tsProv = Map.insert r p (tsProv st)
  , tsKind = Map.insert r k (tsKind st)
  -- Clear heap slots keyed by this register (they refer to old value)
  , tsHeapSlots = Map.filterWithKey (\(base, _) _ -> base /= r) (tsHeapSlots st)
  }

-- | Set taint for a loaded value from the heap bucket.
-- Public roots always get Public/ProvPublic/KindPtr.
-- Other destinations get the coarse heap taint.
setTaintLoadHeap :: Reg -> TaintState -> TaintState
setTaintLoadHeap dst st
  | isPublicRoot dst = setTaintProvKind dst Public ProvPublic KindPtr st
  | otherwise        = setTaintProvKind dst (tsHeapTaint st) (tsHeapProv st)
                         (tsHeapKind st) st
  where
    isPublicRoot r = r `elem` publicRoots

-- | Set taint for a loaded value from a refined heap slot if available.
-- If the slot (base, offset) exists in the refined map, use it.
-- Otherwise fall back to the coarse heap bucket.
-- Public roots always get Public/ProvPublic/KindPtr.
setTaintLoadHeapSlot :: Reg -> Reg -> Int -> TaintState -> TaintState
setTaintLoadHeapSlot dst base off st
  | isPublicRoot dst = setTaintProvKind dst Public ProvPublic KindPtr st
  | otherwise = case getHeapSlot base off st of
      Just (t, p, k) -> setTaintProvKind dst t p k st
      Nothing        -> setTaintProvKind dst (tsHeapTaint st) (tsHeapProv st)
                          (tsHeapKind st) st
  where
    isPublicRoot r = r `elem` publicRoots

-- | Set taint for a loaded value from a known stack slot.
-- If we have tracked taint/provenance/kind at this offset, use it; else Unknown.
-- Public roots always get Public/ProvPublic/KindPtr.
setTaintLoadStack :: Reg -> Int -> TaintState -> TaintState
setTaintLoadStack dst offset st
  | isPublicRoot dst = setTaintProvKind dst Public ProvPublic KindPtr st
  | otherwise =
      let taint = IM.findWithDefault Unknown offset (tsStack st)
          prov  = IM.findWithDefault ProvUnknown offset (tsStackProv st)
          kind  = IM.findWithDefault KindUnknown offset (tsStackKind st)
      in  setTaintProvKind dst taint prov kind st
  where
    isPublicRoot r = r `elem` publicRoots

-- | Store taint, provenance, and kind to a stack slot.
setStackTaintProvKind :: Int -> Taint -> Provenance -> RegKind -> TaintState
                      -> TaintState
setStackTaintProvKind offset t p k st = st
  { tsStack     = IM.insert offset t (tsStack st)
  , tsStackProv = IM.insert offset p (tsStackProv st)
  , tsStackKind = IM.insert offset k (tsStackKind st)
  }

-- | Clear all stack slot taints, provenance, and kinds (when SP is modified).
clearStackMap :: TaintState -> TaintState
clearStackMap st = st
  { tsStack = IM.empty, tsStackProv = IM.empty, tsStackKind = IM.empty }

-- | Store taint, provenance, and kind to an STG stack slot.
setStgStackTaintProvKind :: Int -> Taint -> Provenance -> RegKind -> TaintState
                         -> TaintState
setStgStackTaintProvKind offset t p k st = st
  { tsStgStack     = IM.insert offset t (tsStgStack st)
  , tsStgStackProv = IM.insert offset p (tsStgStackProv st)
  , tsStgStackKind = IM.insert offset k (tsStgStackKind st)
  }

-- | Clear all STG stack slot taints, provenance, and kinds (when X20 changes).
clearStgStackMap :: TaintState -> TaintState
clearStgStackMap st = st
  { tsStgStack = IM.empty, tsStgStackProv = IM.empty, tsStgStackKind = IM.empty }

-- | Shift all STG stack slot offsets by a signed delta.
-- Used when x20 is adjusted by a constant: after `sub x20, x20, #16`, the old
-- slot at offset 8 is now at offset 24 relative to the new x20.
-- For `add x20, x20, #imm`, delta should be `-imm`.
-- For `sub x20, x20, #imm`, delta should be `+imm`.
shiftStgStackMap :: Int -> TaintState -> TaintState
shiftStgStackMap delta st
  | delta == 0 = st
  | otherwise = st
      { tsStgStack     = shiftIM (tsStgStack st)
      , tsStgStackProv = shiftIM (tsStgStackProv st)
      , tsStgStackKind = shiftIM (tsStgStackKind st)
      }
  where
    shiftIM im = IM.fromList [(k + delta, v) | (k, v) <- IM.toList im]

-- | Join taint, provenance, and kind into the heap bucket.
-- Used for non-stack stores to propagate secrets through heap memory.
joinHeapBucket :: Taint -> Provenance -> RegKind -> TaintState -> TaintState
joinHeapBucket t p k st = st
  { tsHeapTaint = joinTaint (tsHeapTaint st) t
  , tsHeapProv  = joinProvenance (tsHeapProv st) p
  , tsHeapKind  = joinKind (tsHeapKind st) k
  }

-- | Check if a register qualifies as a public pointer for refined heap tracking.
-- Must be KindPtr with ProvPublic provenance.
isPublicPointer :: Reg -> TaintState -> Bool
isPublicPointer r st =
  getKind r st == KindPtr && getProvenance r st == ProvPublic

-- | Check if a register is a pointer to secret data.
-- Loads through such pointers produce Secret values.
-- Requires the register to be a Public pointer with ProvSecretData provenance.
-- If arithmetic mutates it to a scalar, it's no longer a valid secret pointer.
isSecretDataPointer :: Reg -> TaintState -> Bool
isSecretDataPointer r st =
  getTaint r st == Public &&
  getKind r st == KindPtr &&
  getProvenance r st == ProvSecretData

-- | Set a heap slot for a (base, offset) pair.
setHeapSlot :: Reg -> Int -> Taint -> Provenance -> RegKind -> TaintState
            -> TaintState
setHeapSlot base off t p k st = st
  { tsHeapSlots = Map.insert (base, off) (t, p, k) (tsHeapSlots st) }

-- | Get a heap slot for a (base, offset) pair, if it exists.
getHeapSlot :: Reg -> Int -> TaintState -> Maybe (Taint, Provenance, RegKind)
getHeapSlot base off st = Map.lookup (base, off) (tsHeapSlots st)

-- | Set taint for a loaded value from a known STG stack slot.
-- If we have tracked taint/provenance/kind at this offset, use it.
-- Otherwise, use the STG assumption: if tsAssumeStgPublic is True,
-- untracked slots default to Public/ProvPublic/KindPtr (closure pointers);
-- if False, they default to Unknown/ProvUnknown/KindUnknown.
-- Public roots always get Public/ProvPublic/KindPtr.
setTaintLoadStgStack :: Reg -> Int -> TaintState -> TaintState
setTaintLoadStgStack dst offset st
  | isPublicRoot dst = setTaintProvKind dst Public ProvPublic KindPtr st
  | otherwise =
      let (defT, defP, defK) = if tsAssumeStgPublic st
            then (Public, ProvPublic, KindPtr)
            else (Unknown, ProvUnknown, KindUnknown)
          taint = IM.findWithDefault defT offset (tsStgStack st)
          prov  = IM.findWithDefault defP offset (tsStgStackProv st)
          kind  = IM.findWithDefault defK offset (tsStgStackKind st)
      in  setTaintProvKind dst taint prov kind st
  where
    isPublicRoot r = r `elem` publicRoots

-- | Update for Add instruction, shifting STG stack map when x20 += imm.
-- After `add x20, x20, #imm`, old offset O maps to new offset O - imm.
updateWithX20ShiftAdd :: Reg -> Reg -> Operand -> Taint -> Provenance
                      -> RegKind -> TaintState -> TaintState
updateWithX20ShiftAdd dst r1 op t p k st
  | dst == SP  = clearStackMap (setTaintProvKind dst t p k st)
  | dst == X20, r1 == X20, OpImm imm <- op =
      let delta = negate (fromInteger imm)
      in  shiftStgStackMap delta (setTaintProvKind dst t p k st)
  | dst == X20 = clearStgStackMap (setTaintProvKind dst t p k st)
  | otherwise  = setTaintProvKind dst t p k st

-- | Update for Sub instruction, shifting STG stack map when x20 -= imm.
-- After `sub x20, x20, #imm`, old offset O maps to new offset O + imm.
updateWithX20ShiftSub :: Reg -> Reg -> Operand -> Taint -> Provenance
                      -> RegKind -> TaintState -> TaintState
updateWithX20ShiftSub dst r1 op t p k st
  | dst == SP  = clearStackMap (setTaintProvKind dst t p k st)
  | dst == X20, r1 == X20, OpImm imm <- op =
      let delta = fromInteger imm
      in  shiftStgStackMap delta (setTaintProvKind dst t p k st)
  | dst == X20 = clearStgStackMap (setTaintProvKind dst t p k st)
  | otherwise  = setTaintProvKind dst t p k st

-- | Track a store to stack if address is [sp, #imm] or [x20, #imm].
-- Pre/post-indexed addressing modifies the base, invalidating the stack map.
storeToStack :: Reg -> AddrMode -> TaintState -> TaintState
storeToStack src addr st = case addr of
  -- Hardware stack (SP)
  BaseImm SP imm ->
    let off = fromInteger imm
        t = getTaint src st
        p = getProvenance src st
        k = getKind src st
    in  setStackTaintProvKind off t p k st
  PreIndex SP imm ->
    -- Store at sp+imm, then SP changes
    let off = fromInteger imm
        t = getTaint src st
        p = getProvenance src st
        k = getKind src st
        st' = setStackTaintProvKind off t p k st
    in  clearStackMap st'
  PostIndex SP _ ->
    -- Store at sp, then SP changes (offset 0)
    let t = getTaint src st
        p = getProvenance src st
        k = getKind src st
        st' = setStackTaintProvKind 0 t p k st
    in  clearStackMap st'
  -- STG stack (X20)
  BaseImm X20 imm ->
    let off = fromInteger imm
        t = getTaint src st
        p = getProvenance src st
        k = getKind src st
    in  setStgStackTaintProvKind off t p k st
  PreIndex X20 imm ->
    -- Store at x20+imm, then x20 = x20 + imm
    let off = fromInteger imm
        t = getTaint src st
        p = getProvenance src st
        k = getKind src st
        delta = negate (fromInteger imm)
        st' = setStgStackTaintProvKind off t p k st
    in  shiftStgStackMap delta st'
  PostIndex X20 imm ->
    -- Store at x20, then x20 = x20 + imm
    let t = getTaint src st
        p = getProvenance src st
        k = getKind src st
        delta = negate (fromInteger imm)
        st' = setStgStackTaintProvKind 0 t p k st
    in  shiftStgStackMap delta st'
  -- Refined heap slot: [base, #imm] where base is a public pointer
  BaseImm base imm
    | isPublicPointer base st ->
        let off = fromInteger imm
            t = getTaint src st
            p = getProvenance src st
            k = getKind src st
            -- Update both refined slot and coarse bucket for soundness
        in  setHeapSlot base off t p k (joinHeapBucket t p k st)
  -- Other non-stack stores: join source taint into heap bucket only
  _ -> let t = getTaint src st
           p = getProvenance src st
           k = getKind src st
       in  joinHeapBucket t p k st

-- | Track a store pair to stack if address is [sp, #imm] or [x20, #imm].
-- Stores src1 at offset and src2 at offset+8.
-- Pre/post-indexed addressing modifies the base, invalidating the stack map.
storePairToStack :: Reg -> Reg -> AddrMode -> TaintState -> TaintState
storePairToStack src1 src2 addr st = case addr of
  -- Hardware stack (SP)
  BaseImm SP imm ->
    let off = fromInteger imm
        t1 = getTaint src1 st; p1 = getProvenance src1 st; k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st; k2 = getKind src2 st
    in  setStackTaintProvKind off t1 p1 k1
          (setStackTaintProvKind (off + 8) t2 p2 k2 st)
  PreIndex SP imm ->
    -- Store at sp+imm and sp+imm+8, then SP changes
    let off = fromInteger imm
        t1 = getTaint src1 st; p1 = getProvenance src1 st; k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st; k2 = getKind src2 st
        st' = setStackTaintProvKind off t1 p1 k1
                (setStackTaintProvKind (off + 8) t2 p2 k2 st)
    in  clearStackMap st'
  PostIndex SP _ ->
    -- Store at sp and sp+8, then SP changes
    let t1 = getTaint src1 st; p1 = getProvenance src1 st; k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st; k2 = getKind src2 st
        st' = setStackTaintProvKind 0 t1 p1 k1
                (setStackTaintProvKind 8 t2 p2 k2 st)
    in  clearStackMap st'
  -- STG stack (X20)
  BaseImm X20 imm ->
    let off = fromInteger imm
        t1 = getTaint src1 st; p1 = getProvenance src1 st; k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st; k2 = getKind src2 st
    in  setStgStackTaintProvKind off t1 p1 k1
          (setStgStackTaintProvKind (off + 8) t2 p2 k2 st)
  PreIndex X20 imm ->
    -- Store at x20+imm and x20+imm+8, then x20 = x20 + imm
    let off = fromInteger imm
        t1 = getTaint src1 st; p1 = getProvenance src1 st; k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st; k2 = getKind src2 st
        delta = negate (fromInteger imm)
        st' = setStgStackTaintProvKind off t1 p1 k1
                (setStgStackTaintProvKind (off + 8) t2 p2 k2 st)
    in  shiftStgStackMap delta st'
  PostIndex X20 imm ->
    -- Store at x20 and x20+8, then x20 = x20 + imm
    let t1 = getTaint src1 st; p1 = getProvenance src1 st; k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st; k2 = getKind src2 st
        delta = negate (fromInteger imm)
        st' = setStgStackTaintProvKind 0 t1 p1 k1
                (setStgStackTaintProvKind 8 t2 p2 k2 st)
    in  shiftStgStackMap delta st'
  -- Refined heap slot: [base, #imm] where base is a public pointer
  BaseImm base imm
    | isPublicPointer base st ->
        let off = fromInteger imm
            t1 = getTaint src1 st; p1 = getProvenance src1 st; k1 = getKind src1 st
            t2 = getTaint src2 st; p2 = getProvenance src2 st; k2 = getKind src2 st
            -- Update refined slots and coarse bucket
            st1 = setHeapSlot base off t1 p1 k1 st
            st2 = setHeapSlot base (off + 8) t2 p2 k2 st1
        in  joinHeapBucket t1 p1 k1 (joinHeapBucket t2 p2 k2 st2)
  -- Other non-stack stores: join both sources into heap bucket only
  _ -> let t1 = getTaint src1 st; p1 = getProvenance src1 st; k1 = getKind src1 st
           t2 = getTaint src2 st; p2 = getProvenance src2 st; k2 = getKind src2 st
       in  joinHeapBucket t1 p1 k1 (joinHeapBucket t2 p2 k2 st)

-- | Load from memory, handling special cases:
-- - [sp, #imm]: restore tracked hardware stack slot taint and provenance
-- - [x20, #imm]: restore tracked STG stack slot taint and provenance
-- - [r, symbol@GOTPAGEOFF]: GOT entry load, result is Public (address)
-- - Other: Unknown unless dst is a public root
-- Pre/post-indexed addressing modifies the base, invalidating the stack map.
loadFromStack :: Reg -> AddrMode -> TaintState -> TaintState
loadFromStack dst addr st = case addr of
  -- Hardware stack (SP)
  BaseImm SP imm -> setTaintLoadStack dst (fromInteger imm) st
  PreIndex SP imm ->
    -- Load from sp+imm, then sp changes
    clearStackMap (setTaintLoadStack dst (fromInteger imm) st)
  PostIndex SP imm ->
    -- Load first, then clear (SP changes after access)
    clearStackMap (setTaintLoadStack dst (fromInteger imm) st)
  -- STG stack (X20)
  BaseImm X20 imm -> setTaintLoadStgStack dst (fromInteger imm) st
  PreIndex X20 imm ->
    -- Load from x20+imm, then x20 = x20 + imm
    let delta = negate (fromInteger imm)
    in  shiftStgStackMap delta (setTaintLoadStgStack dst (fromInteger imm) st)
  PostIndex X20 imm ->
    -- Load first, then x20 = x20 + imm
    let delta = negate (fromInteger imm)
    in  shiftStgStackMap delta (setTaintLoadStgStack dst (fromInteger imm) st)
  -- Symbol/literal loads
  BaseSymbol _ _ ->
    setTaintProv dst Public ProvPublic st  -- GOT/PLT entry -> address
  Literal _ ->
    setTaintProv dst Public ProvPublic st  -- PC-relative literal -> address
  -- Secret data pointer: [base, #imm] where base points to secret data
  BaseImm base _imm
    | isSecretDataPointer base st ->
        setTaintProvKind dst Secret ProvUnknown KindScalar st
  -- Refined heap slot: [base, #imm] where base is a public pointer
  BaseImm base imm
    | isPublicPointer base st ->
        setTaintLoadHeapSlot dst base (fromInteger imm) st
  -- Secret data pointer with register offset: [base, xM] variants
  -- Note: Register-offset modes don't support refined heap slots because
  -- the offset is dynamic - we can't determine which slot is being accessed.
  -- These fall through to coarse heap handling if not secret data pointers.
  BaseReg base _idx
    | isSecretDataPointer base st ->
        setTaintProvKind dst Secret ProvUnknown KindScalar st
  BaseRegShift base _idx _shift
    | isSecretDataPointer base st ->
        setTaintProvKind dst Secret ProvUnknown KindScalar st
  BaseRegExtend base _idx _ext
    | isSecretDataPointer base st ->
        setTaintProvKind dst Secret ProvUnknown KindScalar st
  -- Other loads: read from coarse heap bucket
  _ -> setTaintLoadHeap dst st

-- | Load pair from stack if address is [sp, #imm] or [x20, #imm].
-- Loads dst1 from offset and dst2 from offset+8.
-- Pre/post-indexed addressing modifies the base, invalidating the stack map.
loadPairFromStack :: Reg -> Reg -> AddrMode -> TaintState -> TaintState
loadPairFromStack dst1 dst2 addr st = case addr of
  -- Hardware stack (SP)
  BaseImm SP imm ->
    let off = fromInteger imm
    in  setTaintLoadStack dst1 off (setTaintLoadStack dst2 (off + 8) st)
  PreIndex SP imm ->
    -- Load from sp+imm and sp+imm+8, then sp changes
    let off = fromInteger imm
        st' = setTaintLoadStack dst1 off (setTaintLoadStack dst2 (off + 8) st)
    in  clearStackMap st'
  PostIndex SP imm ->
    -- Load first, then clear (SP changes after access)
    let off = fromInteger imm
        st' = setTaintLoadStack dst1 off (setTaintLoadStack dst2 (off + 8) st)
    in  clearStackMap st'
  -- STG stack (X20)
  BaseImm X20 imm ->
    let off = fromInteger imm
    in  setTaintLoadStgStack dst1 off (setTaintLoadStgStack dst2 (off + 8) st)
  PreIndex X20 imm ->
    -- Load from x20+imm and x20+imm+8, then x20 = x20 + imm
    let off = fromInteger imm
        delta = negate (fromInteger imm)
        st' = setTaintLoadStgStack dst1 off (setTaintLoadStgStack dst2 (off+8) st)
    in  shiftStgStackMap delta st'
  PostIndex X20 imm ->
    -- Load first, then x20 = x20 + imm
    let off = fromInteger imm
        delta = negate (fromInteger imm)
        st' = setTaintLoadStgStack dst1 off (setTaintLoadStgStack dst2 (off+8) st)
    in  shiftStgStackMap delta st'
  -- Secret data pointer: [base, #imm] where base points to secret data
  BaseImm base _imm
    | isSecretDataPointer base st ->
        setTaintProvKind dst1 Secret ProvUnknown KindScalar
          (setTaintProvKind dst2 Secret ProvUnknown KindScalar st)
  -- Refined heap slot: [base, #imm] where base is a public pointer
  BaseImm base imm
    | isPublicPointer base st ->
        let off = fromInteger imm
        in  setTaintLoadHeapSlot dst1 base off
              (setTaintLoadHeapSlot dst2 base (off + 8) st)
  -- Other loads: read from coarse heap bucket
  _ -> setTaintLoadHeap dst1 (setTaintLoadHeap dst2 st)

-- | Get taint of an operand.
operandTaint :: Operand -> TaintState -> Taint
operandTaint op st = case op of
  OpReg r          -> getTaint r st
  OpImm _          -> Public
  OpShiftedReg r _ -> getTaint r st
  OpExtendedReg r _ -> getTaint r st
  OpLabel _        -> Public
  OpAddr addr      -> addrBaseTaint addr st

-- | Get provenance of an operand.
operandProv :: Operand -> TaintState -> Provenance
operandProv op st = case op of
  OpReg r           -> getProvenance r st
  OpImm _           -> ProvPublic
  OpShiftedReg r _  -> getProvenance r st
  OpExtendedReg r _ -> getProvenance r st
  OpLabel _         -> ProvPublic
  OpAddr _          -> ProvUnknown  -- Address operand provenance is complex

-- | Get kind of an operand.
operandKind :: Operand -> TaintState -> RegKind
operandKind op st = case op of
  OpReg r           -> getKind r st
  OpImm _           -> KindScalar  -- Immediates are scalar values
  OpShiftedReg r _  -> getKind r st
  OpExtendedReg r _ -> getKind r st
  OpLabel _         -> KindPtr     -- Labels are addresses (pointers)
  OpAddr _          -> KindUnknown -- Address operand kind is complex

-- | Compute kind for pointer arithmetic (add/sub).
-- If base is a pointer and operand is immediate, result is pointer.
-- Otherwise result is scalar.
pointerArithKind :: Reg -> Operand -> TaintState -> RegKind
pointerArithKind base op st =
  case op of
    OpImm _ | getKind base st == KindPtr -> KindPtr
    _                                    -> KindScalar

-- | Check if operand is a GHC pointer-untagging mask.
-- GHC uses low 3 bits for pointer tagging; this mask clears them.
-- Recognizing this pattern allows whitelisting heap traversal.
isPointerUntagMask :: Operand -> Bool
isPointerUntagMask (OpImm imm) =
  imm == 0xfffffffffffffff8 ||  -- 64-bit mask
  imm == 0xfffffff8 ||          -- 32-bit mask
  imm == -8                     -- signed representation
isPointerUntagMask _ = False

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

-- | Join two provenances.
provJoin2 :: Provenance -> Provenance -> Provenance
provJoin2 = joinProvenance

-- | Join three provenances.
provJoin3 :: Provenance -> Provenance -> Provenance -> Provenance
provJoin3 a b c = joinProvenance a (joinProvenance b c)

-- | Invalidate caller-saved registers after a call.
-- Per AArch64 ABI, x0-x17 are caller-saved.
-- Clears taint, provenance, and kind.
invalidateCallerSaved :: TaintState -> TaintState
invalidateCallerSaved st = st
  { tsRegs = foldr (\r -> Map.insert r Unknown) (tsRegs st) callerSaved
  , tsProv = foldr (\r -> Map.insert r ProvUnknown) (tsProv st) callerSaved
  , tsKind = foldr (\r -> Map.insert r KindUnknown) (tsKind st) callerSaved
  }
  where
    callerSaved =
      [ X0, X1, X2, X3, X4, X5, X6, X7
      , X8, X9, X10, X11, X12, X13, X14, X15
      , X16, X17
      ]

-- | Invalidate STG argument registers for unknown tail call targets.
-- STG calling convention: X22=R1 (closure), X23-X27=R2-R6 (args).
-- Used when we can't determine the tail call target (br xN or unknown symbol).
invalidateStgArgRegs :: TaintState -> TaintState
invalidateStgArgRegs st = st
  { tsRegs = foldr (\r -> Map.insert r Unknown) (tsRegs st) stgArgRegs
  , tsProv = foldr (\r -> Map.insert r ProvUnknown) (tsProv st) stgArgRegs
  , tsKind = foldr (\r -> Map.insert r KindUnknown) (tsKind st) stgArgRegs
  }
  where
    stgArgRegs = [X22, X23, X24, X25, X26, X27]

-- | Join two taint states (element-wise join).
-- For registers in both, take the join. For registers in only one, keep.
-- Stack slots (SP and STG), provenance, kinds, and heap bucket are also joined.
joinTaintState :: TaintState -> TaintState -> TaintState
joinTaintState a b = TaintState
  { tsRegs            = Map.unionWith joinTaint (tsRegs a) (tsRegs b)
  , tsStack           = IM.unionWith joinTaint (tsStack a) (tsStack b)
  , tsProv            = Map.unionWith joinProvenance (tsProv a) (tsProv b)
  , tsStackProv       = IM.unionWith joinProvenance (tsStackProv a) (tsStackProv b)
  , tsKind            = Map.unionWith joinKind (tsKind a) (tsKind b)
  , tsStackKind       = IM.unionWith joinKind (tsStackKind a) (tsStackKind b)
  , tsStgStack        = IM.unionWith joinTaint (tsStgStack a) (tsStgStack b)
  , tsStgStackProv    = IM.unionWith joinProvenance (tsStgStackProv a)
                          (tsStgStackProv b)
  , tsStgStackKind    = IM.unionWith joinKind (tsStgStackKind a) (tsStgStackKind b)
  , tsHeapTaint       = joinTaint (tsHeapTaint a) (tsHeapTaint b)
  , tsHeapProv        = joinProvenance (tsHeapProv a) (tsHeapProv b)
  , tsHeapKind        = joinKind (tsHeapKind a) (tsHeapKind b)
  , tsHeapSlots       = Map.unionWith joinSlot (tsHeapSlots a) (tsHeapSlots b)
  , tsAssumeStgPublic =
      let l = tsAssumeStgPublic a
          r = tsAssumeStgPublic b
      in  if l == r then l
          else error "joinTaintState: mismatched tsAssumeStgPublic flags"
  }
  where
    joinSlot (t1, p1, k1) (t2, p2, k2) =
      (joinTaint t1 t2, joinProvenance p1 p2, joinKind k1 k2)

-- | Run forward dataflow analysis over a CFG.
-- Returns the IN taint state for each block (indexed by block number).
runDataflow :: CFG -> IntMap TaintState
runDataflow cfg
  | nBlocks == 0 = IM.empty
  | otherwise = go initWorklist initIn initOut
  where
    nBlocks = cfgBlockCount cfg

    -- Initial states: all blocks start with public roots (GHC invariant)
    initIn = IM.fromList [(i, initTaintState) | i <- [0..nBlocks-1]]
    initOut = IM.empty
    initWorklist = IS.fromList [0..nBlocks-1]

    go :: IntSet -> IntMap TaintState -> IntMap TaintState -> IntMap TaintState
    go worklist inStates outStates
      | IS.null worklist = inStates
      | otherwise =
          let (idx, worklist') = IS.deleteFindMin worklist
              bb = indexBlock cfg idx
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
      let oldIn = IM.findWithDefault emptyTaintState s ins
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
initSummary = initSummaryWith True

-- | Initial summary with configurable STG assumption.
initSummaryWith :: Bool -> FuncSummary
initSummaryWith assumeStgPublic = FuncSummary $ TaintState
  { tsRegs            = Map.fromList [ (r, Unknown) | r <- callerSavedRegs ]
  , tsStack           = IM.empty
  , tsProv            = Map.fromList [ (r, ProvUnknown) | r <- callerSavedRegs ]
  , tsStackProv       = IM.empty
  , tsKind            = Map.fromList [ (r, KindUnknown) | r <- callerSavedRegs ]
  , tsStackKind       = IM.empty
  , tsStgStack        = IM.empty
  , tsStgStackProv    = IM.empty
  , tsStgStackKind    = IM.empty
  , tsHeapTaint       = Unknown
  , tsHeapProv        = ProvUnknown
  , tsHeapKind        = KindUnknown
  , tsHeapSlots       = Map.empty
  , tsAssumeStgPublic = assumeStgPublic
  }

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
-- Replaces caller-saved register taints, provenance, and kinds with summary.
applySummary :: FuncSummary -> TaintState -> TaintState
applySummary (FuncSummary summ) st = st
  { tsRegs = foldr applyReg (tsRegs st) callerSavedRegs
  , tsProv = foldr applyProv (tsProv st) callerSavedRegs
  , tsKind = foldr applyKind (tsKind st) callerSavedRegs
  }
  where
    summRegs = tsRegs summ
    summProv = tsProv summ
    summKind = tsKind summ
    applyReg r s = Map.insert r (Map.findWithDefault Unknown r summRegs) s
    applyProv r s = Map.insert r (Map.findWithDefault ProvUnknown r summProv) s
    applyKind r s = Map.insert r (Map.findWithDefault KindUnknown r summKind) s

-- | Run dataflow analysis for a single function (subset of blocks).
-- Returns the OUT state at return points (joined).
runFunctionDataflow :: CFG -> [Int] -> Map Text FuncSummary -> TaintState
runFunctionDataflow cfg blockIndices summaries =
  let -- Run dataflow on just these blocks
      inStates = runFunctionBlocks cfg blockIndices summaries
      -- Collect OUT states at return instructions
      returnOuts = [ analyzeBlockWithSummaries bb inState summaries
                   | i <- blockIndices
                   , let bb = indexBlock cfg i
                         inState = IM.findWithDefault initTaintState i inStates
                   , endsWithRet bb
                   ]
  in  case returnOuts of
        []     -> initTaintState  -- No return found, use init
        (o:os) -> foldl' joinTaintState o os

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
    blockSet = IS.fromList (entryIdx:rest)

    initIn = IM.singleton entryIdx initTaintState
    initWorklist = IS.singleton entryIdx

    go wl inStates outStates
      | IS.null wl = inStates
      | otherwise =
          let (idx, wl') = IS.deleteFindMin wl
              bb = indexBlock cfg idx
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
      let oldIn = IM.findWithDefault emptyTaintState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn then IS.insert s wl else wl
      in  propagate ss out wl' ins'

-- | Analyze a block, applying call summaries at bl instructions.
analyzeBlockWithSummaries :: BasicBlock -> TaintState -> Map Text FuncSummary
                          -> TaintState
analyzeBlockWithSummaries bb st0 summaries = foldl' go st0 (bbLines bb)
  where
    go st l = case lineInstr l of
      Nothing -> st
      Just instr -> transferWithSummary instr st summaries

-- | Transfer with summary application for calls and tail calls.
-- For in-file tail calls, state flows via CFG edges - no summary application.
-- For external tail calls, we conservatively invalidate STG arg registers.
transferWithSummary :: Instr -> TaintState -> Map Text FuncSummary -> TaintState
transferWithSummary instr st summaries = case instr of
  Bl target ->
    case Map.lookup target summaries of
      Just summ -> applySummary summ st
      Nothing   -> invalidateCallerSaved st
  Blr _ -> invalidateCallerSaved st
  -- Tail calls: b to function label
  B target
    | isFunctionLabel target ->
        case Map.lookup target summaries of
          Just _  -> st  -- In-file: CFG edge propagates state
          Nothing -> invalidateStgArgRegs st  -- External: conservative
  -- Indirect jumps: conservative treatment
  Br _ -> invalidateStgArgRegs st
  _ -> transfer instr st

-- | Run inter-procedural fixpoint analysis.
-- Returns summaries for all functions.
-- Precomputes caches for function blocks and callers.
runInterProc :: CFG -> Map Text FuncSummary
runInterProc cfg = go initSummaries (Set.fromList funcs)
  where
    funcs = functionLabels cfg
    initSummaries = Map.fromList [(f, initSummary) | f <- funcs]

    -- Precompute caches once
    funcBlocksCache = buildFunctionBlocksMap cfg
    callerMapCache = buildCallerMap cfg funcBlocksCache

    lookupBlocks f = Map.findWithDefault [] f funcBlocksCache
    lookupCallers f = Map.findWithDefault [] f callerMapCache

    go summaries worklist
      | Set.null worklist = summaries
      | otherwise =
          let (func, worklist') = Set.deleteFindMin worklist
              blockIdxs = lookupBlocks func
              outState = runFunctionDataflow cfg blockIdxs summaries
              newSumm = FuncSummary outState
              oldSumm = Map.findWithDefault initSummary func summaries
              changed = newSumm /= oldSumm
              summaries' = Map.insert func newSumm summaries
              -- If changed, re-analyze callers
              callers = lookupCallers func
              worklist'' = if changed
                           then foldr Set.insert worklist' callers
                           else worklist'
          in  go summaries' worklist''

-- ---------------------------------------------------------------------
-- Config-aware dataflow analysis

-- | Run forward dataflow with taint config.
-- Entry states are seeded according to function-specific policies.
-- Uses tcAssumeStgPublic from config for STG stack assumption.
runDataflowWithConfig :: TaintConfig -> CFG -> IntMap TaintState
runDataflowWithConfig tcfg cfg
  | nBlocks == 0 = IM.empty
  | otherwise = go initWorklist initIn IM.empty
  where
    nBlocks = cfgBlockCount cfg
    assumeStg = tcAssumeStgPublic tcfg
    baseState = initTaintStateWith assumeStg
    emptyState = emptyTaintStateWith assumeStg

    -- Build a map from block index to entry taint state
    -- Entry blocks of functions get their policy applied
    initIn = IM.fromList
      [ (i, entryState i (indexBlock cfg i))
      | i <- [0..nBlocks-1]
      ]

    entryState idx bb =
      case bbLabel bb of
        Nothing -> baseState
        Just lbl ->
          -- Check if this block is a function entry
          case functionBlocks cfg lbl of
            (entry:_) | entry == idx ->
              case Map.lookup lbl (tcPolicies tcfg) of
                Nothing -> baseState
                Just policy -> seedArgs policy baseState
            _ -> baseState

    initWorklist = IS.fromList [0..nBlocks-1]

    go worklist inStates outStates
      | IS.null worklist = inStates
      | otherwise =
          let (idx, worklist') = IS.deleteFindMin worklist
              bb = indexBlock cfg idx
              inState = IM.findWithDefault baseState idx inStates
              outState = analyzeBlock (bbLines bb) inState
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState outStates
              succs = blockSuccessors cfg idx
              (worklist'', inStates') = if changed
                then propagate succs outState worklist' inStates
                else (worklist', inStates)
          in  go worklist'' inStates' outStates'

    propagate [] _ wl ins = (wl, ins)
    propagate (s:ss) out wl ins =
      let oldIn = IM.findWithDefault emptyState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn then IS.insert s wl else wl
      in  propagate ss out wl' ins'

-- | Run forward dataflow with taint config and function summaries.
-- Combines config-based entry seeding with summary application at calls.
-- This enables whole-file dataflow that respects both taint configs and
-- inter-procedural summaries (including tail call propagation).
runDataflowWithConfigAndSummaries :: TaintConfig -> Map Text FuncSummary
                                  -> CFG -> IntMap TaintState
runDataflowWithConfigAndSummaries tcfg summaries cfg
  | nBlocks == 0 = IM.empty
  | otherwise = go initWorklist initIn IM.empty
  where
    nBlocks = cfgBlockCount cfg
    assumeStg = tcAssumeStgPublic tcfg
    baseState = initTaintStateWith assumeStg
    emptyState = emptyTaintStateWith assumeStg

    -- Build a map from block index to entry taint state
    -- Entry blocks of functions get their policy applied
    initIn = IM.fromList
      [ (i, entryState i (indexBlock cfg i))
      | i <- [0..nBlocks-1]
      ]

    entryState idx bb =
      case bbLabel bb of
        Nothing -> baseState
        Just lbl ->
          -- Check if this block is a function entry
          case functionBlocks cfg lbl of
            (entry:_) | entry == idx ->
              case Map.lookup lbl (tcPolicies tcfg) of
                Nothing -> baseState
                Just policy -> seedArgs policy baseState
            _ -> baseState

    initWorklist = IS.fromList [0..nBlocks-1]

    go worklist inStates outStates
      | IS.null worklist = inStates
      | otherwise =
          let (idx, worklist') = IS.deleteFindMin worklist
              bb = indexBlock cfg idx
              inState = IM.findWithDefault baseState idx inStates
              -- Use analyzeBlockWithSummaries to apply summaries at calls
              outState = analyzeBlockWithSummaries bb inState summaries
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState outStates
              succs = blockSuccessors cfg idx
              (worklist'', inStates') = if changed
                then propagateS succs outState worklist' inStates
                else (worklist', inStates)
          in  go worklist'' inStates' outStates'

    propagateS [] _ wl ins = (wl, ins)
    propagateS (s:ss) out wl ins =
      let oldIn = IM.findWithDefault emptyState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn then IS.insert s wl else wl
      in  propagateS ss out wl' ins'

-- | Run inter-procedural analysis with taint config.
-- Precomputes caches for function blocks and callers.
-- Uses tcAssumeStgPublic from config for STG stack assumption.
runInterProcWithConfig :: TaintConfig -> CFG -> Map Text FuncSummary
runInterProcWithConfig tcfg cfg = go initSummaries (Set.fromList funcs)
  where
    funcs = functionLabels cfg
    assumeStg = tcAssumeStgPublic tcfg
    baseSummary = initSummaryWith assumeStg
    initSummaries = Map.fromList [(f, baseSummary) | f <- funcs]

    -- Precompute caches once
    funcBlocksCache = buildFunctionBlocksMap cfg
    callerMapCache = buildCallerMap cfg funcBlocksCache

    lookupBlocks f = Map.findWithDefault [] f funcBlocksCache
    lookupCallers f = Map.findWithDefault [] f callerMapCache

    go summaries worklist
      | Set.null worklist = summaries
      | otherwise =
          let (func, worklist') = Set.deleteFindMin worklist
              blockIdxs = lookupBlocks func
              outState = runFunctionDataflowWithConfig tcfg cfg func
                           blockIdxs summaries
              newSumm = FuncSummary outState
              oldSumm = Map.findWithDefault baseSummary func summaries
              changed = newSumm /= oldSumm
              summaries' = Map.insert func newSumm summaries
              callers = lookupCallers func
              worklist'' = if changed
                           then foldr Set.insert worklist' callers
                           else worklist'
          in  go summaries' worklist''

-- | Run function dataflow with config-based entry seeding.
-- Uses tcAssumeStgPublic from config for STG stack assumption.
runFunctionDataflowWithConfig :: TaintConfig -> CFG -> Text -> [Int]
                              -> Map Text FuncSummary -> TaintState
runFunctionDataflowWithConfig tcfg cfg funcName blockIndices summaries =
  let assumeStg = tcAssumeStgPublic tcfg
      -- Seed entry state with function policy
      baseEntry = initTaintStateWith assumeStg
      entryState = case Map.lookup funcName (tcPolicies tcfg) of
        Nothing -> baseEntry
        Just policy -> seedArgs policy baseEntry
      inStates = runFunctionBlocksWithEntry cfg blockIndices summaries entryState
      returnOuts =
        [ analyzeBlockWithSummaries bb inState summaries
        | i <- blockIndices
        , let bb = indexBlock cfg i
              inState = IM.findWithDefault entryState i inStates
        , endsWithRet bb
        ]
  in  case returnOuts of
        []     -> baseEntry
        (o:os) -> foldl' joinTaintState o os

-- | Run function blocks with a custom entry state.
-- Inherits STG assumption from entryState.
runFunctionBlocksWithEntry :: CFG -> [Int] -> Map Text FuncSummary
                           -> TaintState -> IntMap TaintState
runFunctionBlocksWithEntry _ [] _ _ = IM.empty
runFunctionBlocksWithEntry cfg (entryIdx:rest) summaries entryState =
  go initWorklist initIn IM.empty
  where
    blockSet = IS.fromList (entryIdx:rest)
    emptyState = emptyTaintStateWith (tsAssumeStgPublic entryState)

    initIn = IM.singleton entryIdx entryState
    initWorklist = IS.singleton entryIdx

    go wl inStates outStates
      | IS.null wl = inStates
      | otherwise =
          let (idx, wl') = IS.deleteFindMin wl
              bb = indexBlock cfg idx
              inState = IM.findWithDefault entryState idx inStates
              outState = analyzeBlockWithSummaries bb inState summaries
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState outStates
              succs = filter (`IS.member` blockSet) (blockSuccessors cfg idx)
              (wl'', inStates') = if changed
                then propagate succs outState wl' inStates
                else (wl', inStates)
          in  go wl'' inStates' outStates'

    propagate [] _ wl ins = (wl, ins)
    propagate (s:ss) out wl ins =
      let oldIn = IM.findWithDefault emptyState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn then IS.insert s wl else wl
      in  propagate ss out wl' ins'
