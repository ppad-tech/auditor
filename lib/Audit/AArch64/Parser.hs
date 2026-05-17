{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64.Parser
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Parser for AArch64 assembly.

module Audit.AArch64.Parser (
    parseAsm
  , ParseError
  , showParseError
  ) where

import Audit.AArch64.Types
import Control.Monad (void)
import Data.Char (isAlphaNum)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Void (Void)
import Text.Megaparsec hiding (ParseError)
import Text.Megaparsec.Char
import qualified Text.Megaparsec.Char.Lexer as L

type Parser = Parsec Void Text
type ParseError = ParseErrorBundle Text Void

-- | Parse assembly source into a list of lines.
parseAsm :: Text -> Either ParseError [Line]
parseAsm = parse (many pLine <* eof) "<asm>"

-- | Format a parse error succinctly (no giant input dump).
showParseError :: ParseError -> String
showParseError = errorBundlePretty

-- Space consumer (skips horizontal whitespace and comments, not newlines).
sc :: Parser ()
sc = L.space
  hspace1
  (L.skipLineComment "//")
  (L.skipBlockComment "/*" "*/")

-- Lexeme wrapper.
lexeme :: Parser a -> Parser a
lexeme = L.lexeme sc

-- Parse a single line.
pLine :: Parser Line
pLine = do
  pos <- getSourcePos
  let ln = unPos (sourceLine pos)
  hspace  -- Skip leading horizontal whitespace only
  choice
    [ pDirectiveLine ln
    , pLabelOrInstrLine ln
    , pEmptyLine ln
    ]

pEmptyLine :: Int -> Parser Line
pEmptyLine ln = do
  void (optional pComment)
  void eol  -- Must consume actual newline
  pure (Line ln Nothing Nothing)

pComment :: Parser ()
pComment = do
  void (choice [string "//", string ";", string "@"])
  void (takeWhileP Nothing (/= '\n'))

pDirectiveLine :: Int -> Parser Line
pDirectiveLine ln = do
  void (char '.')
  void (takeWhileP Nothing (\c -> c /= '\n'))
  void (optional eol)
  pure (Line ln Nothing Nothing)

-- Combined parser for label or instruction lines.
-- Parses the leading identifier once, then branches on ':'.
pLabelOrInstrLine :: Int -> Parser Line
pLabelOrInstrLine ln = do
  name <- pIdentifier
  mColon <- optional (char ':')
  case mColon of
    Just _ -> do
      -- Label line: name is the label
      hspace
      mInstr <- optional pInstr
      hspace
      void (optional pComment)
      void (optional eol)
      pure (Line ln (Just name) mInstr)
    Nothing -> do
      -- Instruction line: name must look like a valid mnemonic.
      -- Guard: mnemonics start with alphanumeric or '.' (not '_' etc.)
      case T.uncons name of
        Just (c, _) | isAlphaNum c || c == '.' -> do
          sc
          instr <- parseByMnemonic (T.toLower name)
          hspace
          void (optional pComment)
          void (optional eol)
          pure (Line ln Nothing (Just instr))
        _ -> fail "not a valid mnemonic"

pIdentifier :: Parser Text
pIdentifier = do
  c <- satisfy isIdentStart
  cs <- takeWhileP Nothing isIdentChar
  pure (T.cons c cs)
  where
    isIdentStart c = c == '_' || c == '.' || c == 'L' ||
                     (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
    -- GHC NCG uses many special chars in symbols (operators, types, etc.)
    -- Note: ':' excluded here (label terminator); use pSymbolIdent for refs
    isIdentChar c = isAlphaNum c || c `elem` ("_.$'#()[]+-*/<>=!|&^~" :: String)

-- | Like pIdentifier but allows ':' for GHC operator symbols (e.g., _:_con_info)
pSymbolIdent :: Parser Text
pSymbolIdent = do
  c <- satisfy isIdentStart
  cs <- takeWhileP Nothing isIdentChar
  pure (T.cons c cs)
  where
    isIdentStart c = c == '_' || c == '.' || c == 'L' ||
                     (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
    -- Include ':' for GHC operator symbols like _:_con_info
    isIdentChar c = isAlphaNum c || c `elem` ("_.$'#()[]+-*/<>=!|&^~:" :: String)

pInstr :: Parser Instr
pInstr = do
  mnem <- lexeme pMnemonic
  parseByMnemonic mnem

pMnemonic :: Parser Text
pMnemonic = do
  cs <- takeWhile1P Nothing isIdentChar
  pure (T.toLower cs)
  where
    isIdentChar c = isAlphaNum c || c == '.'

parseByMnemonic :: Text -> Parser Instr
parseByMnemonic m = case m of
  -- Data movement
  "mov"  -> Mov <$> pReg <*> (pComma *> pOperand)
  "movz" -> Movz <$> pReg <*> (pComma *> pImm) <*> optional (pComma *> pShift)
  "movk" -> Movk <$> pReg <*> (pComma *> pImm) <*> optional (pComma *> pShift)
  "movn" -> Movn <$> pReg <*> (pComma *> pImm) <*> optional (pComma *> pShift)

  -- Arithmetic
  "add"  -> Add <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "sub"  -> Sub <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "adds" -> Adds <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "subs" -> Subs <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "adc"  -> Adc <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
  "adcs" -> Adcs <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
  "sbc"  -> Sbc <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
  "neg"  -> Neg <$> pReg <*> (pComma *> pOperand)
  "negs" -> Negs <$> pReg <*> (pComma *> pOperand)
  "mul"  -> Mul <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
  "mneg" -> Mneg <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
  "madd" -> Madd <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
                 <*> (pComma *> pReg)
  "msub" -> Msub <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
                 <*> (pComma *> pReg)
  "umulh" -> Umulh <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
  "smulh" -> Smulh <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
  "udiv" -> Udiv <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
  "sdiv" -> Sdiv <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)

  -- Logical
  "and"  -> And <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "orr"  -> Orr <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "eor"  -> Eor <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "bic"  -> Bic <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "mvn"  -> Mvn <$> pReg <*> (pComma *> pOperand)
  "tst"  -> Tst <$> pReg <*> (pComma *> pOperand)

  -- Shifts
  "lsl"  -> Lsl <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "lsr"  -> Lsr <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "asr"  -> Asr <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)
  "ror"  -> Ror <$> pReg <*> (pComma *> pReg) <*> (pComma *> pOperand)

  -- Bit manipulation
  "ubfx" -> Ubfx <$> pReg <*> (pComma *> pReg) <*> (pComma *> pInt)
                 <*> (pComma *> pInt)
  "sbfx" -> Sbfx <$> pReg <*> (pComma *> pReg) <*> (pComma *> pInt)
                 <*> (pComma *> pInt)
  "bfi"  -> Bfi <$> pReg <*> (pComma *> pReg) <*> (pComma *> pInt)
                <*> (pComma *> pInt)
  "extr" -> Extr <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
                 <*> (pComma *> pInt)

  -- Address generation
  "adr"  -> Adr <$> pReg <*> (pComma *> pSymbolRef)
  "adrp" -> Adrp <$> pReg <*> (pComma *> pSymbolRef)

  -- Load/Store
  "ldr"  -> Ldr <$> pReg <*> (pComma *> pAddrMode)
  "ldrb" -> Ldrb <$> pReg <*> (pComma *> pAddrMode)
  "ldrh" -> Ldrh <$> pReg <*> (pComma *> pAddrMode)
  "ldrsb" -> Ldrsb <$> pReg <*> (pComma *> pAddrMode)
  "ldrsh" -> Ldrsh <$> pReg <*> (pComma *> pAddrMode)
  "ldrsw" -> Ldrsw <$> pReg <*> (pComma *> pAddrMode)
  "ldur" -> Ldur <$> pReg <*> (pComma *> pAddrMode)
  "str"  -> Str <$> pReg <*> (pComma *> pAddrMode)
  "strb" -> Strb <$> pReg <*> (pComma *> pAddrMode)
  "strh" -> Strh <$> pReg <*> (pComma *> pAddrMode)
  "stur" -> Stur <$> pReg <*> (pComma *> pAddrMode)
  "ldp"  -> Ldp <$> pReg <*> (pComma *> pReg) <*> (pComma *> pAddrMode)
  "stp"  -> Stp <$> pReg <*> (pComma *> pReg) <*> (pComma *> pAddrMode)

  -- Acquire/release loads and stores
  "ldar"  -> Ldar <$> pReg <*> (pComma *> pAddrMode)
  "ldarb" -> Ldarb <$> pReg <*> (pComma *> pAddrMode)
  "ldarh" -> Ldarh <$> pReg <*> (pComma *> pAddrMode)
  "stlr"  -> Stlr <$> pReg <*> (pComma *> pAddrMode)
  "stlrb" -> Stlrb <$> pReg <*> (pComma *> pAddrMode)
  "stlrh" -> Stlrh <$> pReg <*> (pComma *> pAddrMode)

  -- Exclusive loads and stores
  "ldxr"  -> Ldxr <$> pReg <*> (pComma *> pAddrMode)
  "ldxrb" -> Ldxrb <$> pReg <*> (pComma *> pAddrMode)
  "ldxrh" -> Ldxrh <$> pReg <*> (pComma *> pAddrMode)
  "stxr"  -> Stxr <$> pReg <*> (pComma *> pReg) <*> (pComma *> pAddrMode)
  "stxrb" -> Stxrb <$> pReg <*> (pComma *> pReg) <*> (pComma *> pAddrMode)
  "stxrh" -> Stxrh <$> pReg <*> (pComma *> pReg) <*> (pComma *> pAddrMode)

  -- Acquire-exclusive loads and release-exclusive stores
  "ldaxr"  -> Ldaxr <$> pReg <*> (pComma *> pAddrMode)
  "ldaxrb" -> Ldaxrb <$> pReg <*> (pComma *> pAddrMode)
  "ldaxrh" -> Ldaxrh <$> pReg <*> (pComma *> pAddrMode)
  "stlxr"  -> Stlxr <$> pReg <*> (pComma *> pReg) <*> (pComma *> pAddrMode)
  "stlxrb" -> Stlxrb <$> pReg <*> (pComma *> pReg) <*> (pComma *> pAddrMode)
  "stlxrh" -> Stlxrh <$> pReg <*> (pComma *> pReg) <*> (pComma *> pAddrMode)

  -- Compare and select
  "cmp"  -> Cmp <$> pReg <*> (pComma *> pOperand)
  "cmn"  -> Cmn <$> pReg <*> (pComma *> pOperand)
  "csel" -> Csel <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
                 <*> (pComma *> pCondCode)
  "csinc" -> Csinc <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
                   <*> (pComma *> pCondCode)
  "csinv" -> Csinv <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
                   <*> (pComma *> pCondCode)
  "csneg" -> Csneg <$> pReg <*> (pComma *> pReg) <*> (pComma *> pReg)
                   <*> (pComma *> pCondCode)
  "cset" -> Cset <$> pReg <*> (pComma *> pCondCode)
  "cinc" -> Cinc <$> pReg <*> (pComma *> pReg) <*> (pComma *> pCondCode)

  -- Branches
  "b"    -> B <$> pSymbolRef
  "b.eq" -> BCond "eq" <$> pSymbolRef
  "b.ne" -> BCond "ne" <$> pSymbolRef
  "b.lt" -> BCond "lt" <$> pSymbolRef
  "b.le" -> BCond "le" <$> pSymbolRef
  "b.gt" -> BCond "gt" <$> pSymbolRef
  "b.ge" -> BCond "ge" <$> pSymbolRef
  "b.hi" -> BCond "hi" <$> pSymbolRef
  "b.hs" -> BCond "hs" <$> pSymbolRef
  "b.lo" -> BCond "lo" <$> pSymbolRef
  "b.ls" -> BCond "ls" <$> pSymbolRef
  "b.mi" -> BCond "mi" <$> pSymbolRef
  "b.pl" -> BCond "pl" <$> pSymbolRef
  "b.vs" -> BCond "vs" <$> pSymbolRef
  "b.vc" -> BCond "vc" <$> pSymbolRef
  "b.cc" -> BCond "cc" <$> pSymbolRef
  "b.cs" -> BCond "cs" <$> pSymbolRef
  "bl"   -> Bl <$> pSymbolRef
  "blr"  -> Blr <$> pReg
  "br"   -> Br <$> pReg
  "ret"  -> Ret <$> optional pReg
  "cbz"  -> Cbz <$> pReg <*> (pComma *> pSymbolRef)
  "cbnz" -> Cbnz <$> pReg <*> (pComma *> pSymbolRef)
  "tbz"  -> Tbz <$> pReg <*> (pComma *> pInt) <*> (pComma *> pSymbolRef)
  "tbnz" -> Tbnz <$> pReg <*> (pComma *> pInt) <*> (pComma *> pSymbolRef)

  -- System
  "nop"  -> pure Nop
  "svc"  -> Svc <$> pImm

  -- Fallback: store as Other
  _      -> Other m <$> pRemainingOperands

pRemainingOperands :: Parser [Text]
pRemainingOperands = do
  rest <- takeWhileP Nothing (\c -> c /= '\n' && c /= ';' && c /= '/')
  let trimmed = T.strip rest
  if T.null trimmed
    then pure []
    else pure (map T.strip (T.splitOn "," trimmed))

pComma :: Parser ()
pComma = void (lexeme (char ','))

-- Dispatch on first character to avoid trying all register types.
-- All alternatives use try to ensure pReg doesn't consume on total failure,
-- allowing callers to try pSymbolRef or other alternatives.
pReg :: Parser Reg
pReg = lexeme $ do
  c <- lookAhead anySingle
  case c of
    'x' -> try pXReg <|> try (XZR <$ string' "xzr")
    'X' -> try pXReg <|> try (XZR <$ string' "xzr")
    'w' -> try pWReg <|> try (WZR <$ string' "wzr")
    'W' -> try pWReg <|> try (WZR <$ string' "wzr")
    'd' -> try pDReg
    'D' -> try pDReg
    's' -> try pSReg <|> try (SP <$ string' "sp")
    'S' -> try pSReg <|> try (SP <$ string' "sp")
    'q' -> try pQReg
    'Q' -> try pQReg
    'f' -> try (X29 <$ string' "fp")
    'F' -> try (X29 <$ string' "fp")
    'l' -> try (X30 <$ string' "lr")
    'L' -> try (X30 <$ string' "lr")
    _   -> fail "not a register"

pXReg :: Parser Reg
pXReg = do
  void (char' 'x')
  n <- L.decimal
  case n :: Int of
    0  -> pure X0;  1  -> pure X1;  2  -> pure X2;  3  -> pure X3
    4  -> pure X4;  5  -> pure X5;  6  -> pure X6;  7  -> pure X7
    8  -> pure X8;  9  -> pure X9;  10 -> pure X10; 11 -> pure X11
    12 -> pure X12; 13 -> pure X13; 14 -> pure X14; 15 -> pure X15
    16 -> pure X16; 17 -> pure X17; 18 -> pure X18; 19 -> pure X19
    20 -> pure X20; 21 -> pure X21; 22 -> pure X22; 23 -> pure X23
    24 -> pure X24; 25 -> pure X25; 26 -> pure X26; 27 -> pure X27
    28 -> pure X28; 29 -> pure X29; 30 -> pure X30
    _  -> fail "invalid x register number"

pWReg :: Parser Reg
pWReg = do
  void (char' 'w')
  n <- L.decimal
  case n :: Int of
    0  -> pure W0;  1  -> pure W1;  2  -> pure W2;  3  -> pure W3
    4  -> pure W4;  5  -> pure W5;  6  -> pure W6;  7  -> pure W7
    8  -> pure W8;  9  -> pure W9;  10 -> pure W10; 11 -> pure W11
    12 -> pure W12; 13 -> pure W13; 14 -> pure W14; 15 -> pure W15
    16 -> pure W16; 17 -> pure W17; 18 -> pure W18; 19 -> pure W19
    20 -> pure W20; 21 -> pure W21; 22 -> pure W22; 23 -> pure W23
    24 -> pure W24; 25 -> pure W25; 26 -> pure W26; 27 -> pure W27
    28 -> pure W28; 29 -> pure W29; 30 -> pure W30
    _  -> fail "invalid w register number"

pDReg :: Parser Reg
pDReg = do
  void (char' 'd')
  n <- L.decimal
  case n :: Int of
    0  -> pure D0;  1  -> pure D1;  2  -> pure D2;  3  -> pure D3
    4  -> pure D4;  5  -> pure D5;  6  -> pure D6;  7  -> pure D7
    8  -> pure D8;  9  -> pure D9;  10 -> pure D10; 11 -> pure D11
    12 -> pure D12; 13 -> pure D13; 14 -> pure D14; 15 -> pure D15
    16 -> pure D16; 17 -> pure D17; 18 -> pure D18; 19 -> pure D19
    20 -> pure D20; 21 -> pure D21; 22 -> pure D22; 23 -> pure D23
    24 -> pure D24; 25 -> pure D25; 26 -> pure D26; 27 -> pure D27
    28 -> pure D28; 29 -> pure D29; 30 -> pure D30; 31 -> pure D31
    _  -> fail "invalid d register number"

pSReg :: Parser Reg
pSReg = do
  void (char' 's')
  n <- L.decimal
  case n :: Int of
    0  -> pure S0;  1  -> pure S1;  2  -> pure S2;  3  -> pure S3
    4  -> pure S4;  5  -> pure S5;  6  -> pure S6;  7  -> pure S7
    8  -> pure S8;  9  -> pure S9;  10 -> pure S10; 11 -> pure S11
    12 -> pure S12; 13 -> pure S13; 14 -> pure S14; 15 -> pure S15
    16 -> pure S16; 17 -> pure S17; 18 -> pure S18; 19 -> pure S19
    20 -> pure S20; 21 -> pure S21; 22 -> pure S22; 23 -> pure S23
    24 -> pure S24; 25 -> pure S25; 26 -> pure S26; 27 -> pure S27
    28 -> pure S28; 29 -> pure S29; 30 -> pure S30; 31 -> pure S31
    _  -> fail "invalid s register number"

pQReg :: Parser Reg
pQReg = do
  void (char' 'q')
  n <- L.decimal
  case n :: Int of
    0  -> pure Q0;  1  -> pure Q1;  2  -> pure Q2;  3  -> pure Q3
    4  -> pure Q4;  5  -> pure Q5;  6  -> pure Q6;  7  -> pure Q7
    8  -> pure Q8;  9  -> pure Q9;  10 -> pure Q10; 11 -> pure Q11
    12 -> pure Q12; 13 -> pure Q13; 14 -> pure Q14; 15 -> pure Q15
    16 -> pure Q16; 17 -> pure Q17; 18 -> pure Q18; 19 -> pure Q19
    20 -> pure Q20; 21 -> pure Q21; 22 -> pure Q22; 23 -> pure Q23
    24 -> pure Q24; 25 -> pure Q25; 26 -> pure Q26; 27 -> pure Q27
    28 -> pure Q28; 29 -> pure Q29; 30 -> pure Q30; 31 -> pure Q31
    _  -> fail "invalid q register number"

pOperand :: Parser Operand
pOperand = choice
  [ try (OpAddr <$> pAddrMode)
  , try pRegOrShiftedReg
  , OpImm <$> pImmShifted
  , OpLabel <$> pSymbolRef
  ]

-- | Like pImm but accepts the AArch64 shifted-immediate form
-- (e.g., @#16, lsl #12@) and folds the shift into the value.
-- Only LSL/LSR/ASR by an explicit amount are recognised.
pImmShifted :: Parser Integer
pImmShifted = do
  n <- pImm
  mSh <- optional (try (pComma *> pImmShiftOp))
  pure $ case mSh of
    Nothing       -> n
    Just (op, k)  -> case op of
      ShL -> n * (2 ^ k)
      ShR -> n `div` (2 ^ k)  -- LSR on a literal: arithmetic floor div
      ShA -> n `div` (2 ^ k)  -- ASR likewise (sign preserved by div)

data ImmShiftOp = ShL | ShR | ShA

pImmShiftOp :: Parser (ImmShiftOp, Int)
pImmShiftOp = lexeme $ choice
  [ (,) ShL <$> (string' "lsl" *> sc *> pShiftAmt)
  , (,) ShR <$> (string' "lsr" *> sc *> pShiftAmt)
  , (,) ShA <$> (string' "asr" *> sc *> pShiftAmt)
  ]

-- Parse register once, then optionally check for
-- shift or extend suffix.
pRegOrShiftedReg :: Parser Operand
pRegOrShiftedReg = do
  r <- pReg
  mMod <- optional (pComma *> pShiftOrExtend)
  pure $ case mMod of
    Just (Left sh)  -> OpShiftedReg r sh
    Just (Right ex) -> OpExtendedReg r ex
    Nothing         -> OpReg r

pImm :: Parser Integer
pImm = lexeme $ do
  void (optional (char '#'))
  signed pNumber
  where
    pNumber = try pHex <|> L.decimal
    pHex = string' "0x" *> L.hexadecimal  -- case-insensitive

signed :: Parser Integer -> Parser Integer
signed p = do
  neg <- optional (char '-')
  n <- p
  case neg of
    Just _  -> pure (negate n)
    Nothing -> pure n

pInt :: Parser Int
pInt = lexeme $ do
  void (optional (char '#'))
  fromInteger <$> signed L.decimal

pShift :: Parser Shift
pShift = lexeme $ choice
  [ LSL <$> (string' "lsl" *> sc *> pShiftAmt)
  , LSR <$> (string' "lsr" *> sc *> pShiftAmt)
  , ASR <$> (string' "asr" *> sc *> pShiftAmt)
  ]

pShiftAmt :: Parser Int
pShiftAmt = do
  void (optional (char '#'))
  fromInteger <$> L.decimal

pSymbolRef :: Parser Text
pSymbolRef = lexeme $ do
  -- Handle =literal, @PAGE, @PAGEOFF suffixes, etc.
  hasPrefix <- option False (True <$ char '=')
  name <- pSymbolIdent  -- Use pSymbolIdent to allow ':' in GHC symbols
  suffix <- optional pSymbolSuffix
  let base = if hasPrefix then T.cons '=' name else name
  pure (maybe base (base <>) suffix)

pSymbolSuffix :: Parser Text
pSymbolSuffix = do
  void (char '@')
  suf <- takeWhile1P Nothing isAlphaNum
  -- Optional addend like +2 or -3
  addend <- optional pAddend
  let base = T.cons '@' suf
  pure (maybe base (base <>) addend)

pAddend :: Parser Text
pAddend = do
  sign <- satisfy (\c -> c == '+' || c == '-')
  digits <- takeWhile1P Nothing isDigit
  pure (T.cons sign digits)
  where
    isDigit c = c >= '0' && c <= '9'

pCondCode :: Parser Text
pCondCode = lexeme $ takeWhile1P Nothing isAlphaNum

-- Dispatch by first char: '=' for literal, '[' for bracket address.
-- No try needed since char '=' doesn't consume on failure.
pAddrMode :: Parser AddrMode
pAddrMode = choice
  [ pLiteralAddr
  , pBracketAddr
  ]

pLiteralAddr :: Parser AddrMode
pLiteralAddr = Literal <$> (char '=' *> pIdentifier)

pBracketAddr :: Parser AddrMode
pBracketAddr = lexeme $ do
  void (char '[')
  sc
  base <- pReg
  sc
  innerMode <- optional (pComma *> pAddrModeInner)
  sc
  void (char ']')
  -- Check for pre-index ! or post-index offset
  preIdx <- option False (True <$ char '!')
  postIdx <- optional (try pPostIndex)
  case (innerMode, preIdx, postIdx) of
    (Nothing, False, Nothing) -> pure (BaseImm base 0)
    (Nothing, False, Just imm) -> pure (PostIndex base imm)
    (Just (Left (Left imm)), True, Nothing) -> pure (PreIndex base imm)
    (Just (Left (Left imm)), False, Nothing) -> pure (BaseImm base imm)
    (Just (Left (Right sym)), False, Nothing) -> pure (BaseSymbol base sym)
    (Just (Right (r, Nothing)), False, Nothing) -> pure (BaseReg base r)
    (Just (Right (r, Just (Left sh))), False, Nothing) -> pure (BaseRegShift base r sh)
    (Just (Right (r, Just (Right ext))), False, Nothing) -> pure (BaseRegExtend base r ext)
    _ -> fail "invalid addressing mode"

-- | Inner part of [base, ...] after the comma.
-- Left (Left imm) = immediate offset
-- Left (Right sym) = symbol offset (e.g., @PAGEOFF)
-- Right (reg, mod) = register with optional shift/extend
type AddrInner = Either (Either Integer Text) (Reg, Maybe (Either Shift Extend))

-- Parse the inner part of [base, ...] after the comma
pAddrModeInner :: Parser AddrInner
pAddrModeInner = choice
  [ Left . Left <$> pImm
  , try (Right <$> pRegWithModifier)
  , Left . Right <$> pSymbolRef
  ]

pRegWithModifier :: Parser (Reg, Maybe (Either Shift Extend))
pRegWithModifier = do
  r <- pReg
  modifier <- optional (pComma *> pShiftOrExtend)
  pure (r, modifier)

pShiftOrExtend :: Parser (Either Shift Extend)
pShiftOrExtend = choice
  [ Left <$> pShift
  , Right <$> pExtend
  ]

pExtend :: Parser Extend
pExtend = lexeme $ do
  ext <- choice
    [ UXTW <$ string' "uxtw"
    , SXTW <$ string' "sxtw"
    , UXTX <$ string' "uxtx"
    , SXTX <$ string' "sxtx"
    ]
  -- Optionally consume shift amount (e.g., #3) - ignored for taint analysis
  void $ optional (sc *> pImm)
  pure ext

pPostIndex :: Parser Integer
pPostIndex = do
  sc
  void (char ',')
  sc
  pImm
