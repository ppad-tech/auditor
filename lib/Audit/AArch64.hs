{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- AArch64 constant-time memory access auditor.
--
-- This module provides static analysis for AArch64 assembly
-- to verify that memory accesses use only public
-- (non-secret-derived) addresses. This helps ensure
-- constant-time properties for cryptographic code.
--
-- Example usage:
--
-- @
-- import Audit.AArch64
-- import qualified Data.Text.IO as TIO
--
-- main = do
--   src <- TIO.readFile "foo.s"
--   case audit ghcRuntime "foo.s" src of
--     Left err -> putStrLn $ "Parse error: " ++ show err
--     Right result -> print result
-- @

module Audit.AArch64 (
    -- * Runtime configuration
    RuntimeConfig(..)
  , SecondaryStack(..)
  , ghcRuntime
  , genericRuntime

    -- * Main API
  , audit
  , auditInterProc
  , auditFile
  , auditFileInterProc
  , auditWithConfig
  , auditInterProcWithConfig
  , auditFileWithConfig
  , auditFileInterProcWithConfig
  , parseFile

    -- * NCT scanner
  , scanNct
  , scanNctFile
  , scanNctFileForSymbol
  , SymbolScanResult(..)
  , NctReason(..)
  , NctFinding(..)
    -- ** Runtime-aware filtering
  , LineMap
  , buildLineMap
  , filterRuntimePatterns
    -- ** GHC runtime classification (re-export)
  , isGhcRuntimeFinding
    -- ** Call graph
  , CallGraph
  , buildCallGraph
  , allSymbols
  , reachableSymbols
  , reachingSymbols
  , symbolExists

    -- * Results
  , AuditResult(..)
  , Violation(..)
  , ViolationReason(..)
  , Reg
  , regName

    -- * Taint configuration
  , TaintConfig(..)
  , ArgPolicy(..)
  , emptyArgPolicy
  , loadTaintConfig

    -- * Re-exports
  , ParseError
  , showParseError
  ) where

import Audit.AArch64.CFG hiding (buildCallGraph)
import Audit.AArch64.CallGraph
  ( CallGraph
  , buildCallGraph
  , allSymbols
  , reachableSymbols
  , reachingSymbols
  , symbolExists
  )
import qualified Audit.AArch64.CallGraph as CG
  (buildCallGraph)
import Audit.AArch64.Check
import Audit.AArch64.NCT
  ( scanNct
  , buildLineMap, filterRuntimePatterns
  )
import Audit.AArch64.Parser
import Audit.AArch64.Runtime
  (RuntimeConfig(..), SecondaryStack(..))
import Audit.AArch64.Runtime.GHC
  (ghcRuntime, genericRuntime, isGhcRuntimeFinding)
import Audit.AArch64.Types
  ( Reg, Violation(..), ViolationReason(..), regName
  , TaintConfig(..), ArgPolicy(..), emptyArgPolicy
  , NctReason(..), NctFinding(..), LineMap
  )
import Data.Aeson (eitherDecodeStrict')
import qualified Data.ByteString as BS
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8')

-- | Audit assembly source for memory access violations.
audit :: RuntimeConfig -> Text -> Text
      -> Either ParseError AuditResult
audit rt name src = do
  lns <- parseAsm src
  let cfg = buildCFG rt lns
  pure (checkCFG rt name cfg)

-- | Audit with inter-procedural analysis.
auditInterProc :: RuntimeConfig -> Text -> Text
               -> Either ParseError AuditResult
auditInterProc rt name src = do
  lns <- parseAsm src
  let cfg = buildCFG rt lns
  pure (checkCFGInterProc rt name cfg)

-- | Audit an assembly file.
auditFile :: RuntimeConfig -> FilePath
          -> IO (Either Text AuditResult)
auditFile rt = auditFileWith (audit rt)

-- | Audit an assembly file with inter-procedural analysis.
auditFileInterProc :: RuntimeConfig -> FilePath
                   -> IO (Either Text AuditResult)
auditFileInterProc rt = auditFileWith (auditInterProc rt)

-- | Helper for file auditing.
auditFileWith
  :: (Text -> Text -> Either ParseError AuditResult)
  -> FilePath -> IO (Either Text AuditResult)
auditFileWith auditor path = do
  bs <- BS.readFile path
  case decodeUtf8' bs of
    Left err -> pure (Left (T.pack (show err)))
    Right src ->
      case auditor (T.pack path) src of
        Left err ->
          pure (Left (T.pack (showParseError err)))
        Right result -> pure (Right result)

-- | Parse an assembly file without analysis.
-- Returns line count on success.
parseFile :: FilePath -> IO (Either Text Int)
parseFile path = do
  bs <- BS.readFile path
  case decodeUtf8' bs of
    Left err -> pure (Left (T.pack (show err)))
    Right src ->
      case parseAsm src of
        Left err ->
          pure (Left (T.pack (showParseError err)))
        Right lns -> pure (Right (length lns))

-- | Audit assembly source with taint config.
auditWithConfig :: RuntimeConfig -> TaintConfig
                -> Text -> Text
                -> Either ParseError AuditResult
auditWithConfig rt tcfg name src = do
  lns <- parseAsm src
  let cfg = buildCFG rt lns
  pure (checkCFGWithConfig rt tcfg name cfg)

-- | Audit with inter-procedural analysis and taint config.
auditInterProcWithConfig
  :: RuntimeConfig -> TaintConfig -> Text -> Text
  -> Either ParseError AuditResult
auditInterProcWithConfig rt tcfg name src = do
  lns <- parseAsm src
  let cfg = buildCFG rt lns
  pure (checkCFGInterProcWithConfig rt tcfg name cfg)

-- | Audit an assembly file with taint config.
auditFileWithConfig :: RuntimeConfig -> TaintConfig
                    -> FilePath
                    -> IO (Either Text AuditResult)
auditFileWithConfig rt tcfg =
  auditFileWith (auditWithConfig rt tcfg)

-- | Audit an assembly file with inter-procedural analysis
-- and taint config.
auditFileInterProcWithConfig
  :: RuntimeConfig -> TaintConfig -> FilePath
  -> IO (Either Text AuditResult)
auditFileInterProcWithConfig rt tcfg =
  auditFileWith (auditInterProcWithConfig rt tcfg)

-- | Load a taint config from a JSON file.
loadTaintConfig :: FilePath -> IO (Either Text TaintConfig)
loadTaintConfig path = do
  bs <- BS.readFile path
  case eitherDecodeStrict' bs of
    Left err -> pure (Left (T.pack err))
    Right cfg -> pure (Right cfg)

-- | Scan an assembly file for non-constant-time
-- instructions. Returns a LineMap (for runtime
-- classification) and the findings.
scanNctFile
  :: RuntimeConfig -> FilePath
  -> IO (Either Text
           (LineMap, Map.Map Text [NctFinding]))
scanNctFile rt path = do
  bs <- BS.readFile path
  case decodeUtf8' bs of
    Left err -> pure (Left (T.pack (show err)))
    Right src ->
      case parseAsm src of
        Left err ->
          pure (Left (T.pack (showParseError err)))
        Right lns ->
          let lineMap = buildLineMap lns
              findings = scanNct rt lns
          in  pure (Right (lineMap, findings))

-- | Result of symbol-focused NCT scan.
data SymbolScanResult = SymbolScanResult
  { ssrRootSymbol   :: !Text
  -- ^ The requested root symbol
  , ssrReachable    :: !Int
  -- ^ Number of reachable symbols (including root)
  , ssrLineMap      :: !LineMap
  -- ^ Line map for runtime classification
  , ssrFindings     :: !(Map.Map Text [NctFinding])
  -- ^ Findings filtered to reachable symbols only
  }

-- | Scan an assembly file for NCT instructions, focused
-- on a specific symbol.
--
-- Uses call graph analysis to find all symbols reachable
-- from the given root symbol and returns findings only for
-- those symbols.
--
-- Returns 'Left' if parsing fails or the symbol doesn't
-- exist.
scanNctFileForSymbol
  :: RuntimeConfig
  -> Text      -- ^ Root symbol to analyze
  -> FilePath  -- ^ Assembly file path
  -> IO (Either Text SymbolScanResult)
scanNctFileForSymbol rt rootSym path = do
  bs <- BS.readFile path
  case decodeUtf8' bs of
    Left err -> pure (Left (T.pack (show err)))
    Right src ->
      case parseAsm src of
        Left err ->
          pure (Left (T.pack (showParseError err)))
        Right lns -> do
          let callGraph = CG.buildCallGraph rt lns
          if not (symbolExists rootSym callGraph)
            then pure (Left
              ("symbol not found: " <> rootSym))
            else do
              let reachable =
                    reachableSymbols rootSym callGraph
                  lineMap = buildLineMap lns
                  allFindings = scanNct rt lns
                  filtered = Map.filterWithKey
                    (\sym _ -> Set.member sym reachable)
                    allFindings
              pure $ Right $ SymbolScanResult
                { ssrRootSymbol = rootSym
                , ssrReachable  = Set.size reachable
                , ssrLineMap    = lineMap
                , ssrFindings   = filtered
                }
