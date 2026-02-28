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
import Audit.AArch64.Runtime
  (RuntimeConfig(..), SecondaryStack(..))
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
-- Tracks both hardware stack (SP) and secondary stack slots separately.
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
    -- ^ Secondary stack slot taints (keyed by base reg offset)
  , tsStgStackProv :: !(IntMap Provenance)
    -- ^ Secondary stack slot provenance
  , tsStgStackKind :: !(IntMap RegKind)
    -- ^ Secondary stack slot kinds
  , tsHeapTaint   :: !Taint
    -- ^ Coarse heap taint bucket (joined from all non-stack stores)
  , tsHeapProv    :: !Provenance
    -- ^ Coarse heap provenance bucket
  , tsHeapKind    :: !RegKind
    -- ^ Coarse heap kind bucket
  , tsHeapSlots   :: !(Map (Reg, Int) (Taint, Provenance, RegKind))
    -- ^ Refined heap slots keyed by (base register, offset)
  , tsAssumeStgPublic :: !Bool
    -- ^ Assume untracked secondary stack slots are public pointers
  } deriving (Eq, Show)

-- | Check if a register is a secondary stack base register.
isSecStackBase :: RuntimeConfig -> Reg -> Bool
isSecStackBase rt r = case rtSecondaryStack rt of
  Nothing -> False
  Just ss -> ssBaseReg ss == r

-- | Check if a register is in the public roots.
isPublicRoot :: RuntimeConfig -> Reg -> Bool
isPublicRoot rt r = r `elem` rtPublicRoots rt

-- | Empty taint state with configurable secondary stack assumption.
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
initTaintState :: RuntimeConfig -> TaintState
initTaintState rt = initTaintStateWith rt assumeStg
  where
    assumeStg = case rtSecondaryStack rt of
      Nothing -> False
      Just ss -> ssAssumePublic ss

-- | Initial taint state with configurable secondary stack assumption.
initTaintStateWith :: RuntimeConfig -> Bool -> TaintState
initTaintStateWith rt assumeStgPublic =
  let roots = rtPublicRoots rt
  in  TaintState
    { tsRegs            = Map.fromList
        [(r, Public) | r <- roots]
    , tsStack           = IM.empty
    , tsProv            = Map.fromList
        [(r, ProvPublic) | r <- roots]
    , tsStackProv       = IM.empty
    , tsKind            = Map.fromList
        [(r, KindPtr) | r <- roots]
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

-- | Seed argument registers and secondary stack slots
-- according to policy.
seedArgs :: RuntimeConfig -> ArgPolicy -> TaintState
         -> TaintState
seedArgs rt policy st =
  let -- Apply public first, then secret pointee, then secret
      st1 = Set.foldr markPublic st (apPublic policy)
      st2 = Set.foldr markSecretPointee st1
              (apSecretPointee policy)
      st3 = Set.foldr markSecret st2 (apSecret policy)
      -- Seed secondary stack slots (conditional)
      st4 = case rtSecondaryStack rt of
        Nothing -> st3
        Just _  ->
          let st4' = Set.foldr markStgPublic st3
                       (apStgPublic policy)
          in  Set.foldr markStgSecret st4'
                (apStgSecret policy)
  in  st4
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
      { tsStgStack     =
          IM.insert off Public (tsStgStack s)
      , tsStgStackProv =
          IM.insert off ProvPublic (tsStgStackProv s)
      , tsStgStackKind =
          IM.insert off KindScalar (tsStgStackKind s)
      }
    markStgSecret off s = s
      { tsStgStack     =
          IM.insert off Secret (tsStgStack s)
      , tsStgStackProv =
          IM.insert off ProvUnknown (tsStgStackProv s)
      , tsStgStackKind =
          IM.insert off KindScalar (tsStgStackKind s)
      }

-- | Get the taint of a register.
getTaint :: Reg -> TaintState -> Taint
getTaint r st = Map.findWithDefault Unknown r (tsRegs st)

-- | Get the provenance of a register.
getProvenance :: Reg -> TaintState -> Provenance
getProvenance r st =
  Map.findWithDefault ProvUnknown r (tsProv st)

-- | Get the kind of a register.
getKind :: Reg -> TaintState -> RegKind
getKind r st =
  Map.findWithDefault KindUnknown r (tsKind st)

-- | Analyze a single line, updating taint state.
analyzeLine :: RuntimeConfig -> Line -> TaintState
            -> TaintState
analyzeLine rt l st = case lineInstr l of
  Nothing    -> st
  Just instr -> transfer rt instr st

-- | Analyze a basic block, threading taint state through.
analyzeBlock :: RuntimeConfig -> [Line] -> TaintState
             -> TaintState
analyzeBlock rt lns st =
  foldl' (flip (analyzeLine rt)) st lns

-- | Transfer function for taint analysis.
transfer :: RuntimeConfig -> Instr -> TaintState
         -> TaintState
transfer rt instr st = case instr of
  -- Move: destination gets source taint, provenance, and kind
  Mov dst op ->
    setTaintProvKind dst (operandTaint op st)
      (operandProv op st) (operandKind op st) st
  Movz dst _ _ ->
    setTaintProvKind dst Public ProvPublic KindScalar st
  Movk _ _ _ -> st
  Movn dst _ _ ->
    setTaintProvKind dst Public ProvPublic KindScalar st

  -- Arithmetic
  Add dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
        k = pointerArithKind r1 op st
    in  updateWithSecStackShiftAdd rt dst r1 op t p k st
  Sub dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
        k = pointerArithKind r1 op st
    in  updateWithSecStackShiftSub rt dst r1 op t p k st
  Adds dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
        k = pointerArithKind r1 op st
    in  updateWithSecStackShiftAdd rt dst r1 op t p k st
  Subs dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
        k = pointerArithKind r1 op st
    in  updateWithSecStackShiftSub rt dst r1 op t p k st
  Adc dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Adcs dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Sbc dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Neg dst op ->
    setTaintProvKind dst (operandTaint op st)
      (operandProv op st) KindScalar st
  Negs dst op ->
    setTaintProvKind dst (operandTaint op st)
      (operandProv op st) KindScalar st
  Mul dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Mneg dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Madd dst r1 r2 r3 ->
    let t = join3 (getTaint r1 st) (getTaint r2 st)
              (getTaint r3 st)
        p = provJoin3 (getProvenance r1 st)
              (getProvenance r2 st)
              (getProvenance r3 st)
    in  setTaintProvKind dst t p KindScalar st
  Msub dst r1 r2 r3 ->
    let t = join3 (getTaint r1 st) (getTaint r2 st)
              (getTaint r3 st)
        p = provJoin3 (getProvenance r1 st)
              (getProvenance r2 st)
              (getProvenance r3 st)
    in  setTaintProvKind dst t p KindScalar st
  Umulh dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Smulh dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Udiv dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Sdiv dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st

  -- Logical: special case for pointer untagging
  And dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
        srcProv = getProvenance r1 st
        srcKind = getKind r1 st
        isUntag = isPointerUntagMask rt op
        p' = if isUntag && srcProv == ProvPublic
             then ProvPublic else p
        k  = if isUntag && srcKind == KindPtr
             then KindPtr else KindScalar
    in  setTaintProvKind dst t p' k st
  Orr dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Eor dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Bic dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Mvn dst op ->
    setTaintProvKind dst (operandTaint op st)
      (operandProv op st) KindScalar st
  Tst _ _ -> st

  -- Shifts: result is scalar
  Lsl dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Lsr dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Asr dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st
  Ror dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st)
              (operandProv op st)
    in  setTaintProvKind dst t p KindScalar st

  -- Bit manipulation: result is scalar
  Ubfx dst r1 _ _ ->
    setTaintProvKind dst (getTaint r1 st)
      (getProvenance r1 st) KindScalar st
  Sbfx dst r1 _ _ ->
    setTaintProvKind dst (getTaint r1 st)
      (getProvenance r1 st) KindScalar st
  Bfi dst r1 _ _ ->
    let t = join2 (getTaint dst st) (getTaint r1 st)
        p = provJoin2 (getProvenance dst st)
              (getProvenance r1 st)
    in  setTaintProvKind dst t p KindScalar st
  Extr dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st

  -- Address generation
  Adr dst _ ->
    setTaintProvKind dst Public ProvPublic KindPtr st
  Adrp dst _ ->
    setTaintProvKind dst Public ProvPublic KindPtr st

  -- Loads
  Ldr dst addr -> loadFromStack rt dst addr st
  Ldrb dst addr -> loadFromStack rt dst addr st
  Ldrh dst addr -> loadFromStack rt dst addr st
  Ldrsb dst addr -> loadFromStack rt dst addr st
  Ldrsh dst addr -> loadFromStack rt dst addr st
  Ldrsw dst addr -> loadFromStack rt dst addr st
  Ldur dst addr -> loadFromStack rt dst addr st
  Ldp dst1 dst2 addr ->
    loadPairFromStack rt dst1 dst2 addr st

  -- Stores
  Str src addr -> storeToStack rt src addr st
  Strb src addr -> storeToStack rt src addr st
  Strh src addr -> storeToStack rt src addr st
  Stur src addr -> storeToStack rt src addr st
  Stp src1 src2 addr ->
    storePairToStack rt src1 src2 addr st

  -- Acquire/release loads
  Ldar dst addr -> loadFromStack rt dst addr st
  Ldarb dst addr -> loadFromStack rt dst addr st
  Ldarh dst addr -> loadFromStack rt dst addr st

  -- Release stores
  Stlr src addr -> storeToStack rt src addr st
  Stlrb src addr -> storeToStack rt src addr st
  Stlrh src addr -> storeToStack rt src addr st

  -- Exclusive loads
  Ldxr dst addr -> loadFromStack rt dst addr st
  Ldxrb dst addr -> loadFromStack rt dst addr st
  Ldxrh dst addr -> loadFromStack rt dst addr st

  -- Exclusive stores
  Stxr status src addr ->
    let st' = storeToStack rt src addr st
    in  setTaintProvKind status Public ProvPublic
          KindScalar st'
  Stxrb status src addr ->
    let st' = storeToStack rt src addr st
    in  setTaintProvKind status Public ProvPublic
          KindScalar st'
  Stxrh status src addr ->
    let st' = storeToStack rt src addr st
    in  setTaintProvKind status Public ProvPublic
          KindScalar st'

  -- Acquire-exclusive loads
  Ldaxr dst addr -> loadFromStack rt dst addr st
  Ldaxrb dst addr -> loadFromStack rt dst addr st
  Ldaxrh dst addr -> loadFromStack rt dst addr st

  -- Release-exclusive stores
  Stlxr status src addr ->
    let st' = storeToStack rt src addr st
    in  setTaintProvKind status Public ProvPublic
          KindScalar st'
  Stlxrb status src addr ->
    let st' = storeToStack rt src addr st
    in  setTaintProvKind status Public ProvPublic
          KindScalar st'
  Stlxrh status src addr ->
    let st' = storeToStack rt src addr st
    in  setTaintProvKind status Public ProvPublic
          KindScalar st'

  -- Conditionals
  Cmp _ _ -> st
  Cmn _ _ -> st
  Csel dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
        k = joinKind (getKind r1 st) (getKind r2 st)
    in  setTaintProvKind dst t p k st
  Csinc dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Csinv dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Csneg dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st)
              (getProvenance r2 st)
    in  setTaintProvKind dst t p KindScalar st
  Cset dst _ ->
    setTaintProvKind dst Public ProvPublic KindScalar st
  Cinc dst r1 _ ->
    setTaintProvKind dst (getTaint r1 st)
      (getProvenance r1 st) KindScalar st

  -- Branches
  B _ -> st
  BCond _ _ -> st
  Bl _ -> invalidateCallerSaved st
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

  -- Unknown instruction
  Other _ _ -> st

-- | Set taint for a register.
setTaint :: Reg -> Taint -> TaintState -> TaintState
setTaint r t st = st { tsRegs = Map.insert r t (tsRegs st) }

-- | Set both taint and provenance for a register.
setTaintProv :: Reg -> Taint -> Provenance -> TaintState
             -> TaintState
setTaintProv r t p st = st
  { tsRegs = Map.insert r t (tsRegs st)
  , tsProv = Map.insert r p (tsProv st)
  }

-- | Set taint, provenance, and kind for a register.
setTaintProvKind :: Reg -> Taint -> Provenance -> RegKind
                 -> TaintState -> TaintState
setTaintProvKind r t p k st = st
  { tsRegs = Map.insert r t (tsRegs st)
  , tsProv = Map.insert r p (tsProv st)
  , tsKind = Map.insert r k (tsKind st)
  , tsHeapSlots = Map.filterWithKey
      (\(base, _) _ -> base /= r) (tsHeapSlots st)
  }

-- | Set taint for a loaded value from the heap bucket.
setTaintLoadHeap :: RuntimeConfig -> Reg -> TaintState
                 -> TaintState
setTaintLoadHeap rt dst st
  | isPublicRoot rt dst =
      setTaintProvKind dst Public ProvPublic KindPtr st
  | otherwise =
      setTaintProvKind dst (tsHeapTaint st) (tsHeapProv st)
        (tsHeapKind st) st

-- | Set taint for a loaded value from a refined heap slot.
setTaintLoadHeapSlot :: RuntimeConfig -> Reg -> Reg -> Int
                     -> TaintState -> TaintState
setTaintLoadHeapSlot rt dst base off st
  | isPublicRoot rt dst =
      setTaintProvKind dst Public ProvPublic KindPtr st
  | otherwise = case getHeapSlot base off st of
      Just (t, p, k) -> setTaintProvKind dst t p k st
      Nothing -> setTaintProvKind dst (tsHeapTaint st)
                   (tsHeapProv st) (tsHeapKind st) st

-- | Set taint for a loaded value from a known stack slot.
setTaintLoadStack :: RuntimeConfig -> Reg -> Int
                  -> TaintState -> TaintState
setTaintLoadStack rt dst offset st
  | isPublicRoot rt dst =
      setTaintProvKind dst Public ProvPublic KindPtr st
  | otherwise =
      let taint = IM.findWithDefault Unknown offset
                    (tsStack st)
          prov  = IM.findWithDefault ProvUnknown offset
                    (tsStackProv st)
          kind  = IM.findWithDefault KindUnknown offset
                    (tsStackKind st)
      in  setTaintProvKind dst taint prov kind st

-- | Store taint, provenance, and kind to a stack slot.
setStackTaintProvKind :: Int -> Taint -> Provenance
                      -> RegKind -> TaintState -> TaintState
setStackTaintProvKind offset t p k st = st
  { tsStack     = IM.insert offset t (tsStack st)
  , tsStackProv = IM.insert offset p (tsStackProv st)
  , tsStackKind = IM.insert offset k (tsStackKind st)
  }

-- | Clear all stack slot taints (when SP is modified).
clearStackMap :: TaintState -> TaintState
clearStackMap st = st
  { tsStack = IM.empty
  , tsStackProv = IM.empty
  , tsStackKind = IM.empty
  }

-- | Store taint to a secondary stack slot.
setSecStackTaintProvKind :: Int -> Taint -> Provenance
                         -> RegKind -> TaintState
                         -> TaintState
setSecStackTaintProvKind offset t p k st = st
  { tsStgStack     = IM.insert offset t (tsStgStack st)
  , tsStgStackProv = IM.insert offset p
                       (tsStgStackProv st)
  , tsStgStackKind = IM.insert offset k
                       (tsStgStackKind st)
  }

-- | Clear all secondary stack slot taints.
clearSecStackMap :: TaintState -> TaintState
clearSecStackMap st = st
  { tsStgStack = IM.empty
  , tsStgStackProv = IM.empty
  , tsStgStackKind = IM.empty
  }

-- | Shift all secondary stack slot offsets by a signed delta.
shiftSecStackMap :: Int -> TaintState -> TaintState
shiftSecStackMap delta st
  | delta == 0 = st
  | otherwise = st
      { tsStgStack     = shiftIM (tsStgStack st)
      , tsStgStackProv = shiftIM (tsStgStackProv st)
      , tsStgStackKind = shiftIM (tsStgStackKind st)
      }
  where
    shiftIM im =
      IM.fromList [(k + delta, v) | (k, v) <- IM.toList im]

-- | Join taint into the heap bucket.
joinHeapBucket :: Taint -> Provenance -> RegKind
               -> TaintState -> TaintState
joinHeapBucket t p k st = st
  { tsHeapTaint = joinTaint (tsHeapTaint st) t
  , tsHeapProv  = joinProvenance (tsHeapProv st) p
  , tsHeapKind  = joinKind (tsHeapKind st) k
  }

-- | Check if a register is a public pointer for refined heap.
isPublicPointer :: Reg -> TaintState -> Bool
isPublicPointer r st =
  getKind r st == KindPtr && getProvenance r st == ProvPublic

-- | Check if a register is a pointer to secret data.
isSecretDataPointer :: Reg -> TaintState -> Bool
isSecretDataPointer r st =
  getTaint r st == Public &&
  getKind r st == KindPtr &&
  getProvenance r st == ProvSecretData

-- | Set a heap slot for a (base, offset) pair.
setHeapSlot :: Reg -> Int -> Taint -> Provenance
            -> RegKind -> TaintState -> TaintState
setHeapSlot base off t p k st = st
  { tsHeapSlots = Map.insert (base, off) (t, p, k)
                    (tsHeapSlots st) }

-- | Get a heap slot for a (base, offset) pair.
getHeapSlot :: Reg -> Int -> TaintState
            -> Maybe (Taint, Provenance, RegKind)
getHeapSlot base off st =
  Map.lookup (base, off) (tsHeapSlots st)

-- | Set taint for a loaded value from a secondary stack slot.
setTaintLoadSecStack :: RuntimeConfig -> Reg -> Int
                     -> TaintState -> TaintState
setTaintLoadSecStack rt dst offset st
  | isPublicRoot rt dst =
      setTaintProvKind dst Public ProvPublic KindPtr st
  | otherwise =
      let (defT, defP, defK) = if tsAssumeStgPublic st
            then (Public, ProvPublic, KindPtr)
            else (Unknown, ProvUnknown, KindUnknown)
          taint = IM.findWithDefault defT offset
                    (tsStgStack st)
          prov  = IM.findWithDefault defP offset
                    (tsStgStackProv st)
          kind  = IM.findWithDefault defK offset
                    (tsStgStackKind st)
      in  setTaintProvKind dst taint prov kind st

-- | Update for Add, shifting secondary stack map when
-- base += imm.
updateWithSecStackShiftAdd
  :: RuntimeConfig -> Reg -> Reg -> Operand
  -> Taint -> Provenance -> RegKind -> TaintState
  -> TaintState
updateWithSecStackShiftAdd rt dst r1 op t p k st
  | dst == SP =
      clearStackMap (setTaintProvKind dst t p k st)
  | isSecStackBase rt dst, r1 == dst, OpImm imm <- op =
      let delta = negate (fromInteger imm)
      in  shiftSecStackMap delta
            (setTaintProvKind dst t p k st)
  | isSecStackBase rt dst =
      clearSecStackMap (setTaintProvKind dst t p k st)
  | otherwise = setTaintProvKind dst t p k st

-- | Update for Sub, shifting secondary stack map when
-- base -= imm.
updateWithSecStackShiftSub
  :: RuntimeConfig -> Reg -> Reg -> Operand
  -> Taint -> Provenance -> RegKind -> TaintState
  -> TaintState
updateWithSecStackShiftSub rt dst r1 op t p k st
  | dst == SP =
      clearStackMap (setTaintProvKind dst t p k st)
  | isSecStackBase rt dst, r1 == dst, OpImm imm <- op =
      let delta = fromInteger imm
      in  shiftSecStackMap delta
            (setTaintProvKind dst t p k st)
  | isSecStackBase rt dst =
      clearSecStackMap (setTaintProvKind dst t p k st)
  | otherwise = setTaintProvKind dst t p k st

-- | Track a store to stack if address matches SP or
-- secondary stack base.
storeToStack :: RuntimeConfig -> Reg -> AddrMode
             -> TaintState -> TaintState
storeToStack rt src addr st = case addr of
  -- Hardware stack (SP)
  BaseImm SP imm ->
    let off = fromInteger imm
        t = getTaint src st
        p = getProvenance src st
        k = getKind src st
    in  setStackTaintProvKind off t p k st
  PreIndex SP imm ->
    let off = fromInteger imm
        t = getTaint src st
        p = getProvenance src st
        k = getKind src st
        st' = setStackTaintProvKind off t p k st
    in  clearStackMap st'
  PostIndex SP _ ->
    let t = getTaint src st
        p = getProvenance src st
        k = getKind src st
        st' = setStackTaintProvKind 0 t p k st
    in  clearStackMap st'
  -- Secondary stack
  BaseImm base imm | isSecStackBase rt base ->
    let off = fromInteger imm
        t = getTaint src st
        p = getProvenance src st
        k = getKind src st
    in  setSecStackTaintProvKind off t p k st
  PreIndex base imm | isSecStackBase rt base ->
    let off = fromInteger imm
        t = getTaint src st
        p = getProvenance src st
        k = getKind src st
        delta = negate (fromInteger imm)
        st' = setSecStackTaintProvKind off t p k st
    in  shiftSecStackMap delta st'
  PostIndex base imm | isSecStackBase rt base ->
    let t = getTaint src st
        p = getProvenance src st
        k = getKind src st
        delta = negate (fromInteger imm)
        st' = setSecStackTaintProvKind 0 t p k st
    in  shiftSecStackMap delta st'
  -- Refined heap slot
  BaseImm base imm | isPublicPointer base st ->
    let off = fromInteger imm
        t = getTaint src st
        p = getProvenance src st
        k = getKind src st
    in  setHeapSlot base off t p k
          (joinHeapBucket t p k st)
  -- Other non-stack stores
  _ -> let t = getTaint src st
           p = getProvenance src st
           k = getKind src st
       in  joinHeapBucket t p k st

-- | Track a store pair to stack.
storePairToStack :: RuntimeConfig -> Reg -> Reg -> AddrMode
                 -> TaintState -> TaintState
storePairToStack rt src1 src2 addr st = case addr of
  -- Hardware stack (SP)
  BaseImm SP imm ->
    let off = fromInteger imm
        t1 = getTaint src1 st; p1 = getProvenance src1 st
        k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st
        k2 = getKind src2 st
    in  setStackTaintProvKind off t1 p1 k1
          (setStackTaintProvKind (off + 8) t2 p2 k2 st)
  PreIndex SP imm ->
    let off = fromInteger imm
        t1 = getTaint src1 st; p1 = getProvenance src1 st
        k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st
        k2 = getKind src2 st
        st' = setStackTaintProvKind off t1 p1 k1
                (setStackTaintProvKind (off+8) t2 p2 k2 st)
    in  clearStackMap st'
  PostIndex SP _ ->
    let t1 = getTaint src1 st; p1 = getProvenance src1 st
        k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st
        k2 = getKind src2 st
        st' = setStackTaintProvKind 0 t1 p1 k1
                (setStackTaintProvKind 8 t2 p2 k2 st)
    in  clearStackMap st'
  -- Secondary stack
  BaseImm base imm | isSecStackBase rt base ->
    let off = fromInteger imm
        t1 = getTaint src1 st; p1 = getProvenance src1 st
        k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st
        k2 = getKind src2 st
    in  setSecStackTaintProvKind off t1 p1 k1
          (setSecStackTaintProvKind (off+8) t2 p2 k2 st)
  PreIndex base imm | isSecStackBase rt base ->
    let off = fromInteger imm
        t1 = getTaint src1 st; p1 = getProvenance src1 st
        k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st
        k2 = getKind src2 st
        delta = negate (fromInteger imm)
        st' = setSecStackTaintProvKind off t1 p1 k1
                (setSecStackTaintProvKind (off+8) t2 p2 k2 st)
    in  shiftSecStackMap delta st'
  PostIndex base imm | isSecStackBase rt base ->
    let t1 = getTaint src1 st; p1 = getProvenance src1 st
        k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st
        k2 = getKind src2 st
        delta = negate (fromInteger imm)
        st' = setSecStackTaintProvKind 0 t1 p1 k1
                (setSecStackTaintProvKind 8 t2 p2 k2 st)
    in  shiftSecStackMap delta st'
  -- Refined heap slot
  BaseImm base imm | isPublicPointer base st ->
    let off = fromInteger imm
        t1 = getTaint src1 st; p1 = getProvenance src1 st
        k1 = getKind src1 st
        t2 = getTaint src2 st; p2 = getProvenance src2 st
        k2 = getKind src2 st
        st1 = setHeapSlot base off t1 p1 k1 st
        st2 = setHeapSlot base (off+8) t2 p2 k2 st1
    in  joinHeapBucket t1 p1 k1
          (joinHeapBucket t2 p2 k2 st2)
  -- Other non-stack stores
  _ -> let t1 = getTaint src1 st; p1 = getProvenance src1 st
           k1 = getKind src1 st
           t2 = getTaint src2 st; p2 = getProvenance src2 st
           k2 = getKind src2 st
       in  joinHeapBucket t1 p1 k1
             (joinHeapBucket t2 p2 k2 st)

-- | Load from memory, handling SP, secondary stack,
-- GOT entries, secret pointers, and heap.
loadFromStack :: RuntimeConfig -> Reg -> AddrMode
              -> TaintState -> TaintState
loadFromStack rt dst addr st = case addr of
  -- Hardware stack (SP)
  BaseImm SP imm ->
    setTaintLoadStack rt dst (fromInteger imm) st
  PreIndex SP imm ->
    clearStackMap
      (setTaintLoadStack rt dst (fromInteger imm) st)
  PostIndex SP imm ->
    clearStackMap
      (setTaintLoadStack rt dst (fromInteger imm) st)
  -- Secondary stack
  BaseImm base imm | isSecStackBase rt base ->
    setTaintLoadSecStack rt dst (fromInteger imm) st
  PreIndex base imm | isSecStackBase rt base ->
    let delta = negate (fromInteger imm)
    in  shiftSecStackMap delta
          (setTaintLoadSecStack rt dst (fromInteger imm) st)
  PostIndex base imm | isSecStackBase rt base ->
    let delta = negate (fromInteger imm)
    in  shiftSecStackMap delta
          (setTaintLoadSecStack rt dst (fromInteger imm) st)
  -- Symbol/literal loads
  BaseSymbol _ _ ->
    setTaintProv dst Public ProvPublic st
  Literal _ ->
    setTaintProv dst Public ProvPublic st
  -- Secret data pointer: [base, #imm]
  BaseImm base _imm | isSecretDataPointer base st ->
    setTaintProvKind dst Secret ProvUnknown KindScalar st
  -- Refined heap slot
  BaseImm base imm | isPublicPointer base st ->
    setTaintLoadHeapSlot rt dst base (fromInteger imm) st
  -- Secret data pointer with register offset
  BaseReg base _idx | isSecretDataPointer base st ->
    setTaintProvKind dst Secret ProvUnknown KindScalar st
  BaseRegShift base _idx _shift
    | isSecretDataPointer base st ->
      setTaintProvKind dst Secret ProvUnknown KindScalar st
  BaseRegExtend base _idx _ext
    | isSecretDataPointer base st ->
      setTaintProvKind dst Secret ProvUnknown KindScalar st
  -- Other loads: coarse heap bucket
  _ -> setTaintLoadHeap rt dst st

-- | Load pair from stack.
loadPairFromStack :: RuntimeConfig -> Reg -> Reg
                  -> AddrMode -> TaintState -> TaintState
loadPairFromStack rt dst1 dst2 addr st = case addr of
  -- Hardware stack (SP)
  BaseImm SP imm ->
    let off = fromInteger imm
    in  setTaintLoadStack rt dst1 off
          (setTaintLoadStack rt dst2 (off + 8) st)
  PreIndex SP imm ->
    let off = fromInteger imm
        st' = setTaintLoadStack rt dst1 off
                (setTaintLoadStack rt dst2 (off + 8) st)
    in  clearStackMap st'
  PostIndex SP imm ->
    let off = fromInteger imm
        st' = setTaintLoadStack rt dst1 off
                (setTaintLoadStack rt dst2 (off + 8) st)
    in  clearStackMap st'
  -- Secondary stack
  BaseImm base imm | isSecStackBase rt base ->
    let off = fromInteger imm
    in  setTaintLoadSecStack rt dst1 off
          (setTaintLoadSecStack rt dst2 (off + 8) st)
  PreIndex base imm | isSecStackBase rt base ->
    let off = fromInteger imm
        delta = negate (fromInteger imm)
        st' = setTaintLoadSecStack rt dst1 off
                (setTaintLoadSecStack rt dst2 (off+8) st)
    in  shiftSecStackMap delta st'
  PostIndex base imm | isSecStackBase rt base ->
    let off = fromInteger imm
        delta = negate (fromInteger imm)
        st' = setTaintLoadSecStack rt dst1 off
                (setTaintLoadSecStack rt dst2 (off+8) st)
    in  shiftSecStackMap delta st'
  -- Secret data pointer
  BaseImm base _imm | isSecretDataPointer base st ->
    setTaintProvKind dst1 Secret ProvUnknown KindScalar
      (setTaintProvKind dst2 Secret ProvUnknown
         KindScalar st)
  -- Refined heap slot
  BaseImm base imm | isPublicPointer base st ->
    let off = fromInteger imm
    in  setTaintLoadHeapSlot rt dst1 base off
          (setTaintLoadHeapSlot rt dst2 base (off+8) st)
  -- Other loads: coarse heap bucket
  _ -> setTaintLoadHeap rt dst1
         (setTaintLoadHeap rt dst2 st)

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
  OpAddr _          -> ProvUnknown

-- | Get kind of an operand.
operandKind :: Operand -> TaintState -> RegKind
operandKind op st = case op of
  OpReg r           -> getKind r st
  OpImm _           -> KindScalar
  OpShiftedReg r _  -> getKind r st
  OpExtendedReg r _ -> getKind r st
  OpLabel _         -> KindPtr
  OpAddr _          -> KindUnknown

-- | Compute kind for pointer arithmetic.
pointerArithKind :: Reg -> Operand -> TaintState -> RegKind
pointerArithKind base op st =
  case op of
    OpImm _ | getKind base st == KindPtr -> KindPtr
    _                                    -> KindScalar

-- | Check if operand is a pointer-untagging mask.
isPointerUntagMask :: RuntimeConfig -> Operand -> Bool
isPointerUntagMask rt (OpImm imm) =
  imm `elem` rtUntagMasks rt
isPointerUntagMask _ _ = False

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
provJoin3 :: Provenance -> Provenance -> Provenance
          -> Provenance
provJoin3 a b c = joinProvenance a (joinProvenance b c)

-- | Invalidate caller-saved registers after a call.
invalidateCallerSaved :: TaintState -> TaintState
invalidateCallerSaved st = st
  { tsRegs = foldr (\r -> Map.insert r Unknown)
               (tsRegs st) callerSaved
  , tsProv = foldr (\r -> Map.insert r ProvUnknown)
               (tsProv st) callerSaved
  , tsKind = foldr (\r -> Map.insert r KindUnknown)
               (tsKind st) callerSaved
  }
  where
    callerSaved =
      [ X0, X1, X2, X3, X4, X5, X6, X7
      , X8, X9, X10, X11, X12, X13, X14, X15
      , X16, X17
      ]

-- | Join two taint states (element-wise join).
joinTaintState :: TaintState -> TaintState -> TaintState
joinTaintState a b = TaintState
  { tsRegs = Map.unionWith joinTaint
      (tsRegs a) (tsRegs b)
  , tsStack = IM.unionWith joinTaint
      (tsStack a) (tsStack b)
  , tsProv = Map.unionWith joinProvenance
      (tsProv a) (tsProv b)
  , tsStackProv = IM.unionWith joinProvenance
      (tsStackProv a) (tsStackProv b)
  , tsKind = Map.unionWith joinKind
      (tsKind a) (tsKind b)
  , tsStackKind = IM.unionWith joinKind
      (tsStackKind a) (tsStackKind b)
  , tsStgStack = IM.unionWith joinTaint
      (tsStgStack a) (tsStgStack b)
  , tsStgStackProv = IM.unionWith joinProvenance
      (tsStgStackProv a) (tsStgStackProv b)
  , tsStgStackKind = IM.unionWith joinKind
      (tsStgStackKind a) (tsStgStackKind b)
  , tsHeapTaint = joinTaint
      (tsHeapTaint a) (tsHeapTaint b)
  , tsHeapProv = joinProvenance
      (tsHeapProv a) (tsHeapProv b)
  , tsHeapKind = joinKind
      (tsHeapKind a) (tsHeapKind b)
  , tsHeapSlots = Map.unionWith joinSlot
      (tsHeapSlots a) (tsHeapSlots b)
  , tsAssumeStgPublic =
      let l = tsAssumeStgPublic a
          r = tsAssumeStgPublic b
      in  if l == r then l
          else error
            "joinTaintState: mismatched tsAssumeStgPublic"
  }
  where
    joinSlot (t1, p1, k1) (t2, p2, k2) =
      (joinTaint t1 t2, joinProvenance p1 p2,
       joinKind k1 k2)

-- | Run forward dataflow analysis over a CFG.
runDataflow :: RuntimeConfig -> CFG -> IntMap TaintState
runDataflow rt cfg
  | nBlocks == 0 = IM.empty
  | otherwise = go initWorklist initIn initOut
  where
    nBlocks = cfgBlockCount cfg
    baseState = initTaintState rt
    emptyState = emptyTaintStateWith
      (tsAssumeStgPublic baseState)

    initIn = IM.fromList
      [(i, baseState) | i <- [0..nBlocks-1]]
    initOut = IM.empty
    initWorklist = IS.fromList [0..nBlocks-1]

    go :: IntSet -> IntMap TaintState
       -> IntMap TaintState -> IntMap TaintState
    go worklist inStates outStates
      | IS.null worklist = inStates
      | otherwise =
          let (idx, worklist') = IS.deleteFindMin worklist
              bb = indexBlock cfg idx
              inState = IM.findWithDefault baseState
                          idx inStates
              outState = analyzeBlock rt (bbLines bb)
                           inState
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState
                             outStates
              succs = blockSuccessors cfg idx
              (worklist'', inStates') = if changed
                then propagateToSuccs succs outState
                       worklist' inStates
                else (worklist', inStates)
          in  go worklist'' inStates' outStates'

    propagateToSuccs [] _ wl ins = (wl, ins)
    propagateToSuccs (s:ss) out wl ins =
      let oldIn = IM.findWithDefault emptyState s ins
          newIn = joinTaintState oldIn out
          changed = oldIn /= newIn
          ins' = IM.insert s newIn ins
          wl' = if changed then IS.insert s wl else wl
      in  propagateToSuccs ss out wl' ins'

-- -------------------------------------------------------------
-- Function summaries for inter-procedural analysis

-- | Function summary: taint state at return.
newtype FuncSummary = FuncSummary
  { summaryState :: TaintState }
  deriving (Eq, Show)

-- | Initial summary with configurable secondary stack assumption.
initSummaryWith :: Bool -> FuncSummary
initSummaryWith assumeStgPublic = FuncSummary $ TaintState
  { tsRegs = Map.fromList
      [(r, Unknown) | r <- callerSavedRegs]
  , tsStack           = IM.empty
  , tsProv = Map.fromList
      [(r, ProvUnknown) | r <- callerSavedRegs]
  , tsStackProv       = IM.empty
  , tsKind = Map.fromList
      [(r, KindUnknown) | r <- callerSavedRegs]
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

-- | Initial conservative summary.
initSummary :: RuntimeConfig -> FuncSummary
initSummary rt = initSummaryWith assumeStg
  where
    assumeStg = case rtSecondaryStack rt of
      Nothing -> False
      Just ss -> ssAssumePublic ss

-- | Caller-saved registers per AArch64 ABI.
callerSavedRegs :: [Reg]
callerSavedRegs =
  [ X0, X1, X2, X3, X4, X5, X6, X7
  , X8, X9, X10, X11, X12, X13, X14, X15
  , X16, X17
  ]

-- | Join two summaries.
joinSummary :: FuncSummary -> FuncSummary -> FuncSummary
joinSummary (FuncSummary a) (FuncSummary b) =
  FuncSummary (joinTaintState a b)

-- | Apply a function summary at a call site.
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
    applyReg r s =
      Map.insert r
        (Map.findWithDefault Unknown r summRegs) s
    applyProv r s =
      Map.insert r
        (Map.findWithDefault ProvUnknown r summProv) s
    applyKind r s =
      Map.insert r
        (Map.findWithDefault KindUnknown r summKind) s

-- | Run dataflow for a single function.
runFunctionDataflow :: RuntimeConfig -> CFG -> [Int]
                    -> Map Text FuncSummary -> TaintState
runFunctionDataflow rt cfg blockIndices summaries =
  let inStates = runFunctionBlocks rt cfg blockIndices
                   summaries
      baseState = initTaintState rt
      returnOuts =
        [ analyzeBlockWithSummaries rt bb inState
            summaries
        | i <- blockIndices
        , let bb = indexBlock cfg i
              inState = IM.findWithDefault baseState i
                          inStates
        , endsWithRet bb
        ]
  in  case returnOuts of
        []     -> baseState
        (o:os) -> foldl' joinTaintState o os

-- | Check if block ends with a return.
endsWithRet :: BasicBlock -> Bool
endsWithRet bb = case bbLines bb of
  [] -> False
  ls -> case lineInstr (last ls) of
    Just (Ret _) -> True
    _            -> False

-- | Run dataflow on a subset of blocks (one function).
runFunctionBlocks :: RuntimeConfig -> CFG -> [Int]
                  -> Map Text FuncSummary
                  -> IntMap TaintState
runFunctionBlocks _ _ [] _ = IM.empty
runFunctionBlocks rt cfg (entryIdx:rest) summaries =
  go initWorklist initIn IM.empty
  where
    blockSet = IS.fromList (entryIdx:rest)
    baseState = initTaintState rt
    emptyState = emptyTaintStateWith
      (tsAssumeStgPublic baseState)

    initIn = IM.singleton entryIdx baseState
    initWorklist = IS.singleton entryIdx

    go wl inStates outStates
      | IS.null wl = inStates
      | otherwise =
          let (idx, wl') = IS.deleteFindMin wl
              bb = indexBlock cfg idx
              inState = IM.findWithDefault baseState
                          idx inStates
              outState = analyzeBlockWithSummaries rt bb
                           inState summaries
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState
                             outStates
              succs = filter (`IS.member` blockSet)
                        (blockSuccessors cfg idx)
              (wl'', inStates') = if changed
                then propagate succs outState wl' inStates
                else (wl', inStates)
          in  go wl'' inStates' outStates'

    propagate [] _ wl ins = (wl, ins)
    propagate (s:ss) out wl ins =
      let oldIn = IM.findWithDefault emptyState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn
                then IS.insert s wl else wl
      in  propagate ss out wl' ins'

-- | Analyze a block with call summaries.
analyzeBlockWithSummaries :: RuntimeConfig -> BasicBlock
                          -> TaintState
                          -> Map Text FuncSummary
                          -> TaintState
analyzeBlockWithSummaries rt bb st0 summaries =
  foldl' go st0 (bbLines bb)
  where
    go st l = case lineInstr l of
      Nothing -> st
      Just instr ->
        transferWithSummary rt instr st summaries

-- | Transfer with summary application for calls.
transferWithSummary :: RuntimeConfig -> Instr -> TaintState
                    -> Map Text FuncSummary -> TaintState
transferWithSummary rt instr st summaries = case instr of
  Bl target ->
    case Map.lookup target summaries of
      Just summ -> applySummary summ st
      Nothing   -> invalidateCallerSaved st
  Blr _ -> invalidateCallerSaved st
  B target
    | isFunctionLabel rt target ->
        case Map.lookup target summaries of
          Just _  -> st  -- In-file: CFG edge propagates
          Nothing -> invalidateCallerSaved st
  Br _ -> invalidateCallerSaved st
  _ -> transfer rt instr st

-- | Run inter-procedural fixpoint analysis.
runInterProc :: RuntimeConfig -> CFG
             -> Map Text FuncSummary
runInterProc rt cfg = go initSummaries (Set.fromList funcs)
  where
    funcs = functionLabels cfg
    baseSummary = initSummary rt
    initSummaries = Map.fromList
      [(f, baseSummary) | f <- funcs]

    funcBlocksCache = buildFunctionBlocksMap cfg
    callerMapCache = buildCallerMap rt cfg funcBlocksCache

    lookupBlocks f =
      Map.findWithDefault [] f funcBlocksCache
    lookupCallers f =
      Map.findWithDefault [] f callerMapCache

    go summaries worklist
      | Set.null worklist = summaries
      | otherwise =
          let (func, worklist') =
                Set.deleteFindMin worklist
              blockIdxs = lookupBlocks func
              outState = runFunctionDataflow rt cfg
                           blockIdxs summaries
              newSumm = FuncSummary outState
              oldSumm = Map.findWithDefault baseSummary
                          func summaries
              changed = newSumm /= oldSumm
              summaries' = Map.insert func newSumm
                             summaries
              callers = lookupCallers func
              worklist'' = if changed
                then foldr Set.insert worklist' callers
                else worklist'
          in  go summaries' worklist''

-- -------------------------------------------------------------
-- Config-aware dataflow analysis

-- | Run forward dataflow with taint config.
runDataflowWithConfig :: RuntimeConfig -> TaintConfig
                      -> CFG -> IntMap TaintState
runDataflowWithConfig rt tcfg cfg
  | nBlocks == 0 = IM.empty
  | otherwise = go initWorklist initIn IM.empty
  where
    nBlocks = cfgBlockCount cfg
    assumeStg = tcAssumeStgPublic tcfg
    baseState = initTaintStateWith rt assumeStg
    emptyState = emptyTaintStateWith assumeStg

    initIn = IM.fromList
      [ (i, entryState i (indexBlock cfg i))
      | i <- [0..nBlocks-1]
      ]

    entryState idx bb =
      case bbLabel bb of
        Nothing -> baseState
        Just lbl ->
          case functionBlocks cfg lbl of
            (entry:_) | entry == idx ->
              case Map.lookup lbl (tcPolicies tcfg) of
                Nothing -> baseState
                Just policy ->
                  seedArgs rt policy baseState
            _ -> baseState

    initWorklist = IS.fromList [0..nBlocks-1]

    go worklist inStates outStates
      | IS.null worklist = inStates
      | otherwise =
          let (idx, worklist') = IS.deleteFindMin worklist
              bb = indexBlock cfg idx
              inState = IM.findWithDefault baseState
                          idx inStates
              outState = analyzeBlock rt (bbLines bb)
                           inState
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState
                             outStates
              succs = blockSuccessors cfg idx
              (worklist'', inStates') = if changed
                then propagate succs outState
                       worklist' inStates
                else (worklist', inStates)
          in  go worklist'' inStates' outStates'

    propagate [] _ wl ins = (wl, ins)
    propagate (s:ss) out wl ins =
      let oldIn = IM.findWithDefault emptyState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn
                then IS.insert s wl else wl
      in  propagate ss out wl' ins'

-- | Run forward dataflow with taint config and summaries.
runDataflowWithConfigAndSummaries
  :: RuntimeConfig -> TaintConfig
  -> Map Text FuncSummary -> CFG -> IntMap TaintState
runDataflowWithConfigAndSummaries rt tcfg summaries cfg
  | nBlocks == 0 = IM.empty
  | otherwise = go initWorklist initIn IM.empty
  where
    nBlocks = cfgBlockCount cfg
    assumeStg = tcAssumeStgPublic tcfg
    baseState = initTaintStateWith rt assumeStg
    emptyState = emptyTaintStateWith assumeStg

    initIn = IM.fromList
      [ (i, entryState i (indexBlock cfg i))
      | i <- [0..nBlocks-1]
      ]

    entryState idx bb =
      case bbLabel bb of
        Nothing -> baseState
        Just lbl ->
          case functionBlocks cfg lbl of
            (entry:_) | entry == idx ->
              case Map.lookup lbl (tcPolicies tcfg) of
                Nothing -> baseState
                Just policy ->
                  seedArgs rt policy baseState
            _ -> baseState

    initWorklist = IS.fromList [0..nBlocks-1]

    go worklist inStates outStates
      | IS.null worklist = inStates
      | otherwise =
          let (idx, worklist') = IS.deleteFindMin worklist
              bb = indexBlock cfg idx
              inState = IM.findWithDefault baseState
                          idx inStates
              outState = analyzeBlockWithSummaries rt bb
                           inState summaries
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState
                             outStates
              succs = blockSuccessors cfg idx
              (worklist'', inStates') = if changed
                then propagateS succs outState
                       worklist' inStates
                else (worklist', inStates)
          in  go worklist'' inStates' outStates'

    propagateS [] _ wl ins = (wl, ins)
    propagateS (s:ss) out wl ins =
      let oldIn = IM.findWithDefault emptyState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn
                then IS.insert s wl else wl
      in  propagateS ss out wl' ins'

-- | Run inter-procedural analysis with taint config.
runInterProcWithConfig :: RuntimeConfig -> TaintConfig
                       -> CFG -> Map Text FuncSummary
runInterProcWithConfig rt tcfg cfg =
  go initSummaries (Set.fromList funcs)
  where
    funcs = functionLabels cfg
    assumeStg = tcAssumeStgPublic tcfg
    baseSummary = initSummaryWith assumeStg
    initSummaries = Map.fromList
      [(f, baseSummary) | f <- funcs]

    funcBlocksCache = buildFunctionBlocksMap cfg
    callerMapCache =
      buildCallerMap rt cfg funcBlocksCache

    lookupBlocks f =
      Map.findWithDefault [] f funcBlocksCache
    lookupCallers f =
      Map.findWithDefault [] f callerMapCache

    go summaries worklist
      | Set.null worklist = summaries
      | otherwise =
          let (func, worklist') =
                Set.deleteFindMin worklist
              blockIdxs = lookupBlocks func
              outState =
                runFunctionDataflowWithConfig rt tcfg cfg
                  func blockIdxs summaries
              newSumm = FuncSummary outState
              oldSumm = Map.findWithDefault baseSummary
                          func summaries
              changed = newSumm /= oldSumm
              summaries' = Map.insert func newSumm
                             summaries
              callers = lookupCallers func
              worklist'' = if changed
                then foldr Set.insert worklist' callers
                else worklist'
          in  go summaries' worklist''

-- | Run function dataflow with config-based entry seeding.
runFunctionDataflowWithConfig
  :: RuntimeConfig -> TaintConfig -> CFG -> Text -> [Int]
  -> Map Text FuncSummary -> TaintState
runFunctionDataflowWithConfig rt tcfg cfg funcName
  blockIndices summaries =
  let assumeStg = tcAssumeStgPublic tcfg
      baseEntry = initTaintStateWith rt assumeStg
      entryState =
        case Map.lookup funcName (tcPolicies tcfg) of
          Nothing -> baseEntry
          Just policy -> seedArgs rt policy baseEntry
      inStates = runFunctionBlocksWithEntry rt cfg
                   blockIndices summaries entryState
      returnOuts =
        [ analyzeBlockWithSummaries rt bb inState
            summaries
        | i <- blockIndices
        , let bb = indexBlock cfg i
              inState = IM.findWithDefault entryState i
                          inStates
        , endsWithRet bb
        ]
  in  case returnOuts of
        []     -> baseEntry
        (o:os) -> foldl' joinTaintState o os

-- | Run function blocks with a custom entry state.
runFunctionBlocksWithEntry :: RuntimeConfig -> CFG -> [Int]
                           -> Map Text FuncSummary
                           -> TaintState
                           -> IntMap TaintState
runFunctionBlocksWithEntry _ _ [] _ _ = IM.empty
runFunctionBlocksWithEntry rt cfg (entryIdx:rest)
  summaries entryState =
  go initWorklist initIn IM.empty
  where
    blockSet = IS.fromList (entryIdx:rest)
    emptyState = emptyTaintStateWith
      (tsAssumeStgPublic entryState)

    initIn = IM.singleton entryIdx entryState
    initWorklist = IS.singleton entryIdx

    go wl inStates outStates
      | IS.null wl = inStates
      | otherwise =
          let (idx, wl') = IS.deleteFindMin wl
              bb = indexBlock cfg idx
              inState = IM.findWithDefault entryState
                          idx inStates
              outState = analyzeBlockWithSummaries rt bb
                           inState summaries
              oldOut = IM.lookup idx outStates
              changed = oldOut /= Just outState
              outStates' = IM.insert idx outState
                             outStates
              succs = filter (`IS.member` blockSet)
                        (blockSuccessors cfg idx)
              (wl'', inStates') = if changed
                then propagate succs outState wl' inStates
                else (wl', inStates)
          in  go wl'' inStates' outStates'

    propagate [] _ wl ins = (wl, ins)
    propagate (s:ss) out wl ins =
      let oldIn = IM.findWithDefault emptyState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn
                then IS.insert s wl else wl
      in  propagate ss out wl' ins'
