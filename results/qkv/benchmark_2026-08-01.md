# K-ary QKV ROSA benchmark

## Method

- Sequence length: T=256.
- CPU baseline: single-process, single-thread pure Python suffix automaton (`samx_qkv_k`).
- 4-bit semantic oracle: direct longest/recent-match reference corresponding to RWKV-v8 `260222_rosa4bitLM_L12.py`; this is a correctness oracle, not an optimized implementation.
- FPGA: host → UDP → AC620/EP4CE10F17 → UDP → host end-to-end RTT, including the host network stack and scheduling.
- Every FPGA response had exact-length checking and per-token validation of both `y_sym` and `nomatch`.
- Host CPU: Intel Xeon E5-2675 v3; Python 3.13.14.

## Results

| Configuration | Implementation | Samples | Mean | Median | P95 | Throughput | Fail / retry / token error |
|---|---|---:|---:|---:|---:|---:|---:|
| KB2/C2 | Python SAM | 1000 | 1.798 ms | 1.428 ms | 3.558 ms | 284,714 channel-token/s | 0 / 0 / 0 |
| KB2/C2 | FPGA UDP verified | 1000 | 1.726 ms | 0.922 ms | 4.140 ms | 296,608 channel-token/s | 0 / 0 / 0 |
| KB4/C1 | Python SAM | 1000 | 0.714 ms | 0.619 ms | 1.410 ms | 358,422 channel-token/s | 0 / 0 / 0 |
| KB4/C1 | 260222 brute-force oracle | 30 | 1345.814 ms | 1348.885 ms | 1419.814 ms | 190 channel-token/s | 0 / 0 / 0 |
| KB4/C1 | FPGA UDP verified | 1000 | 2.271 ms | 0.881 ms | 9.280 ms | 112,734 channel-token/s | 0 / 0 / 0 |

## Ratios

A ratio above 1 means the FPGA is faster.

| Comparison | Mean / throughput ratio | Median-latency ratio |
|---|---:|---:|
| KB2/C2 FPGA vs Python SAM | 1.042x | 1.549x |
| KB4/C1 FPGA vs Python SAM | 0.315x | 0.703x |
| KB4/C1 FPGA vs brute-force oracle | 592.65x | — |

KB2/C2 approximately breaks even with the optimized Python baseline despite including the complete UDP round trip. KB4/C1 does not beat the optimized Python SAM end-to-end because one channel is too small a job to amortize UDP and host scheduling overhead. The 592.65x result is only a comparison with the brute-force semantic oracle and must not be presented as the speedup over an optimized CPU implementation.

The FPGA mean and P95 contain substantial Windows network scheduling tail latency. A core cycle counter is required before quoting pure accelerator latency.
