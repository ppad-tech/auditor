# ARCH2: Inter-Block Taint Propagation

## Problem

Current analysis is intra-block only, so taint does not flow across
basic block boundaries. This causes false positives at block entries
and reduces precision.

## Goal

Propagate taint across basic blocks using a forward dataflow analysis on
the CFG, computing a stable taint-in/taint-out state per block.

## Approach

- Build a CFG with explicit successor lists per block.
- Perform a classic forward fixpoint analysis:
  - Each block has IN and OUT taint maps.
  - IN[b] = join of OUT[p] for all predecessors p.
  - OUT[b] = transfer(b, IN[b]).
- Use the existing per-instruction transfer logic already used within a
  block; extend to operate on a block sequence.
- Use the existing taint lattice (Public < Unknown < Secret) and join.

## Key Decisions

- **Initialization**: entry block IN seeded with register whitelist
  (public roots), all others Unknown; other blocks start Unknown.
- **Join**: use `joinTaint` per-register across predecessors.
- **Termination**: iterate to fixpoint with a worklist.

## Reporting

- Violations should be checked while walking instructions using the
  per-instruction taint state derived from IN and transfer.
- Keep current output format; improved precision only.

## Risks

- CFG correctness for fallthrough/branch targets.
- Proper handling of block labels that are only jump targets.
