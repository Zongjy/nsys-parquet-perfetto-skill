---
name: nsys-parquet-perfetto-skill
description: Export NVIDIA Nsight Systems `.nsys-rep` or `.qdrep` reports to native Nsight Parquet tables, then use the Rust and Apache DataFusion converter to create Perfetto/Chrome Trace JSON and aligned event Parquet. Use when Codex needs a fast, SQLite-free conversion of Nsight CUDA kernel, H2D/D2H/D2D memcpy, CUDA Runtime, NVTX, or GPU Metrics timelines; device-wide SM/Tensor/DRAM counter tracks; CPU-API-to-GPU flows; Perfetto-compatible output without Trace Health errors; process-aware multi-device tracks; or outputs under `$HOME/.nsys-workspace/REPORT_NAME/`.
---

# Nsight Parquet to Perfetto

Use the deterministic workflow. Do not use SQLite or `nsys2json.py` as
the data path. The Rust implementation reproduces the relevant `nsys2json`
semantics over Nsight's native Parquet export.

## Convert reports

Run:

```bash
bash <skill-dir>/scripts/convert_nsys.sh /absolute/path/report.nsys-rep
```

Treat the report path as the complete user interface. Do not ask the user for
an output directory, Rust project path, Parquet table list, or additional
conversion flags.

Pass multiple reports to process them sequentially:

```bash
bash <skill-dir>/scripts/convert_nsys.sh first.nsys-rep second.nsys-rep
```

The script performs all required steps:

1. Verify that `cargo` is already available in `PATH`; fail immediately without
   downloading or installing it when absent.
2. Select the newest installed versioned `nsys` CLI without changing the
   system-wide alternative.
3. Export every report with `nsys export --type=parquetdir
   --ts-normalize=true`.
4. Prefer the updated local converter at
   `${NSYS2PERFETTO_SOURCE:-$HOME/nsys2perfetto-datafusion}` when its
   `Cargo.toml` exists; otherwise query crates.io for the latest stable
   `nsys2perfetto-datafusion`. Execute it with `cargo run --locked --release
   --manifest-path ...`. Set `NSYS2PERFETTO_SOURCE` for another development
   checkout or `NSYS2PERFETTO_VERSION` for a reproducible historical crate.
   Require converter `0.3.0` or newer by default for GPU Metrics support. An
   explicitly selected older converter is allowed with a warning.
5. Discover `StringIds`, CUDA kernel, CUDA memcpy, CUDA Runtime, NVTX,
   `GPU_METRICS`, and `TARGET_INFO_GPU_METRICS` Parquet tables. Read available
   categories through DataFusion. Treat the two GPU Metrics tables as a pair
   and join them on `(typeId, metricId)` so multi-GPU samples cannot cross.
   Missing timeline categories are skipped; missing `StringIds` uses stable
   numeric fallback names. A metrics-only report is valid.
6. Keep NVTX push/pop ranges (`eventType = 59`), map process IDs to devices,
   and project NVTX ranges to kernels through Runtime overlap and
   `correlationId`, matching `nsys2json`.
7. Write matched CUDA Runtime launch slices and connect each CPU launch site to
   its GPU kernel by `(PID, correlationId)` using numeric Perfetto `s`/`f`
   flows. Also retain `cudaDeviceSynchronize` and `cudaStreamSynchronize`
   Runtime slices, including versioned and per-thread-default-stream suffixes;
   these synchronization calls have no fabricated GPU flow. Create explicitly
   named and sorted process-aware CUDA hardware context/stream tracks whose
   slices use CUPTI `start`/`end` intervals. Under
   every device, create a topmost kernel-only `CUDA Core Timeline`, followed by
   combined H2D/D2H `PCIe Usage`, D2D copy, HW Context/Stream, NVTX Kernel,
   CUDA API, and NVTX Thread children. Preserve every kernel on its original HW
   context/stream and project it exactly once to the overlap-safe CUDA Core
   Timeline; never include H2D, D2H, or D2D on that timeline. Give each linked
   kernel both its original API-to-stream flow and an independent API-to-Core
   projection flow so either copy retains its launch chain. Preserve every
   memcpy on its original HW context/stream as well as its device usage
   projection. Give each linked H2D/D2H copy both its original API-to-stream
   flow and an independent API-to-PCIe projection flow; keep D2D outside PCIe
   Usage. Discover any number of devices dynamically; when a PID has no GPU
   activity of its own, project it to all devices observed in the trace instead
   of creating `Device -1`. Emit both NVTX kinds as ordered `B`/`E` stacks so
   Perfetto preserves their push/pop parent-child hierarchy. Use the minimum
   number of adjacent lanes for overlapping CUDA API and raw CUPTI complete
   events. Keep nested projected NVTX ranges on one stack and move only
   partially crossing kernel envelopes to an adjacent NVTX Kernel lane. Within
   every device, group equal source thread IDs and order each group as NVTX
   Kernel, NVTX Thread, then CUDA API. Do not connect consecutive kernels on a
   stream. Namespace numeric flow IDs by report name so distinct converted
   reports can be merged without duplicate flow starts.
8. Emit each GPU metric as a Perfetto `C` counter under a separate
   `GPU Metrics / CUDA Device N (device-wide)` process. Preserve raw integer
   values and definitive Nsight metric names; do not attribute device-wide
   samples to a CUDA PID or context. Add `gpu_metric` rows and explicit device,
   metric, value, and unit columns to aligned event Parquet. Also add detailed
   H2D, D2H, and D2D slices and API-to-copy flows. Stream Perfetto JSON directly
   through gzip so no uncompressed JSON is materialized.
9. Validate gzip integrity and, when `jq` is installed, validate that the
   decompressed JSON is a non-empty array and that reports with GPU Metrics
   contain `gpu_metrics` counter events. When `PERFETTO_TRACE_PROCESSOR`
   points to an executable, or `trace_processor_shell`/`trace_processor` is in
   `PATH`, import the completed trace and fail on every nonzero Perfetto
   `error` or `data_loss` statistic. Otherwise report that authoritative Trace
   Health validation was skipped; never silently claim it passed.

## Output layout

For `model.nsys-rep`, always write under:

```text
$HOME/.nsys-workspace/model/
├── parquet/                               # Native Nsight tables
├── model.perfetto.json.gz                 # Gzip stream containing only JSON
├── model.perfetto.parquet                 # NVTX/kernel analysis table
└── model.kernel_dependencies.parquet      # Empty compatibility table
```

The report name is the input basename with `.nsys-rep` or `.qdrep` removed.
Do not place final JSON beside the source report. The `.json.gz` is not an
archive and contains no Parquet files; it is one gzip-compressed Chrome Trace
JSON stream that Perfetto opens transparently.

Set `NSYS_WORKSPACE_ROOT` to override `$HOME/.nsys-workspace`. Do not hard-code
a user home directory in the script or instructions.

## Verify results

After conversion, report:

- selected `nsys` version;
- Rust converter summary counts for kernels, linked CUDA API launches, stream
  and Core launch dependencies, captured CUDA synchronization APIs, memcpy
  directions, stream copy links, PCIe projection links, CPU NVTX, projected
  NVTX, GPU metric devices/series/samples, additional stream/projected-NVTX
  lanes, JSON events, and Parquet rows;
- Perfetto Trace Health validation status (`passed` or explicitly `skipped`);
- exact JSON and Parquet paths;
- output sizes.

For launch-link validation, every linked kernel must contain exactly one parsed
CPU-API-to-original-stream flow and one CPU-API-to-Core-projection flow. Every
linked memcpy keeps its API-to-original-stream flow, and each linked H2D/D2H
copy additionally has exactly one API-to-PCIe-projection flow. Flow endpoints
are placed inside their slices and kept time-monotonic even when GPU execution
starts before the CUDA Runtime API returns.

Always end the handoff with the absolute Perfetto JSON path so the user can
open it immediately.

Treat any nonzero command status as a failed conversion. Never publish partial
JSON after an Nsight exporter or DataFusion error. Source reports are read-only.

For output columns and flow semantics, read
[references/output-schema.md](references/output-schema.md).
