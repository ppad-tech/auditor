{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64.CFG
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Control flow graph construction for AArch64 assembly.

module Audit.AArch64.CFG (
    BasicBlock(..)
  , CFG(..)
  , buildCFG
  , blockLabels
  ) where

import Audit.AArch64.Types
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text (Text)

-- | A basic block: a sequence of instructions with a single entry point.
data BasicBlock = BasicBlock
  { bbLabel  :: !(Maybe Text)  -- ^ Optional label at block start
  , bbLines  :: ![Line]        -- ^ Instructions in the block
  , bbSuccs  :: ![Text]        -- ^ Successor block labels
  } deriving (Eq, Show)

-- | Control flow graph.
data CFG = CFG
  { cfgBlocks    :: ![BasicBlock]         -- ^ All basic blocks
  , cfgLabelMap  :: !(Map Text Int)       -- ^ Label -> block index
  , cfgEntry     :: !Int                  -- ^ Entry block index
  } deriving (Eq, Show)

-- | Get all labels defined in the CFG.
blockLabels :: CFG -> Set Text
blockLabels cfg = Set.fromList
  [ lbl | bb <- cfgBlocks cfg, Just lbl <- [bbLabel bb] ]

-- | Build a CFG from parsed assembly lines.
buildCFG :: [Line] -> CFG
buildCFG lns = CFG
  { cfgBlocks   = blocks
  , cfgLabelMap = labelMap
  , cfgEntry    = 0
  }
  where
    -- Split into basic blocks at labels and control flow instructions
    blocks = buildBlocks lns
    labelMap = Map.fromList
      [ (lbl, idx)
      | (idx, bb) <- zip [0..] blocks
      , Just lbl <- [bbLabel bb]
      ]

-- | Build basic blocks from lines.
buildBlocks :: [Line] -> [BasicBlock]
buildBlocks [] = []
buildBlocks lns = go [] Nothing lns
  where
    go acc mLabel [] =
      if null acc
        then []
        else [finishBlock mLabel (reverse acc)]

    go acc mLabel (l:ls) =
      case (lineLabel l, lineInstr l) of
        -- New label starts a new block
        (Just lbl, _) ->
          let current = if null acc then [] else [finishBlock mLabel (reverse acc)]
          in  current ++ go [l] (Just lbl) ls

        -- Control flow instruction ends a block
        (Nothing, Just instr) | isTerminator instr ->
          let block = finishBlock mLabel (reverse (l:acc))
          in  block : go [] Nothing ls

        -- Regular instruction
        _ -> go (l:acc) mLabel ls

    finishBlock mLabel lns' = BasicBlock
      { bbLabel = mLabel
      , bbLines = lns'
      , bbSuccs = successorLabels (lastInstr lns')
      }

    lastInstr [] = Nothing
    lastInstr xs = lineInstr (last xs)

-- | Check if an instruction is a control flow terminator.
isTerminator :: Instr -> Bool
isTerminator instr = case instr of
  B _         -> True
  BCond _ _   -> True
  Bl _        -> True
  Blr _       -> True
  Br _        -> True
  Ret _       -> True
  Cbz _ _     -> True
  Cbnz _ _    -> True
  Tbz _ _ _   -> True
  Tbnz _ _ _  -> True
  _           -> False

-- | Extract successor labels from a terminating instruction.
successorLabels :: Maybe Instr -> [Text]
successorLabels Nothing = []
successorLabels (Just instr) = case instr of
  B lbl          -> [lbl]
  BCond _ lbl    -> [lbl]  -- Conditional also falls through
  Bl lbl         -> [lbl]  -- Call returns, so also falls through
  Blr _          -> []     -- Indirect call
  Br _           -> []     -- Indirect branch
  Ret _          -> []     -- Return
  Cbz _ lbl      -> [lbl]  -- Plus fallthrough
  Cbnz _ lbl     -> [lbl]  -- Plus fallthrough
  Tbz _ _ lbl    -> [lbl]  -- Plus fallthrough
  Tbnz _ _ lbl   -> [lbl]  -- Plus fallthrough
  _              -> []
