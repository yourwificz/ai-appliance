# Ollama Benchmarks

This document records measured inference performance of the AI appliance.

## Test Platform

- Dell PowerEdge R740
- 2× Intel Xeon Gold 6140
- 384 GB DDR4 ECC RAM
- 2× NVIDIA RTX 4000 Ada Generation 20 GB
- Ubuntu 24.04 LTS virtual machine on XCP-ng
- Ollama with both GPUs available
- `OLLAMA_NUM_PARALLEL=2`
- `OLLAMA_SCHED_SPREAD=false`
- `OLLAMA_FLASH_ATTENTION=1`

## Earlier Results

These figures come from the earlier one-shot script. Their measurement date, environment, Ollama version and model digest are not fully captured, so they are not a current baseline. Runs recorded in September after a host reboot measured about 67 tok/s for Gemma 4 26B; the cause of the difference is not established. See [`PROJECT_STATE.md`](../PROJECT_STATE.md). New results should come from the harness described under Method.

| Model | Cold load | Warm load | Generation |
|---|---:|---:|---:|
| Gemma 4 26B | ~30.3 s | ~0.48 s | ~78.5 tok/s |
| Gemma 4 E4B | — | — | ~75–77 tok/s |

## Gemma 4 26B — Storage Comparison

The Gemma 4 26B model was measured before and after moving the complete AI VM to the NVMe RAID10 storage pool.

| Storage | Cold load | Warm load | Generation |
|---|---:|---:|---:|
| Previous storage | ~37.8 s | ~0.54 s | ~79.7 tok/s |
| NVMe RAID10 | ~30.3 s | ~0.48 s | ~78.5 tok/s |

Moving the VM to NVMe storage reduced cold model loading time by approximately 7.5 seconds, or about 20%, while generation speed remained effectively unchanged.

This indicates that model loading is meaningfully affected by storage performance, while steady-state inference is primarily GPU-bound.

## Method

Results are produced with [`scripts/ollama-bench.sh`](../scripts/ollama-bench.sh). Running it against the appliance uses production GPUs, so the target, workload, duration and time window need approval first.

```bash
OLLAMA_HOST=172.17.0.1:11434 scripts/ollama-bench.sh --cache-state resident --rounds 5 gemma4:26b
```

`--dry-run` prints the settings and the request body without contacting the server. `--help` lists every option.

### What a run does

1. Reads the server version, the model's digest and quantization (`/api/tags`, `/api/show`) and the loaded models (`/api/ps`). The run stops before any generation request if the model is missing; the harness never pulls models.
2. If the model is not loaded, or is loaded with another context length, sends one `load` request on its own. Its `load_duration` is the model load time.
3. Sends `--rounds` rounds of `--concurrency` simultaneous requests. These are the `resident` requests.
4. Stops after the first round with a failed request.

Every request sends `num_ctx`, `num_predict`, `temperature`, `seed` and `think` explicitly. `top_k` and `top_p` are sent only when given; otherwise the model's defaults apply and are recorded from `/api/show`. `keep_alive` is never sent.

A request counts as failed on a curl error or timeout, a non-200 status, a body that is not a JSON object, an `error` field, `done` not true, no generated tokens, an empty response, or a response for another model. Exit codes: 0 all passed, 1 usage error, 2 preflight failed, 3 a request failed.

### Cache states

`--cache-state` records what the operator prepared, and the harness checks it against `/api/ps`:

| State | Meaning | Checked by the harness |
|---|---|---|
| `resident` | Model loaded with the same context length | Yes |
| `model-cold` | Model not loaded; its files may be in the page cache | Not loaded: yes |
| `storage-cold` | Model not loaded and its files evicted from the page cache by the operator | Not loaded: yes. Page cache: no, recorded as declared |
| `unknown` | Nothing asserted (default) | Residency is still recorded |

The harness does not unload models or drop caches. A model stopped with `ollama stop` is `model-cold`, not `storage-cold`. Report the three states separately.

### Output

Each run writes a new directory under `benchmark-results/` (ignored by Git), named by UTC time, model and process ID:

| File | Content |
|---|---|
| `summary.json` | Status, model, server version, settings, cache state, per-phase min/median/max, per-round aggregate throughput |
| `results.jsonl` | One parsed line per request, including failure reasons |
| `rounds.jsonl` | Wall time per round |
| `requests/*.response.json` | Raw response bodies |
| `request.json`, `prompt.txt` | Exact request body and prompt; `settings.json` holds the prompt's SHA-256 |
| `model.json`, `api-*.json` | Model metadata and raw API responses, including `/api/ps` before and after |
| `environment.json` | Harness version, script hash, Git commit, client tool versions |
| `gpu-before.csv`, `gpu-after.csv` | `nvidia-smi` snapshot, if available on the machine running the harness |

If a run stops early, a `STATUS` file records why and the partial data stays.

### Limits

- Repeating one prompt lets Ollama reuse its prompt cache, so `resident` prompt throughput may cover only a few tokens. Check `prompt_eval_count` before quoting prompt throughput.
- The GPU snapshot describes the machine running the harness, which is the Ollama host only when the harness runs there.
- Ollama server settings such as `OLLAMA_NUM_PARALLEL` are not visible through the API. Record them from the systemd drop-in in use.
- Requests above `OLLAMA_NUM_PARALLEL` queue on the server; per-request durations exclude queueing, while round wall time includes it.
- A few rounds are not a statistical study. Report the number of requests with every figure.

The offline tests in [`tests/ollama-bench/`](../tests/ollama-bench/) run the harness against a mock API. They check the harness, not performance.

## Notes

These results are intended as practical appliance measurements rather than synthetic GPU benchmarks.

Results may vary with:

- model quantization,
- context size,
- prompt length,
- Ollama version,
- concurrent requests,
- GPU scheduling,
- storage state and caching,
- model residency in VRAM.

The benchmark methodology and scripts may evolve as the appliance develops.
