# Muse Glimmer's tests on a pack, without a pack

- Verdict: not critical
- Images: all
- Tests: museglimmer_forward museglimmer_draft museglimmer_batch_draft museglimmer_kv_state museglimmer_attn_w4a4 museglimmer_vision_pack
- Analysed: 2026-12-19, Basalt eb3cd80d (0.10.0 and 65 commits), RTX PRO 4000 Blackwell, driver 595.71.05

## What the tests check

Muse Glimmer 1.5 on a real pack of the model: the tokens of a forward pass, its drafter alone and in a batch, the
state of its KV cache, its 4-bit attention, and its vision part. Each takes the pack as an argument or from
`BASALT_MUSEGLIMMER_PACK`.

## What fails

Nothing is run, so nothing fails. No pack of Muse Glimmer 1.5 is on the test machine, and Basalt publishes none
(`docs/models/models.json` gives no pack for it: the model is converted by whoever wants to run it). Each of the
six programs sees that, prints the line below and ends with 77, the exit code by which a test of Basalt says
that it was skipped.

ctest takes 77 as "skipped" only for a test whose registration names it (`SKIP_RETURN_CODE 77`). Basalt's
registration of Muse Glimmer's tests (`src/models/museglimmer/museglimmer.cmake`, `vision/vision.cmake`) names it
for two tests and not for these six, so ctest reports them as failed. Basalt's `main` is the same today
(`424dcbeb`).

## Why it does not matter to a user of the image

No code of the engine ran in these six, and none of it gave a wrong result: a missing line in the tests'
registration turns "skipped" into "failed".

What a user of Muse Glimmer 1.5 should know is something else, and the verdict does not hide it: this image has
not run that model on a pack. Its eight tests that need no pack pass in the image: `museglimmer_adapter`,
`museglimmer_split_test`, `museglimmer_vision_test` and `pdl_order_museglimmer` on the CPU, and
`museglimmer_attn_parity`, `museglimmer_glue_parity`, `museglimmer_kv_nvfp4_parity` and
`museglimmer_vision_kernels` on the card.

## What would change this

A pack of the model on the test machine. The six tests then run, and whatever one of them reports is a result
of the engine: its lines are no longer the one line below, so it fails the run until it has been analysed.

## Failure lines

```
skip: no Muse Glimmer pack (argument or BASALT_MUSEGLIMMER_PACK) or no GPU
```
