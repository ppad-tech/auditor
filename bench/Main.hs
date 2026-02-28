{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Main
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Criterion benchmarks for parser, CFG, and taint analysis.

module Main where

import Audit.AArch64.CFG (buildCFG)
import Audit.AArch64.Check
  (checkCFG, checkCFGInterProc)
import Audit.AArch64.Parser (parseAsm)
import Audit.AArch64.Runtime.GHC (ghcRuntime)
import Criterion.Main
import qualified Data.ByteString as BS
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8)

main :: IO ()
main = do
  -- Load fixtures
  smallSrc <- loadFixture "etc/CurveNCG.s"
  largeSrc <- loadFixture "etc/secp256k1NCG.s"

  -- Pre-parse for CFG and analysis benchmarks
  smallLines <- case parseAsm smallSrc of
    Right lns -> pure lns
    Left e -> error $
      "Failed to parse CurveNCG.s: " ++ show e
  largeLines <- case parseAsm largeSrc of
    Right lns -> pure lns
    Left e -> error $
      "Failed to parse secp256k1NCG.s: " ++ show e
  let rt = ghcRuntime
      smallCFG = buildCFG rt smallLines
      largeCFG = buildCFG rt largeLines

  defaultMain
    [ bgroup "parse"
        [ bench "small (CurveNCG)" $
            nf parseAsm smallSrc
        , bench "large (secp256k1NCG)" $
            nf parseAsm largeSrc
        ]
    , bgroup "cfg"
        [ bench "small (CurveNCG)" $
            nf (buildCFG rt) smallLines
        , bench "large (secp256k1NCG)" $
            nf (buildCFG rt) largeLines
        ]
    , bgroup "taint"
        [ bench "intra-small" $
            nf (checkCFG rt "bench") smallCFG
        , bench "intra-large" $
            nf (checkCFG rt "bench") largeCFG
        , bench "inter-small" $
            nf (checkCFGInterProc rt "bench") smallCFG
        , bench "inter-large" $
            nf (checkCFGInterProc rt "bench") largeCFG
        ]
    ]

loadFixture :: FilePath -> IO Text
loadFixture path = decodeUtf8 <$> BS.readFile path
