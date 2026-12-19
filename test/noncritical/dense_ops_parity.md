# dense_ops_parity

- Verdict: not critical
- Images: all
- Analysed: 2026-12-19, Basalt eb3cd80d (0.10.0 and 65 commits), RTX PRO 4000 Blackwell, driver 595.71.05

## What the test checks

GPU kernels of the dense layers and of the drafters against reference results: norms, activations, dot products,
and the kernels that pick the tokens a drafter proposes.

## What fails

One group of checks, added to the test in Basalt 0.10.0, on the kernel `candidate_tree`. That kernel builds the
tree of candidate tokens a drafter proposes for a window, and Basalt calls it for Qwen3.8-27B
(`src/dense/forward_draft.cpp`) and for Muse Glimmer 1.5 (`src/models/museglimmer/batch_draft.cpp`). It has a plain
form and a faster one that computes the scores of every pair of candidates first. The check asks that both give
the same tree, bit for bit, over 289 random cases, and compares the whole result as one block of memory. 40 cases
differ: all of them with per-depth scales, a tree deeper than one level and 16 or 32 nodes. Every case without
scales passes, and so does every other check of the test.

What differs in those 40 cases, measured with a copy of the test that prints it field by field:

- the tokens of the tree, its shape (each node's parent and depth) and its number of nodes: nothing, in any case;
- the probability recorded for an edge (`edge_p`): 90 values in all, by at most 6 units in the last place of a
  32-bit float, which is less than one part in a million.

So both forms build the same tree, and round a probability differently in its last bits. The kernel's own
comment says why that can happen: the faster form writes out by hand the rounding that the compiler chose for
one expression of the plain form (`us * logprob + cs * dot`, which product is fused into the addition). Where the
compiler chooses otherwise, the last bits differ. Without scales both products are exact, which is why those
cases pass.

The same 40 cases, with the same differences, come out of the test built with CUDA 13.0.2 (Basalt's own) and
with 13.1.2 (this project's): the choice of CUDA is not the cause.

## Why it does not matter to a user of the image

The drafter proposes the same tokens in the same tree either way. The edge probability is read in one place, when
a drafted tree is checked against the model under sampling: a drafted token is accepted by comparing the model's
probability with it. A difference of one part in a million there changes a decision about as rarely, and only
whether a token that was drafted is kept or computed again by the model: the text a user gets still comes from the
model. Under greedy decoding the probability is not consulted.

## What would change this

A difference in the tokens or the shape of the tree, or in more than the last bits of a probability; or other
checks of the test failing: the failure lines below are the 40 cases and the test's verdict.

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
