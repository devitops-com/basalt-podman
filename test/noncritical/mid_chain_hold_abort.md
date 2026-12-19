# mid_chain_hold_abort

- Verdict: not critical
- Images: all
- Analysed: 2026-12-19, Basalt eb3cd80d (0.10.0 and 65 commits), RTX PRO 4000 Blackwell, driver 595.71.05

## What the test checks

The same safety net as `mid_chain_hold`, past its bound: a second kernel holds one SM of the card for 600 ms,
longer than the 200 ms the decode kernel's waits allow. The test expects the kernel to give up at the bound, to set
the word that says so, to end cleanly, and the next launch to be right again.

## What fails

As in `mid_chain_hold`, the situation does not arise on this card: with one of its 70 SMs held, the decode kernel
ends 0.1 ms after its launch, without an error. So it never waits, never reaches the bound and never sets the
word, which the test counts as two unexpected results. The next launch gives the same bits as an unhindered one.

## Why it does not matter to a user of the image

For the reasons `mid_chain_hold.md` gives: the kernel's results are right and are checked by `mid_chain_parity`
and `mid_chain_parity_a3b`, which pass. What stays unverified on this card is the giving up itself, in a state
that Basalt's decode does not get into.

## What would change this

`mid_chain_parity` failing, or this test reporting differing bytes or a CUDA error.

## Failure lines

```
mid_chain_parity --hold: 2 unexpected
```
