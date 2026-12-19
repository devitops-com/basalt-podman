# kv_q4_parity

- Verdict: not critical
- Images: all
- Analysed: 2026-12-19, Basalt eb3cd80d (0.10.0 and 65 commits), RTX PRO 4000 Blackwell, driver 595.71.05

## What the test checks

The kernels behind the 4-bit KV cache formats of the architecture `qwen4exp`, which Qwen4-35B-A3B and
Qwen3.8-Flash-Next share, among them `nvfp4`, the format the installer's configuration uses: the rotation applied
before quantising, the quantiser, the kernel that appends rows to the cache and the one that reads them back.
Five steps. No other model's code calls these kernels.

## What fails

Steps 1 to 4 pass: the rotation, the quantiser and the reading back agree with the host reference, bit for bit
where the test asks that. Step 5 stops with a CUDA error, an illegal memory access. It checks the kernel that
appends rows in one pass (`kv_append_fp4_bf16`) against the two-pass way, in three places a row can go: the cache
on the card, a staging buffer on the card, and a copy in host memory.

For the copy in host memory the test hands the kernel ordinary memory of the process (a `std::vector`). A kernel
on this card cannot write there. Tried directly, in the same kind of container: a kernel writing to ordinary
memory ends with the same illegal memory access, and one writing to pinned, device-mapped memory works.

## Why it does not matter to a user of the image

The engine never gives a kernel ordinary memory. Its host copy of the KV cache is pinned and device-mapped
(`cudaHostAlloc` with `cudaHostAllocMapped`, `src/models/qwen4exp/decode/layer.cpp`), which is the kind that works
here, and it exists only where the cache is streamed from RAM (`--kv-resident`); otherwise the kernel is given no
host copy at all. So the fault is in how the test sets up its own buffers on this machine.

What step 5 would have compared, the one-pass append against the two-pass one, is not reached here. The `nvfp4`
cache as a whole is checked by `kv_nvfp4_parity` and by `kv_stream_parity`, which pass.

## What would change this

A failure in steps 1 to 4, or `kv_nvfp4_parity` or `kv_stream_parity` failing.

## Failure lines

```
CUDA error in kv_append_fp4_bf16: an illegal memory access was encountered
```
