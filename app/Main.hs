{-# LANGUAGE OverloadedStrings #-}

module Main where

import Audit.AArch64
  ( RuntimeConfig(..)
  , ghcRuntime, genericRuntime
  , AuditResult(..), Violation(..), ViolationReason(..)
  , TaintConfig(..)
  , NctReason(..), NctFinding(..)
  , nctLine, nctInstr, nctReason
  , LineMap, buildLineMap
  , SymbolScanResult(..), scanNct
  , buildCallGraph, allSymbols
  , reachableSymbols, reachingSymbols
  , symbolExists
  , auditFile, auditFileInterProc
  , auditFileWithConfig
  , auditFileInterProcWithConfig
  , parseFile, regName, loadTaintConfig
  , scanNctFile
  )
import Audit.AArch64.Parser (parseAsm)
import Audit.AArch64.Types (Instr)
import Data.Aeson (encode)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy.Char8 as BL
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8')
import qualified Data.Text.IO as TIO
import Options.Applicative
import System.Exit (exitFailure, exitSuccess)

data Runtime = Haskell | Generic
  deriving (Eq, Show)

data Options = Options
  { optInput          :: !FilePath
  , optJson           :: !Bool
  , optQuiet          :: !Bool
  , optInterProc      :: !Bool
  , optParseOnly      :: !Bool
  , optTaintConfig    :: !(Maybe FilePath)
  , optDisplayUnknown :: !Bool
  , optScanNct        :: !Bool
  , optNctDetail      :: !Bool
  , optShowRuntimePat :: !Bool
  , optSymbol         :: !(Maybe Text)
  , optZSymbol        :: !(Maybe Text)
  , optListSymbols    :: !Bool
  , optSymbolFilter   :: !(Maybe Text)
  , optCallers          :: !Bool
  , optAssumeSecPrivate :: !Bool
  , optRuntime          :: !Runtime
  } deriving (Eq, Show)

runtimeReader :: ReadM Runtime
runtimeReader = eitherReader $ \s -> case s of
  "haskell" -> Right Haskell
  "generic" -> Right Generic
  _         -> Left $
    "unknown runtime: " ++ s
    ++ " (expected haskell or generic)"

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
     <> help "Display unknown violations \
             \(only secret shown by default)"
      )
  <*> switch
      ( long "scan-nct"
     <> help "Scan for non-constant-time instructions \
             \(no taint analysis)"
      )
  <*> switch
      ( long "nct-detail"
     <> help "Show per-instruction details in NCT \
             \scan mode"
      )
  <*> ( switch
          ( long "show-runtime-patterns"
         <> help "Show runtime patterns in NCT scan \
                 \(hidden by default)"
          )
      <|> switch
          ( long "show-ghc-runtime"
         <> internal
          )
      )
  <*> optional (strOption
      ( long "symbol"
     <> short 's'
     <> metavar "SYMBOL"
     <> help "Analyze only this symbol and its callees \
             \(NCT scan mode)"
      ))
  <*> optional (strOption
      ( long "zsymbol"
     <> short 'z'
     <> metavar "SYMBOL"
     <> help "Human-readable symbol, auto z-encoded \
             \with _info$def \
             \(e.g., pkg-1.0:Mod.Sub:func)"
      ))
  <*> switch
      ( long "list-symbols"
     <> short 'l'
     <> help "List all function symbols in the \
             \assembly file"
      )
  <*> optional (strOption
      ( long "filter"
     <> short 'f'
     <> metavar "PATTERN"
     <> help "Filter symbols containing PATTERN \
             \(use with --list-symbols)"
      ))
  <*> switch
      ( long "callers"
     <> short 'c'
     <> help "Show callers instead of callees \
             \(use with --symbol)"
      )
  <*> ( switch
          ( long "assume-secondary-private"
         <> help "Treat untracked secondary stack \
                 \slots as private (default: public)"
          )
      <|> switch
          ( long "assume-stg-private"
         <> internal
          )
      )
  <*> option runtimeReader
      ( long "runtime"
     <> metavar "RUNTIME"
     <> value Haskell
     <> help "Runtime: haskell (default) or generic"
      )

optInfo :: ParserInfo Options
optInfo = info (optParser <**> helper)
  ( fullDesc
 <> progDesc "Audit AArch64 assembly for \
             \constant-time memory access"
 <> header "auditor - CT memory access auditor \
           \for AArch64"
  )

-- | Select runtime configuration from CLI option.
selectRuntime :: Runtime -> RuntimeConfig
selectRuntime Haskell = ghcRuntime
selectRuntime Generic = genericRuntime

main :: IO ()
main = do
  opts <- execParser optInfo
  let rt = selectRuntime (optRuntime opts)
  -- Compute effective symbol from --symbol or --zsymbol
  effSym <- case optZSymbol opts of
    Just zs -> case rtEncodeSymbol rt of
      Nothing -> do
        TIO.putStrLn
          "Error: --zsymbol requires a runtime \
          \with symbol encoding (use --runtime haskell)"
        exitFailure
      Just encoder -> case encoder zs of
        Left err -> do
          TIO.putStrLn $ "Error: " <> err
          exitFailure
        Right encoded -> pure (Just encoded)
    Nothing -> pure (optSymbol opts)
  let opts' = opts { optSymbol = effSym }
  if optListSymbols opts'
    then listSymbols rt opts'
    else if optParseOnly opts'
    then do
      result <- parseFile (optInput opts')
      case result of
        Left err -> do
          TIO.putStrLn $ "Error: " <> err
          exitFailure
        Right n -> do
          TIO.putStrLn $ "Parsed "
            <> T.pack (show n) <> " lines"
          exitSuccess
    else if optScanNct opts'
    then case optSymbol opts' of
      Just sym -> do
        result <- scanNctForSymbol rt opts' sym
        case result of
          Left err -> do
            TIO.putStrLn $ "Error: " <> err
            exitFailure
          Right ssr ->
            outputNctSymbol rt opts' ssr
      Nothing -> do
        result <- scanNctFile rt (optInput opts')
        case result of
          Left err -> do
            TIO.putStrLn $ "Error: " <> err
            exitFailure
          Right (lineMap, findings) ->
            outputNct rt opts' lineMap findings
    else do
      -- Load taint config if provided
      mcfg <- case optTaintConfig opts' of
        Nothing -> pure (Right emptyConfig)
        Just path -> loadTaintConfig path
      case mcfg of
        Left err -> do
          TIO.putStrLn $
            "Error loading taint config: " <> err
          exitFailure
        Right baseCfg -> do
          let assumeSec =
                not (optAssumeSecPrivate opts')
              cfg = baseCfg
                { tcAssumeStgPublic = assumeSec }
              auditor = selectAuditor rt opts' cfg
          result <- auditor (optInput opts')
          case result of
            Left err -> do
              TIO.putStrLn $ "Error: " <> err
              exitFailure
            Right ar ->
              if optJson opts'
                then outputJson opts' ar
                else outputText opts' ar
  where
    emptyConfig = TaintConfig Map.empty True

    selectAuditor rt opts cfg
      | needsConfig && optInterProc opts =
          auditFileInterProcWithConfig rt cfg
      | needsConfig =
          auditFileWithConfig rt cfg
      | optInterProc opts =
          auditFileInterProc rt
      | otherwise =
          auditFile rt
      where
        needsConfig =
          not (Map.null (tcPolicies cfg))
          || not (tcAssumeStgPublic cfg)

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
      TIO.putStrLn $ "Lines checked:    "
        <> T.pack (show (arLinesChecked ar))
      TIO.putStrLn $ "Memory accesses:  "
        <> T.pack (show (arMemoryAccesses ar))
      TIO.putStrLn $ "Violations:       "
        <> T.pack (show (length vs))
      if not (optDisplayUnknown opts)
           && length vs < length allVs
        then TIO.putStrLn $ "  (hidden):       "
               <> T.pack (show
                    (length allVs - length vs))
               <> " unknown (use -u to show)"
        else pure ()
  if null vs
    then exitSuccess
    else exitFailure

-- | List all function symbols in the assembly file.
-- With --symbol, lists callees (or callers with --callers).
listSymbols :: RuntimeConfig -> Options -> IO ()
listSymbols rt opts = do
  bs <- BS.readFile (optInput opts)
  case decodeUtf8' bs of
    Left err -> do
      TIO.putStrLn $ "Error: " <> T.pack (show err)
      exitFailure
    Right src ->
      case parseAsm src of
        Left _ -> do
          TIO.putStrLn "Error: parse failed"
          exitFailure
        Right lns -> do
          let cg = buildCallGraph rt lns
          case optSymbol opts of
            Just sym
              | not (symbolExists sym cg) -> do
                  TIO.putStrLn $
                    "Error: symbol not found: " <> sym
                  exitFailure
              | optCallers opts -> do
                  let callers = Set.toAscList
                        (reachingSymbols sym cg)
                  mapM_ TIO.putStrLn callers
                  if optQuiet opts
                    then pure ()
                    else TIO.putStrLn $
                      "\n" <> T.pack
                        (show (length callers))
                      <> " symbols can reach " <> sym
              | otherwise -> do
                  let callees = Set.toAscList
                        (reachableSymbols sym cg)
                  mapM_ TIO.putStrLn callees
                  if optQuiet opts
                    then pure ()
                    else TIO.putStrLn $
                      "\n" <> T.pack
                        (show (length callees))
                      <> " symbols reachable from "
                      <> sym
            Nothing -> do
              let syms = Set.toAscList (allSymbols cg)
                  filtered = case optSymbolFilter opts of
                    Nothing -> syms
                    Just pat ->
                      filter (T.isInfixOf pat) syms
              mapM_ TIO.putStrLn filtered
              if optQuiet opts
                then pure ()
                else TIO.putStrLn $
                  "\n" <> T.pack
                    (show (length filtered))
                  <> " symbols"

-- | NCT scan for a symbol (callees or callers based
-- on options).
scanNctForSymbol
  :: RuntimeConfig -> Options -> Text
  -> IO (Either Text SymbolScanResult)
scanNctForSymbol rt opts rootSym = do
  bs <- BS.readFile (optInput opts)
  case decodeUtf8' bs of
    Left err -> pure (Left (T.pack (show err)))
    Right src ->
      case parseAsm src of
        Left _ -> pure (Left "parse failed")
        Right lns -> do
          let cg = buildCallGraph rt lns
          if not (symbolExists rootSym cg)
            then pure (Left
              ("symbol not found: " <> rootSym))
            else do
              let syms = if optCallers opts
                    then reachingSymbols rootSym cg
                    else reachableSymbols rootSym cg
                  lineMap = buildLineMap lns
                  allFindings = scanNct rt lns
                  filtered = Map.filterWithKey
                    (\sym _ -> Set.member sym syms)
                    allFindings
              pure $ Right $ SymbolScanResult
                { ssrRootSymbol = rootSym
                , ssrReachable  = Set.size syms
                , ssrLineMap    = lineMap
                , ssrFindings   = filtered
                }

-- | Output NCT scan results for a specific symbol
-- and its callees.
outputNctSymbol :: RuntimeConfig -> Options
                -> SymbolScanResult -> IO ()
outputNctSymbol rt opts ssr = do
  let lineMap = ssrLineMap ssr
      findings = ssrFindings ssr
      showRt = optShowRuntimePat opts
      filterFn = rtFilterNct rt
      isRt = filterFn lineMap
      filterFindings =
        if showRt then id else filter (not . isRt)
      syms = [ (sym, filterFindings fs)
             | (sym, fs) <- Map.toList findings ]
      realSyms = filter (not . null . snd) syms
      total = sum (map (length . snd) realSyms)
  if optNctDetail opts
    then mapM_ (printNctDetail showRt isRt) realSyms
    else mapM_ (printNctSummary showRt isRt) realSyms
  if optQuiet opts
    then pure ()
    else do
      TIO.putStrLn ""
      TIO.putStrLn $ "Root symbol:       "
        <> ssrRootSymbol ssr
      TIO.putStrLn $ "Reachable symbols: "
        <> T.pack (show (ssrReachable ssr))
      TIO.putStrLn $ "With findings:     "
        <> T.pack (show (length realSyms))
      TIO.putStrLn $ "NCT findings:      "
        <> T.pack (show total)
  if total == 0
    then exitSuccess
    else exitFailure

-- | Output NCT scan results.
outputNct :: RuntimeConfig -> Options -> LineMap
          -> Map.Map Text [NctFinding] -> IO ()
outputNct rt opts lineMap findings = do
  let showRt = optShowRuntimePat opts
      filterFn = rtFilterNct rt
      isRt = filterFn lineMap
      filterFindings =
        if showRt then id else filter (not . isRt)
      syms = [ (sym, filterFindings fs)
             | (sym, fs) <- Map.toList findings ]
      realSyms = filter (not . null . snd) syms
      total = sum (map (length . snd) realSyms)
  if optNctDetail opts
    then mapM_ (printNctDetail showRt isRt) realSyms
    else mapM_ (printNctSummary showRt isRt) realSyms
  if optQuiet opts
    then pure ()
    else do
      TIO.putStrLn ""
      TIO.putStrLn $ "Functions scanned: "
        <> T.pack (show (length realSyms))
      TIO.putStrLn $ "NCT findings:      "
        <> T.pack (show total)
  if total == 0
    then exitSuccess
    else exitFailure

printNctSummary :: Bool -> (NctFinding -> Bool)
                -> (Text, [NctFinding]) -> IO ()
printNctSummary showRt isRt (sym, fs) = do
  TIO.putStrLn $ sym <> ": "
    <> T.pack (show (length fs))
  mapM_ (printFindingIndented showRt isRt) fs

printFindingIndented :: Bool -> (NctFinding -> Bool)
                     -> NctFinding -> IO ()
printFindingIndented showRt isRt f =
  let rtMatch = isRt f
      content = T.pack (show (nctLine f)) <> ": "
        <> nctReasonText (nctReason f) <> ": "
        <> instrText (nctInstr f)
      line = if showRt && rtMatch
             then "  (runtime) " <> content
             else "  " <> content
  in  TIO.putStrLn line

printNctDetail :: Bool -> (NctFinding -> Bool)
               -> (Text, [NctFinding]) -> IO ()
printNctDetail showRt isRt (sym, fs) =
  mapM_ (printFinding showRt isRt sym) fs

printFinding :: Bool -> (NctFinding -> Bool)
             -> Text -> NctFinding -> IO ()
printFinding showRt isRt sym f =
  let rtMatch = isRt f
      content = sym <> ":"
        <> T.pack (show (nctLine f)) <> ": "
        <> nctReasonText (nctReason f) <> ": "
        <> instrText (nctInstr f)
      line = if showRt && rtMatch
             then "(runtime) " <> content
             else content
  in  TIO.putStrLn line

nctReasonText :: NctReason -> Text
nctReasonText r = case r of
  CondBranch     -> "cond-branch"
  IndirectBranch -> "indirect-branch"
  Div            -> "div"
  RegIndexAddr   -> "reg-index"

instrText :: Instr -> Text
instrText instr = T.pack (show instr)

-- | Filter violations based on options.
-- By default, only secret violations are shown.
filterViolations :: Options -> [Violation]
                 -> [Violation]
filterViolations opts
  | optDisplayUnknown opts = id
  | otherwise = filter (isSecretViolation . vReason)

-- | Check if a violation reason is secret (not unknown).
isSecretViolation :: ViolationReason -> Bool
isSecretViolation r = case r of
  SecretBase _   -> True
  SecretIndex _  -> True
  UnknownBase _  -> False
  UnknownIndex _ -> False
  NonConstOffset -> True

printViolation :: Violation -> IO ()
printViolation v = TIO.putStrLn $
  vSymbol v <> ":" <> T.pack (show (vLine v))
  <> ": " <> reasonText (vReason v)

reasonText :: ViolationReason -> Text
reasonText r = case r of
  SecretBase reg   ->
    "secret base register " <> regName reg
  SecretIndex reg  ->
    "secret index register " <> regName reg
  UnknownBase reg  ->
    "unknown base register " <> regName reg
  UnknownIndex reg ->
    "unknown index register " <> regName reg
  NonConstOffset   ->
    "non-constant offset without masking"
