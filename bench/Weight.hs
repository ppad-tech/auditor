{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Main
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Weigh benchmarks for allocation tracking.

module Main where

import Audit.AArch64.CFG (buildCFG, CFG)
import Audit.AArch64.Check
  (checkCFG, checkCFGInterProc)
import Audit.AArch64.Parser (parseAsm)
import Audit.AArch64.Runtime (RuntimeConfig)
import Audit.AArch64.Runtime.GHC (ghcRuntime)
import Audit.AArch64.Types (Line)
import qualified Data.ByteString as BS
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8)
import System.IO.Unsafe (unsafePerformIO)
import Weigh

rt :: RuntimeConfig
rt = ghcRuntime

main :: IO ()
main = mainWith $ do
  setColumns [Case, Allocated, GCs]

  -- Parse benchmarks
  wgroup "parse" $ do
    func "small (CurveNCG)" parseAsm smallSrc
    func "large (secp256k1NCG)" parseAsm largeSrc

  -- CFG benchmarks
  wgroup "cfg" $ do
    func "small (CurveNCG)" (buildCFG rt) smallLines
    func "large (secp256k1NCG)"
      (buildCFG rt) largeLines

  -- Taint benchmarks
  wgroup "taint-intra" $ do
    func "small (CurveNCG)"
      (checkCFG rt "bench") smallCFG
    func "large (secp256k1NCG)"
      (checkCFG rt "bench") largeCFG

  wgroup "taint-inter" $ do
    func "small (CurveNCG)"
      (checkCFGInterProc rt "bench") smallCFG
    func "large (secp256k1NCG)"
      (checkCFGInterProc rt "bench") largeCFG

-- Fixtures loaded at top-level (evaluated once)
{-# NOINLINE smallSrc #-}
smallSrc :: Text
smallSrc = unsafePerformIO $
  loadFixture "etc/CurveNCG.s"

{-# NOINLINE largeSrc #-}
largeSrc :: Text
largeSrc = unsafePerformIO $
  loadFixture "etc/secp256k1NCG.s"

{-# NOINLINE smallLines #-}
smallLines :: [Line]
smallLines = case parseAsm smallSrc of
  Right lns -> lns
  Left _ -> error "failed to parse small fixture"

{-# NOINLINE largeLines #-}
largeLines :: [Line]
largeLines = case parseAsm largeSrc of
  Right lns -> lns
  Left _ -> error "failed to parse large fixture"

{-# NOINLINE smallCFG #-}
smallCFG :: CFG
smallCFG = buildCFG rt smallLines

{-# NOINLINE largeCFG #-}
largeCFG :: CFG
largeCFG = buildCFG rt largeLines

loadFixture :: FilePath -> IO Text
loadFixture path = decodeUtf8 <$> BS.readFile path
