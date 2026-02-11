{-# LANGUAGE OverloadedStrings #-}

module Main where

import Audit.AArch64
  ( AuditResult(..), Violation(..), ViolationReason(..)
  , TaintConfig(..)
  , auditFile, auditFileInterProc
  , auditFileWithConfig, auditFileInterProcWithConfig
  , parseFile, regName, loadTaintConfig
  )
import Data.Aeson (encode)
import qualified Data.ByteString.Lazy.Char8 as BL
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import Options.Applicative
import System.Exit (exitFailure, exitSuccess)

data Options = Options
  { optInput          :: !FilePath
  , optJson           :: !Bool
  , optQuiet          :: !Bool
  , optInterProc      :: !Bool
  , optParseOnly      :: !Bool
  , optTaintConfig    :: !(Maybe FilePath)
  , optDisplayUnknown :: !Bool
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
  <*> optional (strOption
      ( long "taint-config"
     <> short 't'
     <> metavar "FILE"
     <> help "JSON file with per-function taint policies"
      ))
  <*> switch
      ( long "display-unknown"
     <> short 'u'
     <> help "Display unknown violations (only secret shown by default)"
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
      -- Load taint config if provided
      mcfg <- case optTaintConfig opts of
        Nothing -> pure (Right emptyConfig)
        Just path -> loadTaintConfig path
      case mcfg of
        Left err -> do
          TIO.putStrLn $ "Error loading taint config: " <> err
          exitFailure
        Right cfg -> do
          let auditor = selectAuditor opts cfg
          result <- auditor (optInput opts)
          case result of
            Left err -> do
              TIO.putStrLn $ "Error: " <> err
              exitFailure
            Right ar ->
              if optJson opts
                then outputJson opts ar
                else outputText opts ar
  where
    emptyConfig = TaintConfig Map.empty

    selectAuditor opts cfg
      | hasConfig && optInterProc opts = auditFileInterProcWithConfig cfg
      | hasConfig                      = auditFileWithConfig cfg
      | optInterProc opts              = auditFileInterProc
      | otherwise                      = auditFile
      where
        hasConfig = not (Map.null (tcPolicies cfg))

outputJson :: Options -> AuditResult -> IO ()
outputJson opts ar =
  let vs = filterViolations opts (arViolations ar)
  in  BL.putStrLn (encode vs)

outputText :: Options -> AuditResult -> IO ()
outputText opts ar = do
  let allVs = arViolations ar
      vs = filterViolations opts allVs
  mapM_ printViolation vs
  if optQuiet opts
    then pure ()
    else do
      TIO.putStrLn ""
      TIO.putStrLn $ "Lines checked:    " <> T.pack (show (arLinesChecked ar))
      TIO.putStrLn $ "Memory accesses:  " <> T.pack (show (arMemoryAccesses ar))
      TIO.putStrLn $ "Violations:       " <> T.pack (show (length vs))
      if not (optDisplayUnknown opts) && length vs < length allVs
        then TIO.putStrLn $ "  (hidden):       "
               <> T.pack (show (length allVs - length vs))
               <> " unknown (use -u to show)"
        else pure ()
  if null vs
    then exitSuccess
    else exitFailure

-- | Filter violations based on options.
-- By default, only secret violations are shown.
filterViolations :: Options -> [Violation] -> [Violation]
filterViolations opts
  | optDisplayUnknown opts = id
  | otherwise              = filter (isSecretViolation . vReason)

-- | Check if a violation reason is secret (not unknown).
isSecretViolation :: ViolationReason -> Bool
isSecretViolation r = case r of
  SecretBase _   -> True
  SecretIndex _  -> True
  UnknownBase _  -> False
  UnknownIndex _ -> False
  NonConstOffset -> True  -- Treat as secret-level concern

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
