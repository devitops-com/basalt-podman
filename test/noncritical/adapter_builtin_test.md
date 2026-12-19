# adapter_builtin_test

- Verdict: not critical
- Images: all
- Analysed: 2026-12-19, Basalt eb3cd80d (0.10.0 and 65 commits), RTX PRO 4000 Blackwell, driver 595.71.05

## What the test checks

How Basalt's models are registered, how the engine plans a decode for a set of flags, and that Basalt's own
documentation agrees with the code: 103 checks in an image that holds every model.

## What fails

Two checks, both because the test's own lists of models stop before Muse Glimmer 1.5, which Basalt 0.10.0
added. The other 101 pass, among them the checks of how each model plans a decode and of the `--kv` values it
accepts and refuses.

- **The count of registered models.** The test counts the names it expects to find registered, 12 in an image
  with every model (ten architectures and the second names of two of them), and asks that the registry holds as
  many. The image's registry holds 13, each once: those 12 and `museglimmer`. Asked for a pack of an unknown
  architecture, the image's `basalt` lists them: `deepseek41, ernie55, gemma4, glm5-next, glm5next, hy4flash,
  hy_v4_flash, inkling2, mistral5, museglimmer, qwen35, qwen35moe, qwen4exp`. The registry is right, and the
  test's count is one short.
- **A row of the documentation.** The settings table in `docs/configuration/index.md` has a row for `kv` that
  names every model and the KV formats it takes. The test reads that row and looks each model's name up in a
  table of its own (`doc_arch`). The row names Muse Glimmer 1.5; the test's table does not have it yet. Basalt
  0.9.0 failed the same check for the same reason, with Mistral 5 Nano as the model its table lacked.

Basalt's `main` is the same today (`424dcbeb`): its test does not name Muse Glimmer.

## Why it does not matter to a user of the image

No behaviour of the engine or the server is wrong. A test's lists are behind the code and the documentation, and
in both checks the code and the document are the right side: every model the image was built with is registered,
once, and the document names every model.

## What would change this

Another check of this test failing, or the image holding other models than all of Basalt's (the count then
differs): the failure would no longer be the two lines below.

## Failure lines

```
FAIL registering twice keeps one adapter per name
FAIL docs: the `kv` row reads as `Model: values` groups and `Model default` entries
```
