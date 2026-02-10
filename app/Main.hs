{-# LANGUAGE OverloadedStrings #-}

module Main where

import Audit.AArch64 (AuditResult(..), Violation(..), ViolationReason(..),
                      auditFile, auditFileInterProc, parseFile, regName)
import Data.Aeson (encode)
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import Options.Applicative
import System.Exit (exitFailure, exitSuccess)

data Options = Options
  { optInput     :: !FilePath
  , optJson      :: !Bool
  , optQuiet     :: !Bool
  , optInterProc :: !Bool
  , optParseOnly :: !Bool
  } deriving (Eq, Show)

optParser :: Parser Options
optParser = Options
  <$> strOption
      ( long "input"
     <> short 'i'
     <> metavar "FILE"
     <> help "Input assembly file (.s)"
      )
  <*> switch
      ( long "json"
     <> short 'j'
     <> help "Output JSON format"
      )
  <*> switch
      ( long "quiet"
     <> short 'q'
     <> help "Suppress summary, only show violations"
      )
  <*> switch
      ( long "interproc"
     <> short 'p'
     <> help "Enable inter-procedural analysis"
      )
  <*> switch
      ( long "parse"
     <> help "Parse only, no analysis"
      )

optInfo :: ParserInfo Options
optInfo = info (optParser <**> helper)
  ( fullDesc
 <> progDesc "Audit AArch64 assembly for constant-time memory access"
 <> header "auditor - CT memory access auditor for AArch64"
  )

main :: IO ()
main = do
  opts <- execParser optInfo
  if optParseOnly opts
    then do
      result <- parseFile (optInput opts)
      case result of
        Left err -> do
          TIO.putStrLn $ "Error: " <> err
          exitFailure
        Right n -> do
          TIO.putStrLn $ "Parsed " <> T.pack (show n) <> " lines"
          exitSuccess
    else do
      let auditor = if optInterProc opts then auditFileInterProc else auditFile
      result <- auditor (optInput opts)
      case result of
        Left err -> do
          TIO.putStrLn $ "Error: " <> err
          exitFailure
        Right ar ->
          if optJson opts
            then outputJson ar
            else outputText opts ar

outputJson :: AuditResult -> IO ()
outputJson ar = BL.putStrLn (encode (arViolations ar))

outputText :: Options -> AuditResult -> IO ()
outputText opts ar = do
  let vs = arViolations ar
  mapM_ printViolation vs
  if optQuiet opts
    then pure ()
    else do
      TIO.putStrLn ""
      TIO.putStrLn $ "Lines checked:    " <> T.pack (show (arLinesChecked ar))
      TIO.putStrLn $ "Memory accesses:  " <> T.pack (show (arMemoryAccesses ar))
      TIO.putStrLn $ "Violations:       " <> T.pack (show (length vs))
  if null vs
    then exitSuccess
    else exitFailure

printViolation :: Violation -> IO ()
printViolation v = TIO.putStrLn $
  vSymbol v <> ":" <> T.pack (show (vLine v)) <> ": " <> reasonText (vReason v)

reasonText :: ViolationReason -> Text
reasonText r = case r of
  SecretBase reg   -> "secret base register " <> regName reg
  SecretIndex reg  -> "secret index register " <> regName reg
  UnknownBase reg  -> "unknown base register " <> regName reg
  UnknownIndex reg -> "unknown index register " <> regName reg
  NonConstOffset   -> "non-constant offset without masking"
