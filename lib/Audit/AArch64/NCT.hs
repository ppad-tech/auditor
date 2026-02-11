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
  ) where

import Audit.AArch64.CFG (isFunctionLabel)
import Audit.AArch64.Types
import Control.DeepSeq (NFData)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import GHC.Generics (Generic)

-- | Reason for flagging an instruction as non-constant-time.
data NctReason
  = CondBranch      -- ^ Conditional branch (b.<cond>, cbz, cbnz, tbz, tbnz)
  | IndirectBranch  -- ^ Indirect branch (br, blr)
  | Div             -- ^ Division (udiv, sdiv)
  | MulOp           -- ^ Multiplication (mul, madd, msub, umulh, smulh)
  | VarShift        -- ^ Variable shift (lsl, lsr, asr, ror with reg operand)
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

  -- Division
  Udiv _ _ _  -> Just Div
  Sdiv _ _ _  -> Just Div

  -- Multiplication
  Mul _ _ _   -> Just MulOp
  Madd _ _ _ _ -> Just MulOp
  Msub _ _ _ _ -> Just MulOp
  Umulh _ _ _ -> Just MulOp
  Smulh _ _ _ -> Just MulOp

  -- Variable shifts (only when shift amount is register)
  Lsl _ _ op  -> checkVarShiftOp op
  Lsr _ _ op  -> checkVarShiftOp op
  Asr _ _ op  -> checkVarShiftOp op
  Ror _ _ op  -> checkVarShiftOp op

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

-- | Check if operand indicates variable shift (register-based).
checkVarShiftOp :: Operand -> Maybe NctReason
checkVarShiftOp op = case op of
  OpReg _         -> Just VarShift
  OpShiftedReg _ _ -> Just VarShift
  OpExtendedReg _ _ -> Just VarShift
  _ -> Nothing

-- | Check if address mode uses register indexing.
checkRegIndexAddr :: AddrMode -> Maybe NctReason
checkRegIndexAddr addr = case addr of
  BaseReg _ _       -> Just RegIndexAddr
  BaseRegShift _ _ _ -> Just RegIndexAddr
  BaseRegExtend _ _ _ -> Just RegIndexAddr
  _ -> Nothing
