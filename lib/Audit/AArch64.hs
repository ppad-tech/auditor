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
-- This module provides static analysis for AArch64 GHC+LLVM assembly
-- to verify that memory accesses use only public (non-secret-derived)
-- addresses. This helps ensure constant-time properties for
-- cryptographic code.
--
-- Example usage:
--
-- @
-- import Audit.AArch64
-- import qualified Data.Text.IO as TIO
--
-- main = do
--   src <- TIO.readFile "foo.s"
--   case audit "foo.s" src of
--     Left err -> putStrLn $ "Parse error: " ++ show err
--     Right result -> print result
-- @

module Audit.AArch64 (
    -- * Main API
    audit
  , auditFile

    -- * Results
  , AuditResult(..)
  , Violation(..)
  , ViolationReason(..)
  , Reg
  , regName

    -- * Re-exports
  , ParseError
  ) where

import Audit.AArch64.CFG
import Audit.AArch64.Check
import Audit.AArch64.Parser
import Audit.AArch64.Types (Reg, Violation(..), ViolationReason(..), regName)
import qualified Data.ByteString as BS
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8')

-- | Audit assembly source for memory access violations.
audit :: Text -> Text -> Either ParseError AuditResult
audit name src = do
  lns <- parseAsm src
  let cfg = buildCFG lns
  pure (checkCFG name cfg)

-- | Audit an assembly file.
auditFile :: FilePath -> IO (Either Text AuditResult)
auditFile path = do
  bs <- BS.readFile path
  case decodeUtf8' bs of
    Left err -> pure (Left (T.pack (show err)))
    Right src ->
      case audit (T.pack path) src of
        Left err -> pure (Left (T.pack (show err)))
        Right result -> pure (Right result)
