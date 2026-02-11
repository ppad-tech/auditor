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
--
-- Uses SmallArray-backed register storage for efficient O(1) lookups.

module Audit.AArch64.Taint (
    TaintState
  , initTaintState
  , analyzeLine
  , analyzeBlock
  , getTaint
  , setTaint
  , getProvenance
  , publicRoots
  , joinTaintState
  , runDataflow
  , runDataflowWithConfig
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
  )
import Audit.AArch64.Types
  ( Reg(..), Instr(..), Line(..), Operand(..), AddrMode(..)
  , Taint(..), joinTaint, Provenance(..), joinProvenance
  , TaintConfig(..), ArgPolicy(..)
  , regIndex, regCount
  )
import Control.Monad.ST (runST)
import Data.Primitive.SmallArray
  ( SmallArray, indexSmallArray, newSmallArray, writeSmallArray
  , freezeSmallArray, thawSmallArray, sizeofSmallArray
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
-- Also tracks provenance for upgrading Unknown to Public when provable.
-- Uses SmallArray for O(1) register lookups (indexed by regIndex).
data TaintState = TaintState
  { tsRegs      :: !(SmallArray Taint)
    -- ^ Register taints (indexed by regIndex)
  , tsStack     :: !(IntMap Taint)
    -- ^ Stack slot taints (keyed by SP offset)
  , tsProv      :: !(SmallArray Provenance)
    -- ^ Register provenance (indexed by regIndex)
  , tsStackProv :: !(IntMap Provenance)
    -- ^ Stack slot provenance (keyed by SP offset)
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

-- | Empty taint state (all Bottom/ProvUnknown).
-- Bottom is the identity for join, representing "no information yet".
emptyTaintState :: TaintState
emptyTaintState = TaintState
  { tsRegs      = defaultTaintArray
  , tsStack     = IM.empty
  , tsProv      = defaultProvArray
  , tsStackProv = IM.empty
  }

-- | Default array with all Bottom taints (identity for join).
defaultTaintArray :: SmallArray Taint
defaultTaintArray = runST $ do
  arr <- newSmallArray regCount Bottom
  freezeSmallArray arr 0 regCount

-- | Default array with all ProvBottom provenances (identity for join).
defaultProvArray :: SmallArray Provenance
defaultProvArray = runST $ do
  arr <- newSmallArray regCount ProvBottom
  freezeSmallArray arr 0 regCount

-- | Initial taint state with public roots marked.
-- Non-public-root registers start at Unknown (truly unknown at function entry).
initTaintState :: TaintState
initTaintState = runST $ do
  regs <- newSmallArray regCount Unknown
  prov <- newSmallArray regCount ProvUnknown
  -- Mark public roots
  mapM_ (\r -> writeSmallArray regs (regIndex r) Public) publicRoots
  mapM_ (\r -> writeSmallArray prov (regIndex r) ProvPublic) publicRoots
  regsArr <- freezeSmallArray regs 0 regCount
  provArr <- freezeSmallArray prov 0 regCount
  pure $ TaintState
    { tsRegs      = regsArr
    , tsStack     = IM.empty
    , tsProv      = provArr
    , tsStackProv = IM.empty
    }

-- | Seed argument registers according to policy.
-- Secret registers are marked Secret with ProvUnknown.
-- Public registers are marked Public with ProvPublic.
-- If a register appears in both lists, secret takes precedence.
seedArgs :: ArgPolicy -> TaintState -> TaintState
seedArgs policy st =
  let -- Apply public first, then secret (so secret wins on overlap)
      st1 = Set.foldr markPublic st (apPublic policy)
      st2 = Set.foldr markSecret st1 (apSecret policy)
  in  st2
  where
    markPublic r s = setTaintProv r Public ProvPublic s
    markSecret r s = setTaintProv r Secret ProvUnknown s

-- | Get the taint of a register.
getTaint :: Reg -> TaintState -> Taint
getTaint r st = indexSmallArray (tsRegs st) (regIndex r)

-- | Get the provenance of a register.
getProvenance :: Reg -> TaintState -> Provenance
getProvenance r st = indexSmallArray (tsProv st) (regIndex r)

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
  -- Move: destination gets source taint and provenance
  Mov dst op ->
    setTaintProv dst (operandTaint op st) (operandProv op st) st
  Movz dst _ _ ->
    setTaintProv dst Public ProvPublic st  -- Immediate is public
  Movk _ _ _ -> st  -- Keeps existing value, modifies bits
  Movn dst _ _ ->
    setTaintProv dst Public ProvPublic st  -- Immediate is public

  -- Arithmetic: result is join of operand taints/provenances
  -- Clear stack map if SP is modified (offsets become stale)
  Add dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  updateWithSpCheckProv dst t p st
  Sub dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  updateWithSpCheckProv dst t p st
  Adds dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  updateWithSpCheckProv dst t p st
  Subs dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  updateWithSpCheckProv dst t p st
  Adc dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Adcs dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Sbc dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Neg dst op ->
    setTaintProv dst (operandTaint op st) (operandProv op st) st
  Negs dst op ->
    setTaintProv dst (operandTaint op st) (operandProv op st) st
  Mul dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Mneg dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Madd dst r1 r2 r3 ->
    let t = join3 (getTaint r1 st) (getTaint r2 st) (getTaint r3 st)
        p = provJoin3 (getProvenance r1 st) (getProvenance r2 st)
                      (getProvenance r3 st)
    in  setTaintProv dst t p st
  Msub dst r1 r2 r3 ->
    let t = join3 (getTaint r1 st) (getTaint r2 st) (getTaint r3 st)
        p = provJoin3 (getProvenance r1 st) (getProvenance r2 st)
                      (getProvenance r3 st)
    in  setTaintProv dst t p st
  Umulh dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Smulh dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Udiv dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Sdiv dst r1 r2 ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st

  -- Logical: result is join of operand taints/provenances
  -- Special case: pointer untagging preserves ProvPublic provenance
  And dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
        srcProv = getProvenance r1 st
        -- Pointer untagging: preserve ProvPublic if source was ProvPublic
        p' = if isPointerUntagMask op && srcProv == ProvPublic
             then ProvPublic
             else p
    in  setTaintProv dst t p' st
  Orr dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProv dst t p st
  Eor dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProv dst t p st
  Bic dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProv dst t p st
  Mvn dst op ->
    setTaintProv dst (operandTaint op st) (operandProv op st) st
  Tst _ _ -> st  -- No destination

  -- Shifts: result is join of operand taints/provenances
  Lsl dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProv dst t p st
  Lsr dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProv dst t p st
  Asr dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProv dst t p st
  Ror dst r1 op ->
    let t = join2 (getTaint r1 st) (operandTaint op st)
        p = provJoin2 (getProvenance r1 st) (operandProv op st)
    in  setTaintProv dst t p st

  -- Bit manipulation: preserves provenance from source
  Ubfx dst r1 _ _ ->
    setTaintProv dst (getTaint r1 st) (getProvenance r1 st) st
  Sbfx dst r1 _ _ ->
    setTaintProv dst (getTaint r1 st) (getProvenance r1 st) st
  Bfi dst r1 _ _ ->
    let t = join2 (getTaint dst st) (getTaint r1 st)
        p = provJoin2 (getProvenance dst st) (getProvenance r1 st)
    in  setTaintProv dst t p st
  Extr dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st

  -- Address generation: result is public (constant pool / PC-relative)
  Adr dst _ -> setTaintProv dst Public ProvPublic st
  Adrp dst _ -> setTaintProv dst Public ProvPublic st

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

  -- Conditionals: conservative join with provenance
  Cmp _ _ -> st
  Cmn _ _ -> st
  Csel dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Csinc dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Csinv dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Csneg dst r1 r2 _ ->
    let t = join2 (getTaint r1 st) (getTaint r2 st)
        p = provJoin2 (getProvenance r1 st) (getProvenance r2 st)
    in  setTaintProv dst t p st
  Cset dst _ ->
    setTaintProv dst Public ProvPublic st  -- Condition flag derived
  Cinc dst r1 _ ->
    setTaintProv dst (getTaint r1 st) (getProvenance r1 st) st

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
setTaint r t st = st { tsRegs = updateSmallArray (regIndex r) t (tsRegs st) }

-- | Set both taint and provenance for a register.
setTaintProv :: Reg -> Taint -> Provenance -> TaintState -> TaintState
setTaintProv r t p st = st
  { tsRegs = updateSmallArray idx t (tsRegs st)
  , tsProv = updateSmallArray idx p (tsProv st)
  }
  where
    idx = regIndex r

-- | Update a single element in a SmallArray (copy-on-write).
updateSmallArray :: Int -> a -> SmallArray a -> SmallArray a
updateSmallArray idx val arr = runST $ do
  marr <- thawSmallArray arr 0 (sizeofSmallArray arr)
  writeSmallArray marr idx val
  freezeSmallArray marr 0 (sizeofSmallArray arr)

-- | Set taint for a loaded value, preserving public roots.
-- Public roots (SP, X19-X21, X28, etc.) stay public even when loaded
-- since GHC spills/restores them from the hardware stack.
setTaintLoad :: Reg -> TaintState -> TaintState
setTaintLoad dst st
  | isPublicRoot dst = setTaintProv dst Public ProvPublic st
  | otherwise        = setTaintProv dst Unknown ProvUnknown st
  where
    isPublicRoot r = r `elem` publicRoots

-- | Set taint for a loaded value from a known stack slot.
-- If we have tracked taint/provenance at this offset, use it; else Unknown.
setTaintLoadStack :: Reg -> Int -> TaintState -> TaintState
setTaintLoadStack dst offset st
  | isPublicRoot dst = setTaintProv dst Public ProvPublic st
  | otherwise =
      let taint = IM.findWithDefault Unknown offset (tsStack st)
          prov  = IM.findWithDefault ProvUnknown offset (tsStackProv st)
      in  setTaintProv dst taint prov st
  where
    isPublicRoot r = r `elem` publicRoots

-- | Store both taint and provenance to a stack slot.
setStackTaintProv :: Int -> Taint -> Provenance -> TaintState -> TaintState
setStackTaintProv offset t p st = st
  { tsStack     = IM.insert offset t (tsStack st)
  , tsStackProv = IM.insert offset p (tsStackProv st)
  }

-- | Clear all stack slot taints and provenance (when SP is modified).
clearStackMap :: TaintState -> TaintState
clearStackMap st = st { tsStack = IM.empty, tsStackProv = IM.empty }

-- | Update register taint and provenance, clearing stack map if dst is SP.
updateWithSpCheckProv :: Reg -> Taint -> Provenance -> TaintState -> TaintState
updateWithSpCheckProv dst t p st
  | dst == SP = clearStackMap (setTaintProv dst t p st)
  | otherwise = setTaintProv dst t p st

-- | Track a store to stack if address is [sp, #imm].
-- Pre/post-indexed addressing modifies SP, invalidating the stack map.
storeToStack :: Reg -> AddrMode -> TaintState -> TaintState
storeToStack src addr st = case addr of
  BaseImm SP imm ->
    let off = fromInteger imm
    in  setStackTaintProv off (getTaint src st) (getProvenance src st) st
  PreIndex SP imm ->
    -- Store at sp+imm, then SP changes
    let off = fromInteger imm
        st' = setStackTaintProv off (getTaint src st) (getProvenance src st) st
    in  clearStackMap st'
  PostIndex SP _ ->
    -- Store at sp, then SP changes (offset 0)
    let st' = setStackTaintProv 0 (getTaint src st) (getProvenance src st) st
    in  clearStackMap st'
  _ -> st  -- Non-SP stores don't affect stack tracking

-- | Track a store pair to stack if address is [sp, #imm].
-- Stores src1 at offset and src2 at offset+8.
-- Pre/post-indexed addressing modifies SP, invalidating the stack map.
storePairToStack :: Reg -> Reg -> AddrMode -> TaintState -> TaintState
storePairToStack src1 src2 addr st = case addr of
  BaseImm SP imm ->
    let off = fromInteger imm
        st' = setStackTaintProv off (getTaint src1 st) (getProvenance src1 st)
                (setStackTaintProv (off + 8) (getTaint src2 st)
                                   (getProvenance src2 st) st)
    in  st'
  PreIndex SP imm ->
    -- Store at sp+imm and sp+imm+8, then SP changes
    let off = fromInteger imm
        st' = setStackTaintProv off (getTaint src1 st) (getProvenance src1 st)
                (setStackTaintProv (off + 8) (getTaint src2 st)
                                   (getProvenance src2 st) st)
    in  clearStackMap st'
  PostIndex SP _ ->
    -- Store at sp and sp+8, then SP changes
    let st' = setStackTaintProv 0 (getTaint src1 st) (getProvenance src1 st)
                (setStackTaintProv 8 (getTaint src2 st)
                                   (getProvenance src2 st) st)
    in  clearStackMap st'
  _ -> st

-- | Load from memory, handling special cases:
-- - [sp, #imm]: restore tracked stack slot taint and provenance
-- - [r, symbol@GOTPAGEOFF]: GOT entry load, result is Public (address)
-- - Other: Unknown unless dst is a public root
-- Post-indexed addressing modifies SP, invalidating the stack map.
loadFromStack :: Reg -> AddrMode -> TaintState -> TaintState
loadFromStack dst addr st = case addr of
  BaseImm SP imm -> setTaintLoadStack dst (fromInteger imm) st
  PostIndex SP imm ->
    -- Load first, then clear (SP changes after access)
    clearStackMap (setTaintLoadStack dst (fromInteger imm) st)
  BaseSymbol _ _ ->
    setTaintProv dst Public ProvPublic st  -- GOT/PLT entry -> address
  Literal _ ->
    setTaintProv dst Public ProvPublic st  -- PC-relative literal -> address
  _ -> setTaintLoad dst st  -- Other loads use default behavior

-- | Load pair from stack if address is [sp, #imm].
-- Loads dst1 from offset and dst2 from offset+8.
-- Post-indexed addressing modifies SP, invalidating the stack map.
loadPairFromStack :: Reg -> Reg -> AddrMode -> TaintState -> TaintState
loadPairFromStack dst1 dst2 addr st = case addr of
  BaseImm SP imm ->
    let off = fromInteger imm
    in  setTaintLoadStack dst1 off (setTaintLoadStack dst2 (off + 8) st)
  PostIndex SP imm ->
    -- Load first, then clear (SP changes after access)
    let off = fromInteger imm
        st' = setTaintLoadStack dst1 off (setTaintLoadStack dst2 (off + 8) st)
    in  clearStackMap st'
  _ -> setTaintLoad dst1 (setTaintLoad dst2 st)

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
-- Clears both taint and provenance.
invalidateCallerSaved :: TaintState -> TaintState
invalidateCallerSaved st = runST $ do
  regs <- thawSmallArray (tsRegs st) 0 regCount
  prov <- thawSmallArray (tsProv st) 0 regCount
  mapM_ (\r -> writeSmallArray regs (regIndex r) Unknown) callerSaved
  mapM_ (\r -> writeSmallArray prov (regIndex r) ProvUnknown) callerSaved
  regsArr <- freezeSmallArray regs 0 regCount
  provArr <- freezeSmallArray prov 0 regCount
  pure $ st { tsRegs = regsArr, tsProv = provArr }
  where
    callerSaved =
      [ X0, X1, X2, X3, X4, X5, X6, X7
      , X8, X9, X10, X11, X12, X13, X14, X15
      , X16, X17
      ]

-- | Join two taint states (element-wise join).
-- Register arrays are joined element-wise with joinTaint/joinProvenance.
-- Stack slots and provenance are also joined element-wise.
joinTaintState :: TaintState -> TaintState -> TaintState
joinTaintState a b = TaintState
  { tsRegs      = joinSmallArrayWith joinTaint (tsRegs a) (tsRegs b)
  , tsStack     = IM.unionWith joinTaint (tsStack a) (tsStack b)
  , tsProv      = joinSmallArrayWith joinProvenance (tsProv a) (tsProv b)
  , tsStackProv = IM.unionWith joinProvenance (tsStackProv a) (tsStackProv b)
  }

-- | Join two SmallArrays element-wise with a combining function.
joinSmallArrayWith :: (a -> a -> a) -> SmallArray a -> SmallArray a
                   -> SmallArray a
joinSmallArrayWith f arr1 arr2 = runST $ do
  let n = sizeofSmallArray arr1
  result <- newSmallArray n (indexSmallArray arr1 0)
  let go i
        | i >= n    = pure ()
        | otherwise = do
            let v1 = indexSmallArray arr1 i
                v2 = indexSmallArray arr2 i
            writeSmallArray result i (f v1 v2)
            go (i + 1)
  go 0
  freezeSmallArray result 0 n

-- | Run forward dataflow analysis over a CFG.
-- Returns the IN taint state for each block (indexed by block number).
runDataflow :: CFG -> IntMap TaintState
runDataflow cfg
  | nBlocks == 0 = IM.empty
  | otherwise = go initWorklist initIn initOut
  where
    nBlocks = cfgBlockCount cfg

    -- Only entry block starts with initTaintState; others get emptyTaintState
    -- (which has Bottom for all registers, acting as identity for join).
    initIn = IM.singleton 0 initTaintState
    initOut = IM.empty
    initWorklist = IS.singleton 0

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
-- Uses the default empty taint state (all Unknown/ProvUnknown).
initSummary :: FuncSummary
initSummary = FuncSummary emptyTaintState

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
-- Replaces caller-saved register taints and provenance with summary values.
applySummary :: FuncSummary -> TaintState -> TaintState
applySummary (FuncSummary summ) st = runST $ do
  regs <- thawSmallArray (tsRegs st) 0 regCount
  prov <- thawSmallArray (tsProv st) 0 regCount
  let summRegs = tsRegs summ
      summProv = tsProv summ
  mapM_ (\r -> do
    let idx = regIndex r
    writeSmallArray regs idx (indexSmallArray summRegs idx)
    writeSmallArray prov idx (indexSmallArray summProv idx)) callerSavedRegs
  regsArr <- freezeSmallArray regs 0 regCount
  provArr <- freezeSmallArray prov 0 regCount
  pure $ st { tsRegs = regsArr, tsProv = provArr }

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
runDataflowWithConfig :: TaintConfig -> CFG -> IntMap TaintState
runDataflowWithConfig tcfg cfg
  | nBlocks == 0 = IM.empty
  | otherwise = go initWorklist initIn IM.empty
  where
    nBlocks = cfgBlockCount cfg

    -- Only initialize function entry blocks with their entry states.
    -- Other blocks get emptyTaintState via findWithDefault during propagation.
    initIn = IM.fromList
      [ (idx, entryState idx bb)
      | idx <- [0..nBlocks-1]
      , let bb = indexBlock cfg idx
      , isFuncEntry idx bb
      ]

    isFuncEntry idx bb = case bbLabel bb of
      Nothing -> idx == 0  -- Block 0 is always an entry if no label
      Just lbl -> case functionBlocks cfg lbl of
        (entry:_) -> entry == idx
        []        -> False

    entryState idx bb =
      let base = initTaintState
      in  case bbLabel bb of
            Nothing -> base
            Just lbl ->
              case Map.lookup lbl (tcPolicies tcfg) of
                Nothing -> base
                Just policy -> seedArgs policy base

    -- Start worklist with all function entry blocks
    initWorklist = IS.fromList (IM.keys initIn)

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
                then propagate succs outState worklist' inStates
                else (worklist', inStates)
          in  go worklist'' inStates' outStates'

    propagate [] _ wl ins = (wl, ins)
    propagate (s:ss) out wl ins =
      let oldIn = IM.findWithDefault emptyTaintState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn then IS.insert s wl else wl
      in  propagate ss out wl' ins'

-- | Run inter-procedural analysis with taint config.
-- Precomputes caches for function blocks and callers.
runInterProcWithConfig :: TaintConfig -> CFG -> Map Text FuncSummary
runInterProcWithConfig tcfg cfg = go initSummaries (Set.fromList funcs)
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
              outState = runFunctionDataflowWithConfig tcfg cfg func
                           blockIdxs summaries
              newSumm = FuncSummary outState
              oldSumm = Map.findWithDefault initSummary func summaries
              changed = newSumm /= oldSumm
              summaries' = Map.insert func newSumm summaries
              callers = lookupCallers func
              worklist'' = if changed
                           then foldr Set.insert worklist' callers
                           else worklist'
          in  go summaries' worklist''

-- | Run function dataflow with config-based entry seeding.
runFunctionDataflowWithConfig :: TaintConfig -> CFG -> Text -> [Int]
                              -> Map Text FuncSummary -> TaintState
runFunctionDataflowWithConfig tcfg cfg funcName blockIndices summaries =
  let -- Seed entry state with function policy
      baseEntry = initTaintState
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
        []     -> initTaintState
        (o:os) -> foldl joinTaintState o os

-- | Run function blocks with a custom entry state.
runFunctionBlocksWithEntry :: CFG -> [Int] -> Map Text FuncSummary
                           -> TaintState -> IntMap TaintState
runFunctionBlocksWithEntry _ [] _ _ = IM.empty
runFunctionBlocksWithEntry cfg (entryIdx:rest) summaries entryState =
  go initWorklist initIn IM.empty
  where
    blockSet = IS.fromList (entryIdx:rest)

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
      let oldIn = IM.findWithDefault emptyTaintState s ins
          newIn = joinTaintState oldIn out
          ins' = IM.insert s newIn ins
          wl' = if oldIn /= newIn then IS.insert s wl else wl
      in  propagate ss out wl' ins'
