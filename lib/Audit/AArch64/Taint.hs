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
  , publicRoots
  ) where

import Audit.AArch64.Types
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map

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
  , X19      -- GHC Base
  , X20      -- GHC Sp (STG stack pointer)
  , X21      -- GHC Hp (heap pointer)
  , X28      -- GHC SpLim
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
  -- This is conservative; could refine if we track memory regions
  Ldr dst _ -> setTaint dst Unknown st
  Ldrb dst _ -> setTaint dst Unknown st
  Ldrh dst _ -> setTaint dst Unknown st
  Ldrsb dst _ -> setTaint dst Unknown st
  Ldrsh dst _ -> setTaint dst Unknown st
  Ldrsw dst _ -> setTaint dst Unknown st
  Ldur dst _ -> setTaint dst Unknown st
  Ldp dst1 dst2 _ -> setTaint dst1 Unknown (setTaint dst2 Unknown st)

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
