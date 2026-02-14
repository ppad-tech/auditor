{-# OPTIONS_HADDOCK prune #-}
{-# LANGUAGE OverloadedStrings #-}

-- |
-- Module: Audit.AArch64.CallGraph
-- Copyright: (c) 2025 Jared Tobin
-- License: MIT
-- Maintainer: jared@ppad.tech
--
-- Inter-procedural call graph construction for AArch64 assembly.
-- Used to find all functions reachable from a given symbol.

module Audit.AArch64.CallGraph (
    -- * Call graph
    CallGraph
  , buildCallGraph
    -- * Queries
  , allSymbols
  , reachableSymbols
  , reachingSymbols
  , symbolExists
  ) where

import Audit.AArch64.CFG (isFunctionLabel)
import Audit.AArch64.Types (Instr(..), Line(..))
import Data.Graph (Graph, Vertex, graphFromEdges, reachable, transposeG)
import Data.List (foldl')
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text (Text)

-- | Call graph: maps symbols to the set of symbols they call.
-- Includes lookup functions for graph traversal.
data CallGraph = CallGraph
  { cgGraph       :: !Graph
  , cgNodeFromV   :: !(Vertex -> ((), Text, [Text]))
  , cgVertexFromK :: !(Text -> Maybe Vertex)
  , cgSymbols     :: !(Set Text)
  }

-- | Build a call graph from parsed assembly lines.
--
-- Extracts function symbols and their call targets (bl instructions).
-- Does not resolve indirect calls (blr).
buildCallGraph :: [Line] -> CallGraph
buildCallGraph lns = CallGraph graph nodeFromV vertexFromK allSyms
  where
    (graph, nodeFromV, vertexFromK) = graphFromEdges edges

    -- Build map from symbol to its instructions.
    -- State: (current symbol, accumulated map)
    symInstrs :: Map Text [Instr]
    symInstrs = snd $ foldl' step ("<unknown>", Map.empty) lns
      where
        step (curSym, acc) ln =
          let -- Update current symbol when we see a function label
              sym = case lineLabel ln of
                Just lbl | isFunctionLabel lbl -> lbl
                _ -> curSym
              -- Ensure symbol exists in map (even with no instructions)
              acc' = Map.insertWith (++) sym [] acc
          in  case lineInstr ln of
                Nothing -> (sym, acc')
                Just i  -> (sym, Map.insertWith (++) sym [i] acc')

    -- Extract call targets from instructions
    callTargets :: Text -> [Text]
    callTargets sym = case Map.lookup sym symInstrs of
      Nothing -> []
      Just instrs -> [target | Bl target <- instrs]

    -- All symbols in the assembly
    allSyms :: Set Text
    allSyms = Map.keysSet symInstrs

    -- Build graph edges: (node data, key, [adjacent keys])
    edges :: [((), Text, [Text])]
    edges = [((), sym, callTargets sym) | sym <- Set.toList allSyms]

-- | Get all symbols reachable from a root symbol (including the root).
--
-- Returns empty set if the root symbol doesn't exist.
reachableSymbols :: Text -> CallGraph -> Set Text
reachableSymbols root cg = case cgVertexFromK cg root of
  Nothing -> Set.empty
  Just v  -> Set.fromList
    [sym | v' <- reachable (cgGraph cg) v
         , let (_, sym, _) = cgNodeFromV cg v']

-- | Get all symbols that can reach a target symbol (including the target).
--
-- This is the reverse of 'reachableSymbols': finds all potential callers.
-- Returns empty set if the target symbol doesn't exist.
reachingSymbols :: Text -> CallGraph -> Set Text
reachingSymbols target cg = case cgVertexFromK cg target of
  Nothing -> Set.empty
  Just v  -> Set.fromList
    [sym | v' <- reachable (transposeG (cgGraph cg)) v
         , let (_, sym, _) = cgNodeFromV cg v']

-- | Get all symbols in the call graph.
allSymbols :: CallGraph -> Set Text
allSymbols = cgSymbols

-- | Check if a symbol exists in the call graph.
symbolExists :: Text -> CallGraph -> Bool
symbolExists sym cg = Set.member sym (cgSymbols cg)
