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
  , cfgBlockCount
  , indexBlock
  , blockFunction
    -- * Function partitioning
  , isFunctionLabel
  , functionBlocks
  , functionLabels
  , callTargets
  , buildCallGraph
    -- * Cached analysis structures (deprecated)
  , buildFunctionBlocksMap
  , buildCallerMap
  ) where

import Audit.AArch64.Types
import Control.DeepSeq (NFData)
import Data.List (foldl')
import Data.Map.Strict (Map)
import Data.Maybe (listToMaybe)
import qualified Data.Map.Strict as Map
import Data.Primitive.Array (Array)
import qualified Data.Primitive.Array as A
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import GHC.Generics (Generic)

-- | A basic block: a sequence of instructions with a single entry point.
data BasicBlock = BasicBlock
  { bbLabel         :: !(Maybe Text)  -- ^ Optional label at block start
  , bbLines         :: ![Line]        -- ^ Instructions in the block
  , bbSuccs         :: ![Text]        -- ^ Successor block labels
  , bbLastInstr     :: !(Maybe Instr) -- ^ Last instruction (cached)
  , bbSuccIdxs      :: ![Int]         -- ^ Successor block indices (cached)
  , bbHasFallthrough :: !Bool         -- ^ Block falls through to next
  } deriving (Eq, Show, Generic, NFData)

-- | Control flow graph.
data CFG = CFG
  { cfgBlocks    :: !(Array BasicBlock)   -- ^ All basic blocks (O(1) index)
  , cfgLabelMap  :: !(Map Text Int)       -- ^ Label -> block index
  , cfgEntry     :: !Int                  -- ^ Entry block index
  , cfgFuncBlocks :: !(Map Text [Int])    -- ^ Function label -> block indices
  } deriving (Eq, Show, Generic, NFData)

-- | Get all labels defined in the CFG.
blockLabels :: CFG -> Set Text
blockLabels cfg = Set.fromList
  [ lbl | bb <- toList (cfgBlocks cfg), Just lbl <- [bbLabel bb] ]
  where
    toList arr = [A.indexArray arr i | i <- [0 .. A.sizeofArray arr - 1]]

-- | Get the number of blocks in the CFG.
cfgBlockCount :: CFG -> Int
cfgBlockCount cfg = A.sizeofArray (cfgBlocks cfg)

-- | Index into the CFG's block array.
indexBlock :: CFG -> Int -> BasicBlock
indexBlock cfg i = A.indexArray (cfgBlocks cfg) i

-- | Find the enclosing function label for a block index.
-- Returns Nothing if the block doesn't belong to any function.
blockFunction :: CFG -> Int -> Maybe Text
blockFunction cfg idx =
  listToMaybe [ func | (func, idxs) <- Map.toList (cfgFuncBlocks cfg)
                     , idx `elem` idxs ]

-- | Build a CFG from parsed assembly lines.
buildCFG :: [Line] -> CFG
buildCFG lns = cfg
  where
    -- Split into basic blocks at labels and control flow instructions
    rawBlocks = buildBlocks lns
    nBlocks = length rawBlocks

    -- Build label map first
    labelMap = Map.fromList
      [ (lbl, idx)
      | (idx, bb) <- zip [0..] rawBlocks
      , Just lbl <- [bbLabel bb]
      ]

    -- Compute successor indices and fallthrough for each block
    annotatedBlocks =
      [ bb { bbSuccIdxs = succIdxs, bbHasFallthrough = fallthrough }
      | (idx, bb) <- zip [0..] rawBlocks
      , let jumpTargets = [ i | lbl <- bbSuccs bb
                              , Just i <- [Map.lookup lbl labelMap] ]
            fallthrough = hasFallthroughInstr (bbLastInstr bb)
            fallthroughEdge = if fallthrough && idx + 1 < nBlocks
                              then [idx + 1]
                              else []
            succIdxs = jumpTargets ++ fallthroughEdge
      ]

    -- Build the block array
    blocks = A.arrayFromList annotatedBlocks

    -- Build function blocks map in a single pass
    funcBlocksMap = buildFuncBlocksOnce annotatedBlocks

    cfg = CFG
      { cfgBlocks     = blocks
      , cfgLabelMap   = labelMap
      , cfgEntry      = 0
      , cfgFuncBlocks = funcBlocksMap
      }

-- | Check if an instruction falls through to the next block.
hasFallthroughInstr :: Maybe Instr -> Bool
hasFallthroughInstr Nothing = True
hasFallthroughInstr (Just instr) = case instr of
  B _  -> False  -- Unconditional branch
  Br _ -> False  -- Indirect branch
  Ret _ -> False -- Return
  _    -> True   -- Conditional branches, calls fall through

-- | Build function blocks map in a single pass over blocks.
buildFuncBlocksOnce :: [BasicBlock] -> Map Text [Int]
buildFuncBlocksOnce bbs = finalize $ foldl' step (Nothing, Map.empty) indexed
  where
    nBlocks = length bbs
    indexed = zip [0..] bbs

    step (mCur, acc) (idx, bb) =
      case bbLabel bb of
        Just lbl | isFunctionLabel lbl ->
          let acc' = closeCurrent idx mCur acc
          in  (Just (lbl, idx), acc')
        _ -> (mCur, acc)

    closeCurrent _ Nothing acc = acc
    closeCurrent endIdx (Just (lbl, start)) acc =
      Map.insert lbl [start .. endIdx - 1] acc

    finalize (mCur, acc) = closeCurrent nBlocks mCur acc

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

    finishBlock mLabel lns' =
      let lastI = lastInstr lns'
      in  BasicBlock
            { bbLabel         = mLabel
            , bbLines         = lns'
            , bbSuccs         = successorLabels lastI
            , bbLastInstr     = lastI
            , bbSuccIdxs      = []   -- Filled in by buildCFG
            , bbHasFallthrough = True -- Filled in by buildCFG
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
-- B to function labels (tail calls) ARE included - they create CFG edges
-- for intra-file dataflow propagation.
successorLabels :: Maybe Instr -> [Text]
successorLabels Nothing = []
successorLabels (Just instr) = case instr of
  B lbl -> [lbl]  -- Includes both local branches and tail calls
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
-- Returns cached successor indices (precomputed during CFG construction).
blockSuccessors :: CFG -> Int -> [Int]
blockSuccessors cfg idx
  | idx < 0 || idx >= cfgBlockCount cfg = []
  | otherwise = bbSuccIdxs (indexBlock cfg idx)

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
-- Returns keys from the cached function blocks map.
functionLabels :: CFG -> [Text]
functionLabels cfg = Map.keys (cfgFuncBlocks cfg)

-- | Get block indices belonging to a function.
-- Returns cached block indices (precomputed during CFG construction).
functionBlocks :: CFG -> Text -> [Int]
functionBlocks cfg funcLabel =
  Map.findWithDefault [] funcLabel (cfgFuncBlocks cfg)

-- | Extract call targets from a block's instructions.
-- Includes both bl (call with link) and b to function labels (tail call).
callTargets :: BasicBlock -> [Text]
callTargets bb =
  [ target | l <- bbLines bb
           , Just instr <- [lineInstr l]
           , target <- getCallTarget instr ]
  where
    getCallTarget (Bl target) = [target]
    getCallTarget (B target)
      | isFunctionLabel target = [target]  -- Tail call
    getCallTarget _ = []

-- | Build call graph: maps each function to its callees.
-- Uses cached function blocks map for efficient lookup.
buildCallGraph :: CFG -> Map Text [Text]
buildCallGraph cfg = Map.fromList
  [ (func, callees)
  | (func, indices) <- Map.toList (cfgFuncBlocks cfg)
  , let callees = concatMap (callTargets . indexBlock cfg) indices
  ]

-- | Build map of function labels to their block index ranges.
-- Deprecated: use cfgFuncBlocks directly; this returns the cached map.
buildFunctionBlocksMap :: CFG -> Map Text [Int]
buildFunctionBlocksMap = cfgFuncBlocks

-- | Build caller map: maps each function to its callers.
-- Takes precomputed function blocks map to avoid rescanning.
buildCallerMap :: CFG -> Map Text [Int] -> Map Text [Text]
buildCallerMap cfg funcBlocksMap = Map.fromListWith (++)
  [ (callee, [caller])
  | (caller, callees) <- Map.toList callGraph
  , callee <- callees
  ]
  where
    callGraph = Map.fromList
      [ (func, concatMap (callTargets . indexBlock cfg) idxs)
      | (func, idxs) <- Map.toList funcBlocksMap
      ]
