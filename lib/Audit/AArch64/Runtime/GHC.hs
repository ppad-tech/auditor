{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64.Runtime.GHC
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- GHC runtime configuration for the AArch64 auditor.
--
-- Provides 'ghcRuntime' which reproduces all current
-- GHC-specific behaviour, and 'genericRuntime' as a
-- baseline for C/Rust/Go runtimes.

module Audit.AArch64.Runtime.GHC (
    -- * Runtime configurations
    ghcRuntime
  , genericRuntime
    -- * GHC-specific utilities
  , ghcIsLocalLabel
  , isGhcRuntimeFinding
  , zEncodeSymbol
  , zEncodePart
  ) where

import Audit.AArch64.Runtime
  (RuntimeConfig(..), SecondaryStack(..))
import Audit.AArch64.Types
import qualified Data.IntMap.Strict as IntMap
import Data.Text (Text)
import qualified Data.Text as T

-- | GHC runtime configuration.
--
-- Reproduces all current GHC/STG-specific behaviour:
--
-- * Public roots include GHC's STG registers
-- * Secondary stack via X20 (STG Sp)
-- * NCG local label filtering
-- * Pointer untagging masks
-- * GHC runtime NCT pattern filtering
-- * Z-encoding for symbol lookup
ghcRuntime :: RuntimeConfig
ghcRuntime = RuntimeConfig
  { rtPublicRoots = ghcPublicRoots
  , rtSecondaryStack =
      Just (SecondaryStack X20 True)
  , rtIsLocalLabel = ghcIsLocalLabel
  , rtUntagMasks =
      [ 0xfffffffffffffff8  -- 64-bit mask
      , 0xfffffff8          -- 32-bit mask
      , -8                  -- signed representation
      ]
  , rtFilterNct = isGhcRuntimeFinding
  , rtEncodeSymbol = Just zEncodeSymbol
  }

-- | Generic runtime configuration.
--
-- Baseline with no secondary stack, no untagging, no NCT
-- filtering. Useful for C/Rust/Go as a starting point.
genericRuntime :: RuntimeConfig
genericRuntime = RuntimeConfig
  { rtPublicRoots =
      [ SP, X29   -- Hardware stack/frame pointers
      , XZR, WZR  -- Zero registers
      ]
  , rtSecondaryStack = Nothing
  , rtIsLocalLabel = const False
  , rtUntagMasks = []
  , rtFilterNct = \_ _ -> False
  , rtEncodeSymbol = Nothing
  }

-- | GHC 9.10.3 AArch64 public root registers.
ghcPublicRoots :: [Reg]
ghcPublicRoots =
  [ SP, X29   -- Hardware stack/frame pointers
  , X19       -- GHC BaseReg (capabilities/TSO pointer)
  , X20       -- GHC Sp (STG stack pointer)
  , X21       -- GHC Hp (heap pointer)
  , X22       -- GHC HpLim (heap limit)
  , X28       -- GHC SpLim (stack limit)
  , X18       -- TLS (Darwin platform register)
  , XZR, WZR  -- Zero registers
  ]

-- | Check if a label is a GHC NCG-specific local label.
--
-- NCG local labels start with Lc, Ls, Lu, or _L followed
-- by a lowercase letter.
ghcIsLocalLabel :: Text -> Bool
ghcIsLocalLabel lbl
  | T.isPrefixOf "Lc" lbl   = True
  | T.isPrefixOf "Ls" lbl   = True
  | T.isPrefixOf "Lu" lbl   = True
  | isNCGInternal lbl        = True
  | otherwise                = False

-- | Check if a label is an NCG-internal label.
-- These start with _L followed by a lowercase letter.
isNCGInternal :: Text -> Bool
isNCGInternal lbl = case T.unpack lbl of
  '_':'L':c:_ -> c >= 'a' && c <= 'z'
  _           -> False

-- | Check if a finding is a GHC runtime pattern.
--
-- Recognizes heap checks, tag checks, CAF checks,
-- closure entry, dictionary calls, RTS calls, and
-- closure table lookups.
isGhcRuntimeFinding :: LineMap -> NctFinding -> Bool
isGhcRuntimeFinding lineMap f = case nctReason f of
  CondBranch     -> isHeapCheck || isNurseryCheck
                 || isTagCheck || isCafCheck
                 || isArityCheck
  IndirectBranch -> isClosureEntry || isDictCall
                 || isRtsCall
  RegIndexAddr   -> isClosureTableLookup
  _              -> False
  where
    -- Heap check: cmp <r>, x28
    isHeapCheck :: Bool
    isHeapCheck = case prevInstr of
      Just (Cmp _ (OpReg X28)) -> True
      _                        -> False

    -- Nursery check: cmp + recent ldr from [x19, #offset]
    isNurseryCheck :: Bool
    isNurseryCheck = case prevInstr of
      Just (Cmp _ (OpReg _)) ->
        any isBaseRegLoad recentInstrs5
      _ -> False

    isBaseRegLoad :: Instr -> Bool
    isBaseRegLoad instr = case instr of
      Ldr _ (BaseImm X19 _)  -> True
      Ldur _ (BaseImm X19 _) -> True
      _                      -> False

    -- Tag check patterns
    isTagCheck :: Bool
    isTagCheck = case prevInstr of
      Just (Tst _ (OpImm 7)) -> True
      Just (Cmp _ (OpImm _)) ->
        any isTagMask recentInstrs5
      Just (Cmp r1 (OpReg r2)) ->
        any (isTagMaskFor r1) recentInstrs5
        || any (isTagMaskFor r2) recentInstrs5
      _ -> case nctInstr f of
        Cbnz reg _ ->
          any (isTagMaskFor reg) recentInstrs5
        Cbz reg _ ->
          any (isTagMaskFor reg) recentInstrs5
        _ -> False

    isTagMask :: Instr -> Bool
    isTagMask instr = case instr of
      And _ _ (OpImm 7) -> True
      _                 -> False

    isTagMaskFor :: Reg -> Instr -> Bool
    isTagMaskFor reg instr = case instr of
      And r _ (OpImm 7) -> r == reg
      _                 -> False

    -- Arity/closure-type check
    isArityCheck :: Bool
    isArityCheck = case prevInstr of
      Just (Cmp _ (OpImm _)) ->
        any isInfoTableLoad recentInstrs5
      Just (Cmp r1 (OpReg r2)) ->
        any (isInfoTableLoadFor r1) recentInstrs5
        || any (isInfoTableLoadFor r2) recentInstrs5
      _ -> False

    isInfoTableLoad :: Instr -> Bool
    isInfoTableLoad instr = case instr of
      Ldur _ (BaseImm _ off) -> off < 0
      Ldr _ (BaseImm _ off)  -> off < 0
      _                      -> False

    isInfoTableLoadFor :: Reg -> Instr -> Bool
    isInfoTableLoadFor reg instr = case instr of
      Ldur r (BaseImm _ off) ->
        samePhysicalReg r reg && off < 0
      Ldr r (BaseImm _ off) ->
        samePhysicalReg r reg && off < 0
      _ -> False

    -- CAF check: cbz/cbnz x0 after bl _newCAF
    isCafCheck :: Bool
    isCafCheck = case nctInstr f of
      Cbz X0 _  -> any isCafCall recentInstrs5
      Cbnz X0 _ -> any isCafCall recentInstrs5
      Cbz reg _ -> any isCafCall recentInstrs5
        && any (isCafResultMove reg) recentInstrs5
      Cbnz reg _ -> any isCafCall recentInstrs5
        && any (isCafResultMove reg) recentInstrs5
      _ -> False

    isCafCall :: Instr -> Bool
    isCafCall instr = case instr of
      Bl label -> "_newCAF" `T.isSuffixOf` label
      _        -> False

    isCafResultMove :: Reg -> Instr -> Bool
    isCafResultMove reg instr = case instr of
      Mov r (OpReg X0) -> r == reg
      _                -> False

    -- Closure entry: ldr/ldur to reg, then blr/br reg
    isClosureEntry :: Bool
    isClosureEntry = case nctInstr f of
      Blr reg -> any (isRegLoad reg) bbInstrs
      Br reg  -> any (isRegLoad reg) bbInstrs
      _       -> False

    -- Dictionary/vtable call
    isDictCall :: Bool
    isDictCall = case nctInstr f of
      Blr reg -> any (isDictLoad reg) bbInstrs
      Br reg  -> any (isDictLoad reg) bbInstrs
      _       -> False

    isRegLoad :: Reg -> Instr -> Bool
    isRegLoad reg instr = case instr of
      Ldr r (BaseImm _ _)      -> r == reg
      Ldr r (PreIndex _ _)     -> r == reg
      Ldr r (PostIndex _ _)    -> r == reg
      Ldur r (BaseImm _ _)     -> r == reg
      Ldp r1 r2 (BaseImm _ _) ->
        r1 == reg || r2 == reg
      _ -> False

    isDictLoad :: Reg -> Instr -> Bool
    isDictLoad reg instr = case instr of
      Ldr r (BaseImm _ off)  ->
        r == reg && off > 0
      Ldr r (PreIndex _ off) ->
        r == reg && off > 0
      Ldr r (PostIndex _ off) ->
        r == reg && off > 0
      _ -> False

    -- RTS call: adrp <reg>, _stg_* or STG stack load
    isRtsCall :: Bool
    isRtsCall = case nctInstr f of
      Blr reg -> any (isRtsSymbolLoad reg) bbInstrs
        || any (isStgStackLoad reg) bbInstrs
      Br reg -> any (isRtsSymbolLoad reg) bbInstrs
        || any (isStgStackLoad reg) bbInstrs
      _ -> False

    isRtsSymbolLoad :: Reg -> Instr -> Bool
    isRtsSymbolLoad reg instr = case instr of
      Adrp r label ->
        r == reg && "_stg_" `T.isInfixOf` label
      _ -> False

    isStgStackLoad :: Reg -> Instr -> Bool
    isStgStackLoad reg instr = case instr of
      Ldr r (BaseImm X20 _)  -> r == reg
      Ldr r (BaseImm X19 _)  -> r == reg
      Ldur r (BaseImm X20 _) -> r == reg
      Ldur r (BaseImm X19 _) -> r == reg
      _                      -> False

    -- Closure table lookup
    isClosureTableLookup :: Bool
    isClosureTableLookup = case getBaseReg (nctInstr f) of
      Nothing  -> False
      Just reg ->
        any (isClosureTableLoad reg) bbInstrs

    getBaseReg :: Instr -> Maybe Reg
    getBaseReg instr = case instr of
      Ldr _ addr  -> baseOfRegIndex addr
      Ldrb _ addr -> baseOfRegIndex addr
      Ldrh _ addr -> baseOfRegIndex addr
      Str _ addr  -> baseOfRegIndex addr
      Strb _ addr -> baseOfRegIndex addr
      Strh _ addr -> baseOfRegIndex addr
      _           -> Nothing

    baseOfRegIndex :: AddrMode -> Maybe Reg
    baseOfRegIndex addr = case addr of
      BaseReg base _        -> Just base
      BaseRegShift base _ _ -> Just base
      BaseRegExtend base _ _ -> Just base
      _                     -> Nothing

    isClosureTableLoad :: Reg -> Instr -> Bool
    isClosureTableLoad reg instr = case instr of
      Adrp r label ->
        samePhysicalReg r reg
        && "_closure_tbl" `T.isInfixOf` label
      _ -> False

    -- Helpers for line context
    prevInstr :: Maybe Instr
    prevInstr = do
      prevLine <- IntMap.lookup
        (nctLine f - 1) lineMap
      lineInstr prevLine

    recentInstrs5 :: [Instr]
    recentInstrs5 = recentInstrs 5

    recentInstrs :: Int -> [Instr]
    recentInstrs n =
      [ instr
      | offset <- [1..n]
      , Just ln <- [IntMap.lookup
          (nctLine f - offset) lineMap]
      , Just instr <- [lineInstr ln]
      ]

    -- All instructions in current basic block
    bbInstrs :: [Instr]
    bbInstrs = go (nctLine f - 1)
      where
        go lnum
          | lnum <= 0 = []
          | otherwise =
              case IntMap.lookup lnum lineMap of
                Nothing -> []
                Just ln -> case lineLabel ln of
                  Just lbl | isBBLabel lbl -> []
                  _ -> case lineInstr ln of
                    Just instr ->
                      instr : go (lnum - 1)
                    Nothing -> go (lnum - 1)

    isBBLabel :: Text -> Bool
    isBBLabel lbl = "LBB" `T.isPrefixOf` lbl

-- | Check if two registers refer to the same physical
-- register. W and X variants of the same number are the
-- same physical register.
samePhysicalReg :: Reg -> Reg -> Bool
samePhysicalReg r1 r2 =
  r1 == r2 || physNum r1 == physNum r2
  where
    physNum :: Reg -> Maybe Int
    physNum r = case r of
      X0  -> Just 0;  W0  -> Just 0
      X1  -> Just 1;  W1  -> Just 1
      X2  -> Just 2;  W2  -> Just 2
      X3  -> Just 3;  W3  -> Just 3
      X4  -> Just 4;  W4  -> Just 4
      X5  -> Just 5;  W5  -> Just 5
      X6  -> Just 6;  W6  -> Just 6
      X7  -> Just 7;  W7  -> Just 7
      X8  -> Just 8;  W8  -> Just 8
      X9  -> Just 9;  W9  -> Just 9
      X10 -> Just 10; W10 -> Just 10
      X11 -> Just 11; W11 -> Just 11
      X12 -> Just 12; W12 -> Just 12
      X13 -> Just 13; W13 -> Just 13
      X14 -> Just 14; W14 -> Just 14
      X15 -> Just 15; W15 -> Just 15
      X16 -> Just 16; W16 -> Just 16
      X17 -> Just 17; W17 -> Just 17
      X18 -> Just 18; W18 -> Just 18
      X19 -> Just 19; W19 -> Just 19
      X20 -> Just 20; W20 -> Just 20
      X21 -> Just 21; W21 -> Just 21
      X22 -> Just 22; W22 -> Just 22
      X23 -> Just 23; W23 -> Just 23
      X24 -> Just 24; W24 -> Just 24
      X25 -> Just 25; W25 -> Just 25
      X26 -> Just 26; W26 -> Just 26
      X27 -> Just 27; W27 -> Just 27
      X28 -> Just 28; W28 -> Just 28
      X29 -> Just 29; W29 -> Just 29
      X30 -> Just 30; W30 -> Just 30
      _   -> Nothing

-- | Z-encode a human-readable Haskell symbol for GHC
-- assembly lookup.
--
-- Input format: @\<package\>:\<Module.Path\>:\<identifier\>@
--
-- Output: @_\<z-pkg\>_\<z-mod\>_\<z-id\>_info$def@
zEncodeSymbol :: Text -> Either Text Text
zEncodeSymbol input =
  case T.splitOn ":" input of
    [pkg, modPath, ident] ->
      let encoded = T.intercalate "_"
            [ zEncodePart pkg
            , zEncodePart modPath
            , zEncodePart ident
            ]
      in  Right ("_" <> encoded <> "_info$def")
    parts ->
      Left $ "Invalid symbol format: expected "
        <> "<package>:<Module.Path>:<id>, got "
        <> T.pack (show (length parts))
        <> " parts"

-- | Z-encode a single component.
zEncodePart :: Text -> Text
zEncodePart = T.concatMap encodeChar
  where
    encodeChar c = case c of
      '-'  -> "zm"
      '.'  -> "zi"
      '_'  -> "zu"
      'z'  -> "zz"
      'Z'  -> "ZZ"
      '$'  -> "zd"
      '\'' -> "zq"
      '#'  -> "zh"
      _    -> T.singleton c
