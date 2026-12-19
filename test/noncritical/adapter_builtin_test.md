# adapter_builtin_test

- Verdict: not critical
- Images: all
- Analysed: 2026-12-19, Basalt eb3cd80d (0.10.0 and 65 commits), RTX PRO 4000 Blackwell, driver 595.71.05

## What the test checks

How Basalt's models are registered, how the engine plans a decode for a set of flags, and that Basalt's own
documentation agrees with the code. 39 checks in all.

## What fails

One check, of Basalt's documentation against a table inside the test. The settings table in
`docs/configuration/index.md` has a row for `kv` that names every model and the KV formats it takes. The test
reads that row and looks each model's name up in a table of its own (`doc_arch`). The row names Muse Glimmer 1.5,
which Basalt 0.10.0 added; the test's table does not have it yet. The other 38 checks pass, among them every
check of how `qwen4exp` plans a decode and of the `--kv` values it accepts and refuses.

Basalt 0.9.0 failed the same check for the same reason, with Mistral 5 Nano as the model its table lacked.

## Why it does not matter to a user of the image

No behaviour of the engine or the server is involved: two lists in Basalt's own files, a document and a test, are
out of step. The document is the right one of the two.

## What would change this

Another check of this test failing: the failure would no longer be the one line below.

## Failure lines

```
FAIL docs: the `kv` row reads as `Model: values` groups and `Model default` entries
```
