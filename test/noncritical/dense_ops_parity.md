# dense_ops_parity

- Verdict: not critical
- Images: rel-
- Analysed: 2026-12-19, Basalt eb3cd80d (0.10.0 and 65 commits), RTX PRO 4000 Blackwell, driver 595.71.05

## What the test checks

GPU kernels of the dense layers and of the drafters against reference results: norms, activations, dot products,
and the kernels that pick the tokens a drafter proposes.

## What fails

One group of checks, added to the test in Basalt 0.10.0, on the kernel `candidate_tree`. That kernel builds the
tree of candidate tokens a drafter proposes for a window. It has a plain form and a faster one that computes the
scores of every pair of candidates first, and the check asks that both give the same tree, bit for bit, over 289
random cases. 40 cases differ: all of them with per-depth scales, a tree deeper than one level and 16 or 32 nodes.
Every case without scales passes, and so does every other check of the test, those of `candidate_path` among them.

The same 40 cases differ when the test is built with CUDA 13.0.2, Basalt's own, in place of this project's
13.1.2: the build is not the cause.

## Why it does not matter to a user of the image

`candidate_tree` is called by the drafter of the dense models (`src/dense/forward_draft.cpp`: Qwen3.8-27B) and by
Muse Glimmer 1.5 (`src/models/museglimmer/batch_draft.cpp`). An image built here holds the engine for the
architecture `qwen4exp` alone, whose drafters call `candidate_path` and never `candidate_tree`. The code that
differs is not run by anything this image serves.

This record is for rel- images only. A gh- image holds every model, and for the two that use the kernel the
finding has not been judged.

## What would change this

`qwen4exp` starting to call `candidate_tree`, an image built with another model, or other cases failing: the
failure lines below are the 40 cases and the test's verdict.

## Failure lines

```
candidate_tree pairs    top 8 holes 0 depth 3 nodes 16 scales 1 anchor 17: FAIL
candidate_tree pairs    top 8 holes 0 depth 3 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 8 holes 0 depth 3 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 8 holes 0 depth 3 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 8 holes 0 depth 7 nodes 16 scales 1 anchor 17: FAIL
candidate_tree pairs    top 8 holes 0 depth 7 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 8 holes 0 depth 7 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 8 holes 0 depth 7 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 8 holes 1 depth 3 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 8 holes 1 depth 3 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 8 holes 1 depth 3 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 8 holes 1 depth 7 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 8 holes 1 depth 7 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 8 holes 1 depth 7 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 16 holes 0 depth 3 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 16 holes 0 depth 7 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 16 holes 1 depth 3 nodes 16 scales 1 anchor 17: FAIL
candidate_tree pairs    top 16 holes 1 depth 3 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 16 holes 1 depth 3 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 16 holes 1 depth 3 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 16 holes 1 depth 7 nodes 16 scales 1 anchor 17: FAIL
candidate_tree pairs    top 16 holes 1 depth 7 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 16 holes 1 depth 7 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 16 holes 1 depth 7 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 64 holes 0 depth 3 nodes 16 scales 1 anchor 17: FAIL
candidate_tree pairs    top 64 holes 0 depth 3 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 64 holes 0 depth 3 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 64 holes 0 depth 3 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 64 holes 0 depth 7 nodes 16 scales 1 anchor 17: FAIL
candidate_tree pairs    top 64 holes 0 depth 7 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 64 holes 0 depth 7 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 64 holes 0 depth 7 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 64 holes 1 depth 3 nodes 16 scales 1 anchor 17: FAIL
candidate_tree pairs    top 64 holes 1 depth 3 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 64 holes 1 depth 3 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 64 holes 1 depth 3 nodes 32 scales 1 anchor -1: FAIL
candidate_tree pairs    top 64 holes 1 depth 7 nodes 16 scales 1 anchor 17: FAIL
candidate_tree pairs    top 64 holes 1 depth 7 nodes 16 scales 1 anchor -1: FAIL
candidate_tree pairs    top 64 holes 1 depth 7 nodes 32 scales 1 anchor 17: FAIL
candidate_tree pairs    top 64 holes 1 depth 7 nodes 32 scales 1 anchor -1: FAIL
FAIL
```
