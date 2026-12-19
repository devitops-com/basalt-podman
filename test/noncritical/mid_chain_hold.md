# mid_chain_hold

- Verdict: not critical
- Images: all
- Analysed: 2026-12-19, Basalt eb3cd80d (0.10.0 and 65 commits), RTX PRO 4000 Blackwell, driver 595.71.05

## What the test checks

A safety net of the kernel that runs the middle of the decode chain (`mid_chain`) of the architecture `qwen4exp`,
which Qwen4-35B-A3B and Qwen3.8-Flash-Next share; no other model's code launches it. All of that kernel's blocks
have to be on the card at once, since they wait for each other. Were another kernel to hold a processor of the
card (an SM), one block could not start and the rest would wait. So the waits have a bound: held longer, the
kernel gives up, sets a word that says so, and ends cleanly. The test makes that happen on purpose: it has a second
kernel hold one SM for 50 ms, below the bound, and expects the decode kernel to wait until the SM is free and then
to produce the same bits as an unhindered launch.

## What fails

The situation the test wants does not arise on this card. With one of its 70 SMs held, the decode kernel does
not wait: it ends 0.1 ms after its launch, without an error, with the abort word clear, and its output is the
same as an unhindered launch's, bit for bit (the test prints "0 bytes differ"). The test counts the kernel not
having waited as unexpected.

## Why it does not matter to a user of the image

Nothing went wrong in the kernel: it ran, and its result is right. What the test could not do is put it into the
state the safety net is for. The kernel's results themselves are checked by `mid_chain_parity` and
`mid_chain_parity_a3b`, which pass.

What stays unverified on this card is the safety net: whether the kernel would give up cleanly if it ever did
have to wait past the bound. By the test's own account, Basalt's decode keeps every other kernel away from this
one, so that is not a state the service gets into.

## What would change this

`mid_chain_parity` failing, or this test reporting differing bytes or a CUDA error.

## Failure lines

```
mid_chain_parity --hold: 1 unexpected
```
