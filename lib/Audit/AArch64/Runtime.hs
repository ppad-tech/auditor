{-# OPTIONS_HADDOCK prune #-}

-- |
-- Module: Audit.AArch64.Runtime
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Runtime configuration for AArch64 constant-time auditing.
--
-- Parameterises GHC/STG-specific analysis logic so the auditor
-- can support multiple runtimes (GHC, Rust, Go, C).

module Audit.AArch64.Runtime (
    RuntimeConfig(..)
  , SecondaryStack(..)
  ) where

import Audit.AArch64.Types
  (Reg, LineMap, NctFinding)
import Data.Text (Text)

-- | Runtime-specific configuration for the auditor.
--
-- Selected once at CLI parse time and threaded through
-- analysis. All runtime-varying behaviour is captured here.
data RuntimeConfig = RuntimeConfig
  { rtPublicRoots    :: ![Reg]
    -- ^ Registers assumed public at function entry
  , rtSecondaryStack :: !(Maybe SecondaryStack)
    -- ^ Secondary stack configuration (e.g. GHC's STG
    -- stack via X20). Nothing for runtimes without one.
  , rtIsLocalLabel   :: !(Text -> Bool)
    -- ^ Runtime-specific local label predicate (e.g.
    -- GHC NCG prefixes Lc, Ls, Lu)
  , rtUntagMasks     :: ![Integer]
    -- ^ Pointer untagging masks to whitelist (e.g.
    -- GHC's low-3-bit tag clearing)
  , rtFilterNct      :: !(LineMap -> NctFinding -> Bool)
    -- ^ Predicate for runtime-specific NCT patterns
    -- that should be filtered out
  , rtEncodeSymbol
      :: !(Maybe (Text -> Either Text Text))
    -- ^ Optional symbol encoder (e.g. GHC z-encoding)
  }

-- | Secondary stack configuration.
--
-- Some runtimes maintain a separate stack (e.g. GHC's STG
-- stack pointed to by X20). This record captures the base
-- register and default assumption for untracked slots.
data SecondaryStack = SecondaryStack
  { ssBaseReg      :: !Reg
    -- ^ Register holding the secondary stack pointer
  , ssAssumePublic :: !Bool
    -- ^ Default assumption for untracked slots (True
    -- for GHC: STG stack holds closure pointers)
  }
