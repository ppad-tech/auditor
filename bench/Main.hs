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
import Audit.AArch64.Check (checkCFG, checkCFGInterProc)
import Audit.AArch64.Parser (parseAsm)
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
    Left e -> error $ "Failed to parse CurveNCG.s: " ++ show e
  largeLines <- case parseAsm largeSrc of
    Right lns -> pure lns
    Left e -> error $ "Failed to parse secp256k1NCG.s: " ++ show e
  let smallCFG = buildCFG smallLines
      largeCFG = buildCFG largeLines

  defaultMain
    [ bgroup "parse"
        [ bench "small (CurveNCG)" $ nf parseAsm smallSrc
        , bench "large (secp256k1NCG)" $ nf parseAsm largeSrc
        ]
    , bgroup "cfg"
        [ bench "small (CurveNCG)" $ nf buildCFG smallLines
        , bench "large (secp256k1NCG)" $ nf buildCFG largeLines
        ]
    , bgroup "taint"
        [ bench "intra-small" $ nf (checkCFG "bench") smallCFG
        , bench "intra-large" $ nf (checkCFG "bench") largeCFG
        , bench "inter-small" $ nf (checkCFGInterProc "bench") smallCFG
        , bench "inter-large" $ nf (checkCFGInterProc "bench") largeCFG
        ]
    ]

loadFixture :: FilePath -> IO Text
loadFixture path = decodeUtf8 <$> BS.readFile path
