{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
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
  , blockSuccessors
    -- * Function partitioning
  , isFunctionLabel
  , functionBlocks
  , functionLabels
  , callTargets
  , buildCallGraph
    -- * Cached analysis structures
  , buildFunctionBlocksMap
  , buildCallerMap
  ) where

import Audit.AArch64.Types
import Control.DeepSeq (NFData)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import GHC.Generics (Generic)

-- | A basic block: a sequence of instructions with a single entry point.
data BasicBlock = BasicBlock
  { bbLabel  :: !(Maybe Text)  -- ^ Optional label at block start
  , bbLines  :: ![Line]        -- ^ Instructions in the block
  , bbSuccs  :: ![Text]        -- ^ Successor block labels
  } deriving (Eq, Show, Generic, NFData)

-- | Control flow graph.
data CFG = CFG
  { cfgBlocks    :: ![BasicBlock]         -- ^ All basic blocks
  , cfgLabelMap  :: !(Map Text Int)       -- ^ Label -> block index
  , cfgEntry     :: !Int                  -- ^ Entry block index
  } deriving (Eq, Show, Generic, NFData)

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
-- Note: Bl/Blr are NOT included as successors; calls are interprocedural
-- boundaries. Fallthrough after call is handled by hasFallthrough.
successorLabels :: Maybe Instr -> [Text]
successorLabels Nothing = []
successorLabels (Just instr) = case instr of
  B lbl          -> [lbl]
  BCond _ lbl    -> [lbl]  -- Plus fallthrough
  Bl _           -> []     -- Call; fallthrough handled separately
  Blr _          -> []     -- Indirect call
  Br _           -> []     -- Indirect branch
  Ret _          -> []     -- Return
  Cbz _ lbl      -> [lbl]  -- Plus fallthrough
  Cbnz _ lbl     -> [lbl]  -- Plus fallthrough
  Tbz _ _ lbl    -> [lbl]  -- Plus fallthrough
  Tbnz _ _ lbl   -> [lbl]  -- Plus fallthrough
  _              -> []

-- | Get successor block indices for a given block.
-- Includes both jump targets (resolved via label map) and fallthrough edges.
blockSuccessors :: CFG -> Int -> [Int]
blockSuccessors cfg idx
  | idx < 0 || idx >= length (cfgBlocks cfg) = []
  | otherwise =
      let blocks = cfgBlocks cfg
          bb = blocks !! idx
          lmap = cfgLabelMap cfg
          -- Jump targets from labels
          jumpTargets = [ i | lbl <- bbSuccs bb
                            , Just i <- [Map.lookup lbl lmap] ]
          -- Fallthrough if this block doesn't end with unconditional transfer
          fallthrough = if hasFallthrough bb && idx + 1 < length blocks
                        then [idx + 1]
                        else []
      in  jumpTargets ++ fallthrough

-- | Check if a block falls through to the next block.
hasFallthrough :: BasicBlock -> Bool
hasFallthrough bb = case lastInstrOf bb of
  Nothing    -> True   -- No terminator, falls through
  Just instr -> case instr of
    B _       -> False -- Unconditional branch
    Br _      -> False -- Indirect branch
    Ret _     -> False -- Return
    _         -> True  -- Conditional branches, calls fall through
  where
    lastInstrOf b = case bbLines b of
      [] -> Nothing
      ls -> lineInstr (last ls)

-- | Check if a label is an NCG-internal label (not a function entry).
-- These start with _L followed by a lowercase letter (e.g. _Lblock_info).
isNCGInternal :: Text -> Bool
isNCGInternal lbl = case T.unpack lbl of
  '_':'L':c:_ -> c >= 'a' && c <= 'z'
  _           -> False

-- | Check if a label is a function entry (not a local label).
-- Function labels start with _ or don't have LBB/Lloh/Lc prefixes.
isFunctionLabel :: Text -> Bool
isFunctionLabel lbl
  | T.isPrefixOf "LBB" lbl  = False  -- LLVM basic block
  | T.isPrefixOf "Lloh" lbl = False  -- LLVM linker hint
  | T.isPrefixOf "LCPI" lbl = False  -- LLVM constant pool
  | T.isPrefixOf "ltmp" lbl = False  -- LLVM temporary
  | T.isPrefixOf "l_" lbl   = False  -- Local label
  | T.isPrefixOf "Lc" lbl   = False  -- NCG local label (GHC)
  | T.isPrefixOf "Ls" lbl   = False  -- NCG local label (GHC)
  | T.isPrefixOf "Lu" lbl   = False  -- NCG local label (GHC)
  | isNCGInternal lbl       = False  -- NCG internal label (GHC)
  | otherwise               = True   -- Likely a function

-- | Get all function entry labels in the CFG.
functionLabels :: CFG -> [Text]
functionLabels cfg =
  [ lbl | bb <- cfgBlocks cfg
        , Just lbl <- [bbLabel bb]
        , isFunctionLabel lbl ]

-- | Get block indices belonging to a function.
-- A function spans from its entry label to the next function label.
functionBlocks :: CFG -> Text -> [Int]
functionBlocks cfg funcLabel =
  case Map.lookup funcLabel (cfgLabelMap cfg) of
    Nothing -> []
    Just startIdx ->
      let blocks = cfgBlocks cfg
          n = length blocks
          isNextFunc i = case bbLabel (blocks !! i) of
            Nothing  -> False
            Just lbl -> lbl /= funcLabel && isFunctionLabel lbl
          endIdx = findEnd (startIdx + 1)
          findEnd i
            | i >= n         = n
            | isNextFunc i   = i
            | otherwise      = findEnd (i + 1)
      in  [startIdx .. endIdx - 1]

-- | Extract call targets from a block's instructions.
callTargets :: BasicBlock -> [Text]
callTargets bb =
  [ target | l <- bbLines bb
           , Just instr <- [lineInstr l]
           , target <- getCallTarget instr ]
  where
    getCallTarget (Bl target) = [target]
    getCallTarget _           = []

-- | Build call graph: maps each function to its callees.
buildCallGraph :: CFG -> Map Text [Text]
buildCallGraph cfg = Map.fromList
  [ (func, callees)
  | func <- functionLabels cfg
  , let blocks = cfgBlocks cfg
        indices = functionBlocks cfg func
        callees = concatMap (callTargets . (blocks !!)) indices
  ]

-- | Build map of function labels to their block index ranges.
-- Single O(N) pass over blocks, detecting function boundaries.
buildFunctionBlocksMap :: CFG -> Map Text [Int]
buildFunctionBlocksMap cfg = finalize $ foldl step (Nothing, Map.empty) indexed
  where
    blocks = cfgBlocks cfg
    nBlocks = length blocks
    indexed = zip [0..] blocks

    step (mCur, acc) (idx, bb) =
      case bbLabel bb of
        Just lbl | isFunctionLabel lbl ->
          -- New function starts; close previous at idx
          let acc' = closeCurrent idx mCur acc
          in  (Just (lbl, idx), acc')
        _ ->
          -- Continue current function
          (mCur, acc)

    closeCurrent _ Nothing acc = acc
    closeCurrent endIdx (Just (lbl, start)) acc =
      Map.insert lbl [start .. endIdx - 1] acc

    finalize (mCur, acc) = closeCurrent nBlocks mCur acc

-- | Build caller map: maps each function to its callers.
-- Takes precomputed function blocks map to avoid rescanning.
buildCallerMap :: CFG -> Map Text [Int] -> Map Text [Text]
buildCallerMap cfg funcBlocksMap = Map.fromListWith (++)
  [ (callee, [caller])
  | (caller, callees) <- Map.toList callGraph
  , callee <- callees
  ]
  where
    blocks = cfgBlocks cfg
    callGraph = Map.fromList
      [ (func, concatMap (callTargets . (blocks !!)) idxs)
      | (func, idxs) <- Map.toList funcBlocksMap
      ]
