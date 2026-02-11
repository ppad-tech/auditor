{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64.Types
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Core types for AArch64 assembly analysis.

module Audit.AArch64.Types (
    -- * Registers
    Reg(..)
  , regName
  , regFromText
  , regIndex
  , regCount

    -- * Operands and addressing
  , Shift(..)
  , Extend(..)
  , Operand(..)
  , AddrMode(..)

    -- * Instructions
  , Instr(..)
  , Line(..)

    -- * Taint lattice
  , Taint(..)
  , joinTaint

    -- * Provenance
  , Provenance(..)
  , joinProvenance

    -- * Analysis results
  , Violation(..)
  , ViolationReason(..)

    -- * Taint configuration
  , TaintConfig(..)
  , ArgPolicy(..)
  , emptyArgPolicy
  ) where

import Control.DeepSeq (NFData)
import Data.Aeson (ToJSON(..), FromJSON(..), (.=), (.:?), object, withObject)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import GHC.Generics (Generic)

-- | AArch64 registers (64-bit, 32-bit views, and SIMD).
data Reg
  -- 64-bit general purpose
  = X0  | X1  | X2  | X3  | X4  | X5  | X6  | X7
  | X8  | X9  | X10 | X11 | X12 | X13 | X14 | X15
  | X16 | X17 | X18 | X19 | X20 | X21 | X22 | X23
  | X24 | X25 | X26 | X27 | X28 | X29 | X30
  -- 32-bit views
  | W0  | W1  | W2  | W3  | W4  | W5  | W6  | W7
  | W8  | W9  | W10 | W11 | W12 | W13 | W14 | W15
  | W16 | W17 | W18 | W19 | W20 | W21 | W22 | W23
  | W24 | W25 | W26 | W27 | W28 | W29 | W30
  -- Special
  | SP   -- ^ Stack pointer
  | XZR  -- ^ Zero register (64-bit)
  | WZR  -- ^ Zero register (32-bit)
  -- SIMD/FP (64-bit double)
  | D0  | D1  | D2  | D3  | D4  | D5  | D6  | D7
  | D8  | D9  | D10 | D11 | D12 | D13 | D14 | D15
  | D16 | D17 | D18 | D19 | D20 | D21 | D22 | D23
  | D24 | D25 | D26 | D27 | D28 | D29 | D30 | D31
  -- SIMD/FP (32-bit single)
  | S0  | S1  | S2  | S3  | S4  | S5  | S6  | S7
  | S8  | S9  | S10 | S11 | S12 | S13 | S14 | S15
  | S16 | S17 | S18 | S19 | S20 | S21 | S22 | S23
  | S24 | S25 | S26 | S27 | S28 | S29 | S30 | S31
  -- SIMD/FP (128-bit quad)
  | Q0  | Q1  | Q2  | Q3  | Q4  | Q5  | Q6  | Q7
  | Q8  | Q9  | Q10 | Q11 | Q12 | Q13 | Q14 | Q15
  | Q16 | Q17 | Q18 | Q19 | Q20 | Q21 | Q22 | Q23
  | Q24 | Q25 | Q26 | Q27 | Q28 | Q29 | Q30 | Q31
  deriving (Eq, Ord, Show, Generic, NFData)

instance ToJSON Reg where
  toJSON = toJSON . regName

-- | Canonical lowercase register name.
regName :: Reg -> Text
regName r = T.toLower (T.pack (show r))

-- | Parse a register from text (case-insensitive).
regFromText :: Text -> Maybe Reg
regFromText t = Map.lookup (T.toUpper t) regMap
  where
    regMap :: Map Text Reg
    regMap = Map.fromList
      [ ("X0", X0), ("X1", X1), ("X2", X2), ("X3", X3)
      , ("X4", X4), ("X5", X5), ("X6", X6), ("X7", X7)
      , ("X8", X8), ("X9", X9), ("X10", X10), ("X11", X11)
      , ("X12", X12), ("X13", X13), ("X14", X14), ("X15", X15)
      , ("X16", X16), ("X17", X17), ("X18", X18), ("X19", X19)
      , ("X20", X20), ("X21", X21), ("X22", X22), ("X23", X23)
      , ("X24", X24), ("X25", X25), ("X26", X26), ("X27", X27)
      , ("X28", X28), ("X29", X29), ("X30", X30)
      , ("W0", W0), ("W1", W1), ("W2", W2), ("W3", W3)
      , ("W4", W4), ("W5", W5), ("W6", W6), ("W7", W7)
      , ("W8", W8), ("W9", W9), ("W10", W10), ("W11", W11)
      , ("W12", W12), ("W13", W13), ("W14", W14), ("W15", W15)
      , ("W16", W16), ("W17", W17), ("W18", W18), ("W19", W19)
      , ("W20", W20), ("W21", W21), ("W22", W22), ("W23", W23)
      , ("W24", W24), ("W25", W25), ("W26", W26), ("W27", W27)
      , ("W28", W28), ("W29", W29), ("W30", W30)
      , ("SP", SP), ("XZR", XZR), ("WZR", WZR)
      , ("D0", D0), ("D1", D1), ("D2", D2), ("D3", D3)
      , ("D4", D4), ("D5", D5), ("D6", D6), ("D7", D7)
      , ("D8", D8), ("D9", D9), ("D10", D10), ("D11", D11)
      , ("D12", D12), ("D13", D13), ("D14", D14), ("D15", D15)
      , ("D16", D16), ("D17", D17), ("D18", D18), ("D19", D19)
      , ("D20", D20), ("D21", D21), ("D22", D22), ("D23", D23)
      , ("D24", D24), ("D25", D25), ("D26", D26), ("D27", D27)
      , ("D28", D28), ("D29", D29), ("D30", D30), ("D31", D31)
      , ("S0", S0), ("S1", S1), ("S2", S2), ("S3", S3)
      , ("S4", S4), ("S5", S5), ("S6", S6), ("S7", S7)
      , ("S8", S8), ("S9", S9), ("S10", S10), ("S11", S11)
      , ("S12", S12), ("S13", S13), ("S14", S14), ("S15", S15)
      , ("S16", S16), ("S17", S17), ("S18", S18), ("S19", S19)
      , ("S20", S20), ("S21", S21), ("S22", S22), ("S23", S23)
      , ("S24", S24), ("S25", S25), ("S26", S26), ("S27", S27)
      , ("S28", S28), ("S29", S29), ("S30", S30), ("S31", S31)
      , ("Q0", Q0), ("Q1", Q1), ("Q2", Q2), ("Q3", Q3)
      , ("Q4", Q4), ("Q5", Q5), ("Q6", Q6), ("Q7", Q7)
      , ("Q8", Q8), ("Q9", Q9), ("Q10", Q10), ("Q11", Q11)
      , ("Q12", Q12), ("Q13", Q13), ("Q14", Q14), ("Q15", Q15)
      , ("Q16", Q16), ("Q17", Q17), ("Q18", Q18), ("Q19", Q19)
      , ("Q20", Q20), ("Q21", Q21), ("Q22", Q22), ("Q23", Q23)
      , ("Q24", Q24), ("Q25", Q25), ("Q26", Q26), ("Q27", Q27)
      , ("Q28", Q28), ("Q29", Q29), ("Q30", Q30), ("Q31", Q31)
      ]

-- | Total number of registers (for array sizing).
regCount :: Int
regCount = 161

-- | Map a register to its array index.
-- The mapping is:
--   X0-X30:  0-30
--   W0-W30:  31-61
--   SP:      62
--   XZR:     63
--   WZR:     64
--   D0-D31:  65-96
--   S0-S31:  97-128
--   Q0-Q31:  129-160
regIndex :: Reg -> Int
regIndex r = case r of
  X0  -> 0;  X1  -> 1;  X2  -> 2;  X3  -> 3
  X4  -> 4;  X5  -> 5;  X6  -> 6;  X7  -> 7
  X8  -> 8;  X9  -> 9;  X10 -> 10; X11 -> 11
  X12 -> 12; X13 -> 13; X14 -> 14; X15 -> 15
  X16 -> 16; X17 -> 17; X18 -> 18; X19 -> 19
  X20 -> 20; X21 -> 21; X22 -> 22; X23 -> 23
  X24 -> 24; X25 -> 25; X26 -> 26; X27 -> 27
  X28 -> 28; X29 -> 29; X30 -> 30
  W0  -> 31; W1  -> 32; W2  -> 33; W3  -> 34
  W4  -> 35; W5  -> 36; W6  -> 37; W7  -> 38
  W8  -> 39; W9  -> 40; W10 -> 41; W11 -> 42
  W12 -> 43; W13 -> 44; W14 -> 45; W15 -> 46
  W16 -> 47; W17 -> 48; W18 -> 49; W19 -> 50
  W20 -> 51; W21 -> 52; W22 -> 53; W23 -> 54
  W24 -> 55; W25 -> 56; W26 -> 57; W27 -> 58
  W28 -> 59; W29 -> 60; W30 -> 61
  SP  -> 62; XZR -> 63; WZR -> 64
  D0  -> 65; D1  -> 66; D2  -> 67; D3  -> 68
  D4  -> 69; D5  -> 70; D6  -> 71; D7  -> 72
  D8  -> 73; D9  -> 74; D10 -> 75; D11 -> 76
  D12 -> 77; D13 -> 78; D14 -> 79; D15 -> 80
  D16 -> 81; D17 -> 82; D18 -> 83; D19 -> 84
  D20 -> 85; D21 -> 86; D22 -> 87; D23 -> 88
  D24 -> 89; D25 -> 90; D26 -> 91; D27 -> 92
  D28 -> 93; D29 -> 94; D30 -> 95; D31 -> 96
  S0  -> 97;  S1  -> 98;  S2  -> 99;  S3  -> 100
  S4  -> 101; S5  -> 102; S6  -> 103; S7  -> 104
  S8  -> 105; S9  -> 106; S10 -> 107; S11 -> 108
  S12 -> 109; S13 -> 110; S14 -> 111; S15 -> 112
  S16 -> 113; S17 -> 114; S18 -> 115; S19 -> 116
  S20 -> 117; S21 -> 118; S22 -> 119; S23 -> 120
  S24 -> 121; S25 -> 122; S26 -> 123; S27 -> 124
  S28 -> 125; S29 -> 126; S30 -> 127; S31 -> 128
  Q0  -> 129; Q1  -> 130; Q2  -> 131; Q3  -> 132
  Q4  -> 133; Q5  -> 134; Q6  -> 135; Q7  -> 136
  Q8  -> 137; Q9  -> 138; Q10 -> 139; Q11 -> 140
  Q12 -> 141; Q13 -> 142; Q14 -> 143; Q15 -> 144
  Q16 -> 145; Q17 -> 146; Q18 -> 147; Q19 -> 148
  Q20 -> 149; Q21 -> 150; Q22 -> 151; Q23 -> 152
  Q24 -> 153; Q25 -> 154; Q26 -> 155; Q27 -> 156
  Q28 -> 157; Q29 -> 158; Q30 -> 159; Q31 -> 160

-- | Shift operations for indexed addressing.
data Shift
  = LSL !Int  -- ^ Logical shift left
  | LSR !Int  -- ^ Logical shift right
  | ASR !Int  -- ^ Arithmetic shift right
  deriving (Eq, Show, Generic, NFData)

instance ToJSON Shift

-- | Extend operations.
data Extend
  = UXTW  -- ^ Unsigned extend word
  | SXTW  -- ^ Signed extend word
  | UXTX  -- ^ Unsigned extend doubleword
  | SXTX  -- ^ Signed extend doubleword
  deriving (Eq, Show, Generic, NFData)

instance ToJSON Extend

-- | Instruction operand.
data Operand
  = OpReg !Reg                     -- ^ Register operand
  | OpImm !Integer                 -- ^ Immediate value
  | OpShiftedReg !Reg !Shift       -- ^ Shifted register
  | OpExtendedReg !Reg !Extend     -- ^ Extended register
  | OpLabel !Text                  -- ^ Label reference
  | OpAddr !AddrMode               -- ^ Memory address
  deriving (Eq, Show, Generic, NFData)

instance ToJSON Operand

-- | Memory addressing modes.
data AddrMode
  = BaseImm !Reg !Integer           -- ^ [xN, #imm] or [xN]
  | BaseReg !Reg !Reg               -- ^ [xN, xM]
  | BaseRegShift !Reg !Reg !Shift   -- ^ [xN, xM, lsl #k]
  | BaseRegExtend !Reg !Reg !Extend -- ^ [xN, xM, sxtw]
  | BaseSymbol !Reg !Text           -- ^ [xN, symbol@PAGEOFF]
  | PreIndex !Reg !Integer          -- ^ [xN, #imm]!
  | PostIndex !Reg !Integer         -- ^ [xN], #imm
  | Literal !Text                   -- ^ =label or PC-relative
  deriving (Eq, Show, Generic, NFData)

instance ToJSON AddrMode

-- | Parsed assembly instruction.
data Instr
  -- Data movement
  = Mov !Reg !Operand
  | Movz !Reg !Integer !(Maybe Shift)
  | Movk !Reg !Integer !(Maybe Shift)
  | Movn !Reg !Integer !(Maybe Shift)
  -- Arithmetic
  | Add !Reg !Reg !Operand
  | Sub !Reg !Reg !Operand
  | Adds !Reg !Reg !Operand
  | Subs !Reg !Reg !Operand
  | Adc !Reg !Reg !Reg
  | Adcs !Reg !Reg !Reg
  | Sbc !Reg !Reg !Reg
  | Neg !Reg !Operand
  | Negs !Reg !Operand
  | Mul !Reg !Reg !Reg
  | Mneg !Reg !Reg !Reg
  | Madd !Reg !Reg !Reg !Reg
  | Msub !Reg !Reg !Reg !Reg
  | Umulh !Reg !Reg !Reg
  | Smulh !Reg !Reg !Reg
  | Udiv !Reg !Reg !Reg
  | Sdiv !Reg !Reg !Reg
  -- Logical
  | And !Reg !Reg !Operand
  | Orr !Reg !Reg !Operand
  | Eor !Reg !Reg !Operand
  | Bic !Reg !Reg !Operand
  | Mvn !Reg !Operand
  | Tst !Reg !Operand
  -- Shifts
  | Lsl !Reg !Reg !Operand
  | Lsr !Reg !Reg !Operand
  | Asr !Reg !Reg !Operand
  | Ror !Reg !Reg !Operand
  -- Bit manipulation
  | Ubfx !Reg !Reg !Int !Int
  | Sbfx !Reg !Reg !Int !Int
  | Bfi !Reg !Reg !Int !Int
  | Extr !Reg !Reg !Reg !Int
  -- Address generation
  | Adr !Reg !Text
  | Adrp !Reg !Text
  -- Load/Store
  | Ldr !Reg !AddrMode
  | Ldrb !Reg !AddrMode
  | Ldrh !Reg !AddrMode
  | Ldrsb !Reg !AddrMode
  | Ldrsh !Reg !AddrMode
  | Ldrsw !Reg !AddrMode
  | Ldur !Reg !AddrMode
  | Str !Reg !AddrMode
  | Strb !Reg !AddrMode
  | Strh !Reg !AddrMode
  | Stur !Reg !AddrMode
  | Ldp !Reg !Reg !AddrMode
  | Stp !Reg !Reg !AddrMode
  -- Compare and select
  | Cmp !Reg !Operand
  | Cmn !Reg !Operand
  | Csel !Reg !Reg !Reg !Text  -- condition code
  | Csinc !Reg !Reg !Reg !Text
  | Csinv !Reg !Reg !Reg !Text
  | Csneg !Reg !Reg !Reg !Text
  | Cset !Reg !Text
  | Cinc !Reg !Reg !Text
  -- Branches
  | B !Text
  | BCond !Text !Text  -- condition, target
  | Bl !Text
  | Blr !Reg
  | Br !Reg
  | Ret !(Maybe Reg)
  | Cbz !Reg !Text
  | Cbnz !Reg !Text
  | Tbz !Reg !Int !Text
  | Tbnz !Reg !Int !Text
  -- System
  | Nop
  | Svc !Integer
  -- Other (unparsed but recorded)
  | Other !Text ![Text]
  deriving (Eq, Show, Generic, NFData)

instance ToJSON Instr

-- | A line of assembly (with source location).
data Line = Line
  { lineNum   :: !Int
  , lineLabel :: !(Maybe Text)
  , lineInstr :: !(Maybe Instr)
  } deriving (Eq, Show, Generic, NFData)

instance ToJSON Line

-- | Taint lattice for register publicness.
-- Bottom is the identity element for joins (no information yet).
data Taint
  = Bottom   -- ^ No information yet (identity for join)
  | Public   -- ^ Known to be public (derived from stack/heap pointers)
  | Secret   -- ^ Known or assumed to be secret
  | Unknown  -- ^ Determined but unknown origin
  deriving (Eq, Ord, Show, Generic, NFData)

instance ToJSON Taint

-- | Join operation for taint lattice (least upper bound).
-- Bottom is identity: join Bottom x = x.
-- For CT safety: Public only if both are Public.
-- Order: Bottom < Public < Unknown < Secret
joinTaint :: Taint -> Taint -> Taint
joinTaint Bottom x        = x
joinTaint x Bottom        = x
joinTaint Public Public   = Public
joinTaint Secret _        = Secret
joinTaint _ Secret        = Secret
joinTaint _ _             = Unknown  -- Public+Unknown or Unknown+Unknown

-- | Provenance: tracks whether a value derives from known-public sources.
-- Used to upgrade Unknown taint to Public when provenance can prove safety.
-- ProvBottom is the identity element for joins (no information yet).
data Provenance
  = ProvBottom   -- ^ No information yet (identity for join)
  | ProvPublic   -- ^ Derived from public root or constant
  | ProvUnknown  -- ^ Unknown origin (e.g., loaded from memory)
  deriving (Eq, Ord, Show, Generic, NFData)

instance ToJSON Provenance

-- | Join provenance: ProvBottom is identity.
-- Only ProvPublic if both are ProvPublic.
joinProvenance :: Provenance -> Provenance -> Provenance
joinProvenance ProvBottom x          = x
joinProvenance x ProvBottom          = x
joinProvenance ProvPublic ProvPublic = ProvPublic
joinProvenance _ _                   = ProvUnknown

-- | Reason for a violation.
data ViolationReason
  = SecretBase !Reg      -- ^ Base register is secret
  | SecretIndex !Reg     -- ^ Index register is secret
  | UnknownBase !Reg     -- ^ Base register taint unknown
  | UnknownIndex !Reg    -- ^ Index register taint unknown
  | NonConstOffset       -- ^ Non-constant offset without masking
  deriving (Eq, Show, Generic, NFData)

instance ToJSON ViolationReason where
  toJSON (SecretBase r) =
    object ["type" .= ("secret_base" :: Text), "register" .= r]
  toJSON (SecretIndex r) =
    object ["type" .= ("secret_index" :: Text), "register" .= r]
  toJSON (UnknownBase r) =
    object ["type" .= ("unknown_base" :: Text), "register" .= r]
  toJSON (UnknownIndex r) =
    object ["type" .= ("unknown_index" :: Text), "register" .= r]
  toJSON NonConstOffset =
    object ["type" .= ("non_const_offset" :: Text)]

-- | A memory access violation.
data Violation = Violation
  { vSymbol :: !Text
  , vLine   :: !Int
  , vInstr  :: !Instr
  , vReason :: !ViolationReason
  } deriving (Eq, Show, Generic, NFData)

instance ToJSON Violation where
  toJSON v = object
    [ "symbol" .= vSymbol v
    , "line"   .= vLine v
    , "instr"  .= show (vInstr v)
    , "reason" .= vReason v
    ]

-- | Per-function argument taint policy.
-- Specifies which registers should be seeded as secret or public.
data ArgPolicy = ArgPolicy
  { apSecret :: !(Set Reg)  -- ^ Registers to mark as Secret
  , apPublic :: !(Set Reg)  -- ^ Registers to mark as Public
  } deriving (Eq, Show)

-- | Empty argument policy (no overrides).
emptyArgPolicy :: ArgPolicy
emptyArgPolicy = ArgPolicy Set.empty Set.empty

instance FromJSON ArgPolicy where
  parseJSON = withObject "ArgPolicy" $ \o -> do
    secretTexts <- o .:? "secret"
    publicTexts <- o .:? "public"
    let parseRegs :: Maybe [Text] -> Either Text (Set Reg)
        parseRegs Nothing = Right Set.empty
        parseRegs (Just ts) =
          let parsed = map (\t -> (t, regFromText t)) ts
              bad = [t | (t, Nothing) <- parsed]
          in  case bad of
                []    -> Right $ Set.fromList [r | (_, Just r) <- parsed]
                (b:_) -> Left $ "invalid register: " <> b
    case (parseRegs secretTexts, parseRegs publicTexts) of
      (Left e, _) -> fail (T.unpack e)
      (_, Left e) -> fail (T.unpack e)
      (Right s, Right p) -> pure $ ArgPolicy s p

-- | Taint configuration: maps function symbols to argument policies.
newtype TaintConfig = TaintConfig
  { tcPolicies :: Map Text ArgPolicy
  } deriving (Eq, Show)

instance FromJSON TaintConfig where
  parseJSON v = TaintConfig <$> parseJSON v
