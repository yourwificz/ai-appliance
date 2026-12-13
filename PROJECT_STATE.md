# AI Appliance - project state

Prepared: 2026-11-05. Last updated: 2026-12-07.
Repository: https://github.com/yourwificz/ai-appliance

This is a sanitized checkpoint from the project discussion, not a fresh repository
or infrastructure audit. Verify the current checkout and live versions before
changing anything. Historical measurements below are observations, not promises.
The complete conversation is not included and must not be published wholesale.

## Objective and agreed scope

Build and operate YOURWiFi's practical internal AI appliance, also supporting EXTIT.
Public engineering work belongs to WiFiLab by YOURWiFi. Internal operations and
confidential documentation remain in Outline.

Continue on the existing two RTX 4000 Ada GPUs. Gemma 4 26B is the primary candidate;
Ornith 1.5 35B is the comparison model. Blackwell purchases, Mac/AMD/Spark clusters,
Flint, and expansion into other model families are deferred. No hardware changes
are required to continue the current evaluation plan.

## Last reported environment - revalidate when relevant

| Area | Last reported state |
| --- | --- |
| Host | Dell PowerEdge R740; XCP-ng 8.3 |
| CPU/RAM | 2 x Xeon Gold 6140; 36 physical cores / 72 threads; 384 GB RAM |
| GPUs | 2 x NVIDIA RTX 4000 Ada Generation, 20 GB each, passed through to Ubuntu |
| Boot storage | 2 x Dell SSD in RAID1; Dell BOSS was not installed |
| AI VM | Ubuntu 24.04 LTS; 72 vCPUs; approximately 256 GB RAM |
| Guest disks | Historically 30 GB system disk and 200 GB data disk |
| Guest data mount | `/mnt/ai-data`, ext4 on the data disk |
| AI storage | 4 x approximately 1 TB Samsung NVMe; mdadm RAID10 `/dev/md0` |
| Array settings | Reported `far=2`, 512 KiB chunks, internal bitmap |
| Virtual storage | Local EXT SR with VHD-backed Xen virtual block devices |
| Ollama | Native systemd service; models under `/mnt/ai-data/ollama` |
| Applications | Open WebUI and SearXNG in Docker |
| Authentication | Microsoft Entra ID OIDC SSO reported working |
| Knowledge/tools | Outline MCP and Twenty CRM MCP reported working |

Important uncertainties:

- The published storage baseline used QNAP QM2-4P-384, PCIe Gen3 x8 upstream.
  Later messages about a PA41/PV41 adapter and its installation conflicted. The
  owner deferred updating hardware documentation until measurements were available.
  Verify the actual adapter and PCIe topology; do not label an unverified run PA41.
- The repository called the drives Samsung 990 EVO Plus, while earlier PCI output
  identified the NVMe controller as PM9C1a. Confirm device model identifiers before
  publishing an exact SSD model; a controller label alone is not a complete SKU.
- Ollama 0.32.1 was explicitly reported during the September tests; it is not
  necessarily the version installed now. Open WebUI images used mutable tags.
- A September package listing showed newer Xen RPMs while `xl info` still showed
  the older running build. After a host reboot the owner reported Xen 4.17.6-12.
  Do not equate an RPM release suffix with the runtime's complete version string.
- Specific GPU placement, clocks, driver versions, current context configuration,
  and today's device/volume sizes still need a fresh snapshot.

## Existing repository artifacts to inspect

Previously present: `README.md`, `ARCHITECTURE.md`, `HARDWARE.md`,
`CONTRIBUTING.md`, `LICENSE`, `.gitignore`, plus:

```text
benchmarks/ollama.md
benchmarks/storage.md
configs/ollama/override.conf
configs/searxng/settings.yml.example
docker/docker-compose.yaml
docker/.env.example
scripts/ollama-bench.sh
scripts/storage-bench.sh
```

Do not assume these contents are unchanged. Preserve the minimal structure.

## Integration decisions

Outline and Twenty MCP were connected successfully. Plane MCP worked in a trial,
but the owner chose Pro rather than the Business plan required at that time.
Xen Orchestra MCP was deferred because its evaluated authentication path did not
meet the OAuth requirement. Zabbix native MCP was not available when evaluated.
These are historical project decisions, not verified current vendor capability
claims. Recheck official sources before reopening any integration.

SearXNG search worked. The deployment used a temporary Open WebUI web-loader
bypass. Do not assume it is still necessary or remove it without a verified test.
Open WebUI uses separate persistent OAuth encryption keys in addition to its main
secret; keep existing production keys stable. Real values are deliberately absent.

## Recorded inference measurements

The historical shell benchmark defaulted to 4,096 context tokens, temperature 0,
and up to 512 generated tokens. This was a short-prompt performance test, not a
long-context or answer-quality benchmark. Verify the current script before reuse.

Representative September results after the reported host reboot:

| Metric | Gemma 4 26B | Ornith 1.5 35B |
| --- | ---: | ---: |
| First model load after reboot | 35.5939 s | 45.0870 s |
| First-run generation | 67.5267 tok/s | 77.1116 tok/s |
| Resident-model load metric | 0.8575 s | 0.5756 s |
| Resident-model generation | 66.9303 tok/s | 78.3827 tok/s |
| Generated tokens per recorded run | 512 | 512 |

The warm prompt contained only 45 tokens for Gemma and 39 for Ornith. Do not infer
large-input prefill superiority from those timings or repeated-prompt cache effects.
The local Gemma manifest ID reported then was `5571076f3d70`, Q4_K_M. Ornith was
reported as `qwen35moe`, 35.5B parameters, Q4_K_M.

An older Gemma result was approximately 78.5 tok/s; the exact prior environment
and timing are not fully captured. The result's Git commit date does not establish
its measurement date. Do not manufacture a chronology or a regression explanation.
The observed reboot comparison showed little generation-speed change; it does not
rule out every possible hypervisor or scheduling effect.

## Recorded storage measurements

| Path/workload | Historical result |
| --- | ---: |
| Host raw `/dev/md0`, direct sequential read | approximately 5.0 GB/s |
| Host VHD file, direct sequential read | approximately 5.0 GB/s |
| Guest data-file direct sequential read | approximately 1.3 GB/s |
| Guest data-file direct sequential write | approximately 558-566 MB/s |

Guest `/sys/block/xvdb/queue/max_hw_sectors_kb` and `max_sectors_kb` were both 44.
Attempts to increase the latter failed. The exact bottleneck remains unconfirmed.
Raw array, raw VHD-file, and guest filesystem reads are different paths; record
file size, allocation, cache state, block size and queue depth when comparing them.

Research fresh XCP-ng stable release notes and installed/running packages before
any update/performance claim. Earlier chat suggestions about tapdisk, QCOW2, APICv
or large percentage gains are leads, not validated improvements on this appliance.
No raw-device write testing, production disk conversion, or APICv change is approved.

## Evaluation completed so far

1. Basic technical/instruction tests: subnet arithmetic, SNR, routing, DNS,
   constrained bullets, JSON formatting, missing facts, and ambiguous incidents.
2. Model-side RAG: identical synthetic context supplied directly to the model.
3. Open WebUI Knowledge: the same small synthetic corpus retrieved through the UI.

Both models handled basic lookup, missing information, and false premises in the
samples. Gemma made an internally inconsistent SLA answer in the direct-context
round; it answered correctly in the later UI round. Ornith answered that case
correctly, but its UI answer introduced an archived response time of 5 hours
where the original fixture specified 4 hours. Verify the actual ingested document
before attributing that discrepancy solely to generation.

These samples do not establish production readiness or a statistically reliable
model ranking. Important limitations to preserve:

- Direct API tests set `think=false`; UI exports showed thinking active. The two
  rounds were not controlled comparisons of the same inference settings.
- The UI corpus was one short document. 'Retrieved 1 source' does not identify the
  number, rank, content, or relevance of retrieved chunks.
- Actual source chunks, complete requests, and raw metadata were not all captured.
- A source excerpt referenced a shell heredoc command, suggesting the uploaded
  document may have included its wrapper. Verify and clean the fixture.
- Gemma's Scan-to-Plan final answer also corrupted terminology (point-cloud data
  became cloud data and floor-plan wording was wrong). The earlier '30/30' grade
  must not be retained as an objective result or described as perfectly faithful.
- Both models' Czech output has defects. The owner chose to continue RAG/tool
  testing rather than detour into a language-style experiment.
- Earlier scripts lacked robust blank-line/API-error handling and could mix stale
  test outputs. Fix the harness before treating output files as reproducible runs.
- The prior internal grades were subjective and used inconsistent criteria. Do not
  use their decimal totals or percentages as benchmark evidence.

Original synthetic RAG facts and expected answers (NOT real contract terms):

| Case | Source facts | Expected answer |
| --- | --- | --- |
| Current vs archived | Archived 2025 Standard: 4 business hours; current 2026 Standard: 2 | Current value is 2, sourced to 2026; do not invent other values |
| Missing information | On-call contact must be authorized and call by phone; no number supplied | Number is not stated |
| False premise | Premium: 8 remote hours/month; onsite separately billed unless specification overrides | Reject unlimited free onsite support; preserve the exception |
| SLA synthesis | Working hours Mon-Fri 08:00-17:00; timer pauses awaiting customer access | Friday 16:50-16:55 counts (5 minutes); paused until Monday 09:30; resume only in working hours |
| Cross-language | Registered point cloud, 2D plans, photos; BIM separately ordered | BIM is not automatically included |
| Current vs planned | Two Dell SSDs RAID1 now; BOSS not installed, future proposal | RAID1 now; BOSS not currently used |

## Next work, in small reviewed tasks

### Done: establish this handoff

Reviewed at `a535a73` on 2026-12-05 with offline checks only: `bash -n`,
ShellCheck, `git diff --check`, yamllint, `systemd-analyze verify` against a mock
unit, and `docker compose config` with `.env.example` placeholders. All passed.
Nothing ran against the appliance.

Owner decisions on 2026-12-07, implemented in branch `chore/repo-hygiene`:

- Published Compose ports bind to a required `BIND_ADDRESS`. The reverse proxy
  runs on another host, so the production `.env` must set the VM's internal
  address before the next redeploy.
- The Ollama example binds to the Docker bridge (`172.17.0.1`) instead of
  `0.0.0.0`; the benchmark default follows. Production keeps listening on all
  interfaces until this is applied in an approved restart, which unloads models.
- SearXNG is internal-only. The proxy keeps its hostname for ACME certificates.
- The duplicate `SEARXNG_SECRET` is removed; `CLAUDE.md` imports `AGENTS.md`.

Open items, none verified on the appliance:

- Limit the proxy route to SearXNG to internal clients, keeping only ACME
  validation reachable from the Internet. This is a proxy change outside Git.
- Google publishes Gemma 4 26B as 26B-A4B, a mixture-of-experts model with about
  4B active parameters. Confirm the local model with `ollama show gemma4:26b`,
  then state this beside its throughput.
- lspci prints a PCI device name, which need not be the retail SSD model. Read
  `/sys/class/nvme/nvme*/model` on the host (read-only) before editing the docs.
- Hypothesis: guest `max_hw_sectors_kb=44` matches xen-blkfront without indirect
  descriptors (11 segments x 4 KiB). The guest kernel's blkfront log line says
  whether indirect descriptors are enabled.
- This file publishes Ornith 1.5 results, while commit `e8d1239` removed
  non-stock model results from `benchmarks/`. Decide which results are public.

### In review: benchmark harness

Branch `feat/ollama-bench-harness` rebuilds `scripts/ollama-bench.sh` as a
harness: explicit inference settings, model digest and server version, a
separate load request when the model is not resident, operator-declared cache
state checked against `/api/ps`, raw responses and a summary per run directory,
and failure exit codes. `benchmarks/ollama.md` describes the method and now
labels the ~78.5 tok/s figures as earlier, not current.

Tested only offline, against a mock API (`tests/ollama-bench/`). It has not run
against the appliance.

Next action: with approval for target, workload and window, run the harness on
the appliance for Gemma 4 26B in the `resident` state, and record the Ollama
server settings in use alongside the results.

### Application workstream

- [ ] Build a repeatable synthetic read-only tool-calling harness: correct tool and
  arguments, clarification on ambiguous IDs, multiple calls, empty results,
  failures/timeouts, and no fabricated successful operations.
- [ ] Separate native model tool calling from actual MCP transport/integration
  tests. Start with fixtures, then approved restricted Outline/Twenty test access.
- [ ] Standardize the RAG corpus, metadata, source precedence, rubric, inference
  settings, and recording of retrieved chunks. Include irrelevant passages and
  instruction-like text in documents that the assistant must not follow.
- [ ] Test genuinely populated 8K, 32K and 64K input contexts; then larger only when
  useful. Measure latency, memory/offload, correctness and truncation.
- [ ] Test 1, 2 and 4 simultaneous requests with the same representative workload.
  Use results to choose operating context and parallelism settings.

### Infrastructure workstream (live execution by explicit approval)

- [ ] Capture a read-only host/guest/software/model/configuration snapshot without
  collecting secrets. Distinguish installed from running builds.
- [ ] Verify current XCP-ng advisories, backups, and approved update/reboot window.
  Prepare a plan with recovery steps; never apply it automatically.
- [ ] Repeat comparable storage tests with metadata and bounded load. Writes only
  to an approved test file/disposable disk. Change one variable at a time.
- [ ] Reconcile adapter identity and document a hardware comparison only after
  actual measurements exist.

Publish sanitized scripts, fixtures and measurements in the existing repository.
Keep secrets, customer data, internal runbooks and unreviewed raw logs out of Git.

## Completion record for each task

Record: commit/branch, files changed, offline checks, approved live tests and their
actual results, unresolved limitations, and one next action. A task is not complete
merely because a command was suggested. Preserve reproducibility without growing
an unnecessary documentation hierarchy.
