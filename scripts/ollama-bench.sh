#!/usr/bin/env bash
#
# Ollama inference benchmark harness.
#
# Sends a fixed prompt to one model through the Ollama HTTP API and keeps the
# raw responses, the server and model metadata, and a summary in a new output
# directory per run. The method, the output layout and what the harness cannot
# observe are described in benchmarks/ollama.md.
#
# The harness never pulls, unloads or reloads models on purpose, never drops
# caches, and sends nothing anywhere except the Ollama endpoint it is given.

set -Eeuo pipefail

readonly HARNESS_VERSION="2.0.0"

readonly EXIT_USAGE=1
readonly EXIT_PREFLIGHT=2
readonly EXIT_REQUEST_FAILED=3

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
SCRIPT_PATH="${SCRIPT_DIR}/$(basename -- "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH
readonly REPO_ROOT="${SCRIPT_DIR}/.."
readonly DEFAULT_PROMPT_FILE="${REPO_ROOT}/benchmarks/fixtures/ollama/short-generation.txt"

# Matches configs/ollama/override.conf.
readonly DEFAULT_HOST="http://172.17.0.1:11434"

# Settings, all overridable on the command line.
MODEL=""
HOST_INPUT="${OLLAMA_HOST:-${DEFAULT_HOST}}"
PROMPT_FILE="${DEFAULT_PROMPT_FILE}"
OUTPUT_BASE="${BENCH_OUTPUT_DIR:-benchmark-results}"
ROUNDS=3
CONCURRENCY=1
NUM_CTX=4096
NUM_PREDICT=512
TEMPERATURE=0
SEED=42
TOP_K=""
TOP_P=""
THINK="false"
CACHE_STATE="unknown"
REQUEST_TIMEOUT=600
CONNECT_TIMEOUT=10
API_TIMEOUT=30
DRY_RUN=false

# Run state.
HOST=""
RUN_DIR=""
REQ_DIR=""
PAYLOAD_FILE=""
RUN_STATUS="incomplete"

usage() {
    cat <<'EOF'
Usage: ollama-bench.sh [options] MODEL

Benchmarks one Ollama model with a fixed prompt and records raw results,
metadata and a summary in a new directory under the output directory.

The model must already be present on the server; the harness never pulls,
unloads or reloads models on purpose.

Endpoint and output:
  --host URL             Ollama endpoint. Default: $OLLAMA_HOST, otherwise
                         http://172.17.0.1:11434. "host:port" is accepted.
  --output-dir DIR       Base directory for run directories.
                         Default: $BENCH_OUTPUT_DIR, otherwise ./benchmark-results
  --dry-run              Validate the settings and print the plan and the
                         request body. Contacts nothing and writes nothing.

Workload:
  --prompt-file FILE     Prompt fixture. Default:
                         benchmarks/fixtures/ollama/short-generation.txt
  --rounds N             Measured rounds. Default: 3
  --concurrency N        Requests sent at once in each round. Default: 1

Inference settings (sent explicitly in every request):
  --num-ctx N            Context length. Default: 4096
  --num-predict N        Maximum generated tokens. Default: 512
  --temperature X        Default: 0
  --seed N               Default: 42
  --top-k N              Default: not sent; the model default applies and is
                         recorded from /api/show
  --top-p X              Default: not sent, as for --top-k
  --think true|false|omit
                         Thinking mode. "omit" leaves the field out.
                         Default: false

Model and cache state:
  --cache-state STATE    What the operator asserts about the start state:
                           unknown       nothing asserted (default)
                           resident      model already loaded with these settings
                           model-cold    model not loaded; files may be in the
                                         page cache
                           storage-cold  model not loaded and its files not in
                                         the page cache, prepared by the operator
                         The harness checks residency through /api/ps and stops
                         if it contradicts the assertion. It cannot check the
                         page cache, so storage-cold is recorded as declared.

Timeouts (seconds):
  --request-timeout N    Per generation request. Default: 600
  --connect-timeout N    Default: 10

  -h, --help             Show this help.

Exit codes: 0 all requests passed; 1 usage error; 2 preflight failed, no
generation request sent; 3 a generation request failed or the run stopped.
EOF
}

log() {
    printf '%s\n' "$*" >&2
}

die() {
    local code="$1"
    shift
    log "Error: $*"
    exit "${code}"
}

usage_error() {
    log "Error: $*"
    log "Run with --help for usage."
    exit "${EXIT_USAGE}"
}

require_value() {
    # $1 option name, $2 number of remaining arguments
    if (( $2 < 2 )); then
        usage_error "$1 requires a value"
    fi
}

is_positive_int() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

is_int() {
    [[ "$1" =~ ^-?[0-9]+$ ]]
}

is_decimal() {
    [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --host) require_value "$1" $#; HOST_INPUT="$2"; shift 2 ;;
            --output-dir) require_value "$1" $#; OUTPUT_BASE="$2"; shift 2 ;;
            --prompt-file) require_value "$1" $#; PROMPT_FILE="$2"; shift 2 ;;
            --rounds) require_value "$1" $#; ROUNDS="$2"; shift 2 ;;
            --concurrency) require_value "$1" $#; CONCURRENCY="$2"; shift 2 ;;
            --num-ctx) require_value "$1" $#; NUM_CTX="$2"; shift 2 ;;
            --num-predict) require_value "$1" $#; NUM_PREDICT="$2"; shift 2 ;;
            --temperature) require_value "$1" $#; TEMPERATURE="$2"; shift 2 ;;
            --seed) require_value "$1" $#; SEED="$2"; shift 2 ;;
            --top-k) require_value "$1" $#; TOP_K="$2"; shift 2 ;;
            --top-p) require_value "$1" $#; TOP_P="$2"; shift 2 ;;
            --think) require_value "$1" $#; THINK="$2"; shift 2 ;;
            --cache-state) require_value "$1" $#; CACHE_STATE="$2"; shift 2 ;;
            --request-timeout) require_value "$1" $#; REQUEST_TIMEOUT="$2"; shift 2 ;;
            --connect-timeout) require_value "$1" $#; CONNECT_TIMEOUT="$2"; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --) shift; break ;;
            -*) usage_error "unknown option: $1" ;;
            *)
                if [[ -n "${MODEL}" ]]; then
                    usage_error "only one model can be given (got '${MODEL}' and '$1')"
                fi
                MODEL="$1"
                shift
                ;;
        esac
    done
    if (( $# > 0 )); then
        if [[ -n "${MODEL}" || $# -gt 1 ]]; then
            usage_error "only one model can be given"
        fi
        MODEL="$1"
    fi
}

validate_args() {
    [[ -n "${MODEL}" ]] || usage_error "no model given"
    [[ "${MODEL}" =~ ^[A-Za-z0-9._/:-]+$ ]] \
        || usage_error "model name contains unexpected characters: ${MODEL}"

    local name value
    for name in ROUNDS CONCURRENCY NUM_CTX NUM_PREDICT REQUEST_TIMEOUT CONNECT_TIMEOUT; do
        value="${!name}"
        is_positive_int "${value}" \
            || usage_error "$(option_name "${name}") must be a positive integer, got '${value}'"
    done
    is_decimal "${TEMPERATURE}" \
        || usage_error "--temperature must be a non-negative number, got '${TEMPERATURE}'"
    is_int "${SEED}" || usage_error "--seed must be an integer, got '${SEED}'"
    if [[ -n "${TOP_K}" ]]; then
        is_positive_int "${TOP_K}" || usage_error "--top-k must be a positive integer, got '${TOP_K}'"
    fi
    if [[ -n "${TOP_P}" ]]; then
        if ! is_decimal "${TOP_P}" || ! awk -v p="${TOP_P}" 'BEGIN { exit !(p > 0 && p <= 1) }'; then
            usage_error "--top-p must be greater than 0 and at most 1, got '${TOP_P}'"
        fi
    fi
    case "${THINK}" in
        true|false|omit) ;;
        *) usage_error "--think must be true, false or omit, got '${THINK}'" ;;
    esac
    case "${CACHE_STATE}" in
        unknown|resident|model-cold|storage-cold) ;;
        *) usage_error "--cache-state must be unknown, resident, model-cold or storage-cold, got '${CACHE_STATE}'" ;;
    esac
    [[ -f "${PROMPT_FILE}" && -r "${PROMPT_FILE}" ]] \
        || usage_error "prompt file is not a readable file: ${PROMPT_FILE}"
    [[ -n "${OUTPUT_BASE}" ]] || usage_error "--output-dir must not be empty"

    HOST="$(normalize_host "${HOST_INPUT}")" || exit "${EXIT_USAGE}"

    # Ollama names without a tag mean ":latest"; normalize so that the names
    # match /api/tags and /api/ps.
    if [[ "${MODEL##*/}" != *:* ]]; then
        MODEL="${MODEL}:latest"
    fi
}

option_name() {
    case "$1" in
        NUM_CTX) echo "--num-ctx" ;;
        NUM_PREDICT) echo "--num-predict" ;;
        REQUEST_TIMEOUT) echo "--request-timeout" ;;
        CONNECT_TIMEOUT) echo "--connect-timeout" ;;
        *) echo "--$(tr '[:upper:]' '[:lower:]' <<<"$1")" ;;
    esac
}

normalize_host() {
    # Accepts the forms OLLAMA_HOST takes: URL, host:port or host.
    local host="$1" authority
    host="${host%/}"
    case "${host}" in
        http://*|https://*) ;;
        *://*)
            log "Error: unsupported scheme in host '$1'; use http:// or https://"
            return 1
            ;;
        "")
            log "Error: the Ollama host is empty"
            return 1
            ;;
        *) host="http://${host}" ;;
    esac
    authority="${host#*://}"
    if [[ "${authority}" == */* ]]; then
        log "Error: the Ollama host must not contain a path: '$1'"
        return 1
    fi
    if [[ -z "${authority}" ]]; then
        log "Error: the Ollama host has no address: '$1'"
        return 1
    fi
    # Ollama's default port applies when none is given.
    if [[ ! "${authority}" =~ :[0-9]+$ ]]; then
        host="${host}:11434"
    fi
    printf '%s\n' "${host}"
}

check_dependencies() {
    local command
    for command in curl jq sha256sum awk date; do
        command -v "${command}" >/dev/null 2>&1 \
            || die "${EXIT_USAGE}" "required command '${command}' is not installed"
    done
}

# Writes the request body shared by every generation request.
build_payload() {
    local prompt_text_file="$1" out="$2"
    jq -n \
        --arg model "${MODEL}" \
        --rawfile prompt "${prompt_text_file}" \
        --argjson num_ctx "${NUM_CTX}" \
        --argjson num_predict "${NUM_PREDICT}" \
        --argjson temperature "${TEMPERATURE}" \
        --argjson seed "${SEED}" \
        --arg top_k "${TOP_K}" \
        --arg top_p "${TOP_P}" \
        --arg think "${THINK}" \
        '{
            model: $model,
            prompt: $prompt,
            stream: false,
            options: (
                {
                    num_ctx: $num_ctx,
                    num_predict: $num_predict,
                    temperature: $temperature,
                    seed: $seed
                }
                + (if $top_k == "" then {} else {top_k: ($top_k | tonumber)} end)
                + (if $top_p == "" then {} else {top_p: ($top_p | tonumber)} end)
            )
        }
        + (if $think == "omit" then {} else {think: ($think == "true")} end)' \
        >"${out}"
}

# Writes the prompt as sent: the fixture without its trailing newlines.
write_prompt_text() {
    local out="$1" prompt
    prompt="$(<"${PROMPT_FILE}")"
    [[ -n "${prompt//[[:space:]]/}" ]] || usage_error "prompt file is empty: ${PROMPT_FILE}"
    printf '%s' "${prompt}" >"${out}"
}

settings_json() {
    jq -n \
        --arg host "${HOST}" \
        --arg prompt_file "${PROMPT_FILE}" \
        --argjson rounds "${ROUNDS}" \
        --argjson concurrency "${CONCURRENCY}" \
        --argjson num_ctx "${NUM_CTX}" \
        --argjson num_predict "${NUM_PREDICT}" \
        --argjson temperature "${TEMPERATURE}" \
        --argjson seed "${SEED}" \
        --arg top_k "${TOP_K}" \
        --arg top_p "${TOP_P}" \
        --arg think "${THINK}" \
        --arg cache_state "${CACHE_STATE}" \
        --argjson request_timeout "${REQUEST_TIMEOUT}" \
        --argjson connect_timeout "${CONNECT_TIMEOUT}" \
        '{
            host: $host,
            prompt_file: $prompt_file,
            rounds: $rounds,
            concurrency: $concurrency,
            num_ctx: $num_ctx,
            num_predict: $num_predict,
            temperature: $temperature,
            seed: $seed,
            top_k: (if $top_k == "" then "model default" else ($top_k | tonumber) end),
            top_p: (if $top_p == "" then "model default" else ($top_p | tonumber) end),
            think: (if $think == "omit" then "not sent" else ($think == "true") end),
            keep_alive: "not sent; the server default applies",
            declared_cache_state: $cache_state,
            request_timeout_s: $request_timeout,
            connect_timeout_s: $connect_timeout
        }'
}

dry_run() {
    local tmp
    tmp="$(mktemp -d)"
    # shellcheck disable=SC2064  # expand now: tmp is local
    trap "rm -rf -- '${tmp}'" EXIT
    write_prompt_text "${tmp}/prompt.txt"
    build_payload "${tmp}/prompt.txt" "${tmp}/request.json"
    log "Dry run: no request sent and nothing written."
    jq -n \
        --arg model "${MODEL}" \
        --slurpfile settings <(settings_json) \
        --slurpfile request "${tmp}/request.json" \
        --arg prompt_sha256 "$(sha256sum "${tmp}/prompt.txt" | awk '{print $1}')" \
        '{model: $model, settings: $settings[0], prompt_sha256: $prompt_sha256, request: $request[0]}'
}

# Calls a non-generation endpoint and stores the JSON body.
# $1 method, $2 path, $3 output file, $4 optional request body
api_call() {
    local method="$1" path="$2" out="$3" body="${4:-}"
    local -a args=(
        --silent --show-error
        --connect-timeout "${CONNECT_TIMEOUT}"
        --max-time "${API_TIMEOUT}"
        --request "${method}"
        --output "${out}"
        --write-out '%{http_code}'
    )
    if [[ -n "${body}" ]]; then
        args+=(--header 'Content-Type: application/json' --data-binary "${body}")
    fi
    local status curl_rc=0
    status="$(curl "${args[@]}" "${HOST}${path}")" || curl_rc=$?
    if (( curl_rc != 0 )); then
        log "Error: ${method} ${path} failed (curl exit ${curl_rc})"
        return 1
    fi
    if [[ "${status}" != "200" ]]; then
        log "Error: ${method} ${path} returned HTTP ${status}: $(head -c 300 "${out}" 2>/dev/null || true)"
        return 1
    fi
    if ! jq -e 'type == "object"' "${out}" >/dev/null 2>&1; then
        log "Error: ${method} ${path} returned a body that is not a JSON object"
        return 1
    fi
}

# Prints the /api/ps entry for the model, or nothing if it is not loaded.
ps_entry() {
    jq -c --arg m "${MODEL}" \
        '[.models[]? | select(.name == $m or .model == $m)] | first // empty' "$1"
}

gpu_snapshot() {
    local out="$1"
    if ! command -v nvidia-smi >/dev/null 2>&1; then
        printf 'nvidia-smi not found on the host running the harness\n' >"${out}"
        return 0
    fi
    if ! timeout 15 nvidia-smi \
        --query-gpu=index,name,driver_version,pci.bus_id,pstate,temperature.gpu,clocks.sm,clocks.mem,clocks.max.sm,power.draw,power.limit,memory.used,memory.total,utilization.gpu \
        --format=csv >"${out}" 2>&1; then
        printf 'nvidia-smi failed; output above\n' >>"${out}"
    fi
}

tool_version() {
    "$@" 2>/dev/null | head -n 1 || true
}

write_environment() {
    local out="$1" git_commit="" git_dirty=""
    if git -C "${REPO_ROOT}" rev-parse --git-dir >/dev/null 2>&1; then
        git_commit="$(git -C "${REPO_ROOT}" rev-parse HEAD 2>/dev/null || true)"
        if [[ -n "$(git -C "${REPO_ROOT}" status --porcelain 2>/dev/null)" ]]; then
            git_dirty="true"
        else
            git_dirty="false"
        fi
    fi
    jq -n \
        --arg harness_version "${HARNESS_VERSION}" \
        --arg script_sha256 "$(sha256sum "${SCRIPT_PATH}" | awk '{print $1}')" \
        --arg git_commit "${git_commit}" \
        --arg git_dirty "${git_dirty}" \
        --arg bash_version "${BASH_VERSION}" \
        --arg curl_version "$(tool_version curl --version)" \
        --arg jq_version "$(tool_version jq --version)" \
        --arg kernel "$(uname -sr)" \
        --arg nproc "$(nproc 2>/dev/null || true)" \
        --arg loadavg "$(cat /proc/loadavg 2>/dev/null || true)" \
        '{
            harness: {
                version: $harness_version,
                script_sha256: $script_sha256,
                git_commit: (if $git_commit == "" then null else $git_commit end),
                git_dirty: (if $git_dirty == "" then null else ($git_dirty == "true") end)
            },
            client: {
                bash: $bash_version,
                curl: $curl_version,
                jq: $jq_version,
                kernel: $kernel,
                nproc: $nproc,
                loadavg_at_start: $loadavg
            }
        }' >"${out}"
}

now_utc() {
    date -u +%Y-%m-%dT%H:%M:%S.%3NZ
}

now_ns() {
    date +%s%N
}

# Sends one generation request and writes <id>.result.json.
# $1 request id, $2 phase, $3 round, $4 slot
run_request() {
    local id="$1" phase="$2" round="$3" slot="$4"
    local body="${REQ_DIR}/${id}.response.json"
    local err="${REQ_DIR}/${id}.curl-stderr.txt"
    local result="${REQ_DIR}/${id}.result.json"
    local started ended curl_rc=0 write_out="" valid=false

    started="$(now_utc)"
    write_out="$(curl \
        --silent --show-error \
        --connect-timeout "${CONNECT_TIMEOUT}" \
        --max-time "${REQUEST_TIMEOUT}" \
        --header 'Content-Type: application/json' \
        --data-binary "@${PAYLOAD_FILE}" \
        --output "${body}" \
        --write-out '%{http_code} %{time_total}' \
        "${HOST}/api/generate" 2>"${err}")" || curl_rc=$?
    ended="$(now_utc)"

    [[ -s "${err}" ]] || rm -f -- "${err}"
    [[ -e "${body}" ]] || : >"${body}"
    if [[ -s "${body}" ]] && jq -e 'type == "object"' "${body}" >/dev/null 2>&1; then
        valid=true
    fi

    local http_status="${write_out%% *}" time_total="${write_out##* }"
    [[ "${http_status}" =~ ^[0-9]{3}$ ]] || http_status="000"
    [[ "${time_total}" =~ ^[0-9]+(\.[0-9]+)?$ ]] || time_total="null"

    jq -n \
        --arg id "${id}" \
        --arg phase "${phase}" \
        --argjson round "${round}" \
        --argjson slot "${slot}" \
        --arg started "${started}" \
        --arg ended "${ended}" \
        --argjson curl_exit "${curl_rc}" \
        --arg http_status "${http_status}" \
        --argjson wall_time "${time_total}" \
        --arg model "${MODEL}" \
        --argjson valid "${valid}" \
        --slurpfile body <(if [[ "${valid}" == true ]]; then cat -- "${body}"; else echo null; fi) \
        '
        def secs: if type == "number" then . / 1e9 else null end;
        def rate(count; ns): if (count | type) == "number" and (ns | type) == "number" and ns > 0
            then count / (ns / 1e9) else null end;
        $body[0] as $b
        | [
            (if $curl_exit != 0 then "curl exit \($curl_exit)" else empty end),
            (if $http_status != "200" then "HTTP status \($http_status)" else empty end),
            (if $valid | not then "response body is empty or not a JSON object" else empty end),
            (if $valid then
                (if $b.error != null then "API error: \($b.error | tostring)" else empty end),
                (if $b.done != true then "response is not marked done" else empty end),
                (if ($b.eval_count // 0) <= 0 then "no generated tokens (eval_count)" else empty end),
                (if ($b.eval_duration // 0) <= 0 then "no eval_duration" else empty end),
                (if (($b.response // "") | length) == 0 and (($b.thinking // "") | length) == 0
                    then "empty response text" else empty end),
                (if $b.model != null and $b.model != $model
                    then "response is for model \($b.model)" else empty end)
             else empty end)
          ] as $failures
        | {
            id: $id,
            phase: $phase,
            round: $round,
            slot: $slot,
            started_at: $started,
            ended_at: $ended,
            ok: ($failures | length == 0),
            failures: $failures,
            curl_exit: $curl_exit,
            http_status: $http_status,
            client_wall_time_s: $wall_time,
            done_reason: $b.done_reason,
            total_duration_s: ($b.total_duration | secs),
            load_duration_s: ($b.load_duration | secs),
            prompt_eval_count: $b.prompt_eval_count,
            prompt_eval_duration_s: ($b.prompt_eval_duration | secs),
            prompt_tps: rate($b.prompt_eval_count; $b.prompt_eval_duration),
            eval_count: $b.eval_count,
            eval_duration_s: ($b.eval_duration | secs),
            generation_tps: rate($b.eval_count; $b.eval_duration),
            response_chars: (($b.response // "") | length),
            thinking_chars: (($b.thinking // "") | length)
          }
        ' >"${result}"
}

# Collects result files in id order; a missing result counts as a failure.
# $@ request ids
collect_results() {
    local id
    for id in "$@"; do
        if [[ -s "${REQ_DIR}/${id}.result.json" ]]; then
            jq -c . "${REQ_DIR}/${id}.result.json" >>"${RUN_DIR}/results.jsonl"
        else
            jq -nc --arg id "${id}" \
                '{id: $id, ok: false, failures: ["harness wrote no result for this request"]}' \
                >>"${RUN_DIR}/results.jsonl"
        fi
    done
}

# Prints how many of the given requests failed.
count_failures() {
    local id failed=0
    for id in "$@"; do
        if ! jq -e '.ok == true' "${REQ_DIR}/${id}.result.json" >/dev/null 2>&1; then
            failed=$((failed + 1))
        fi
    done
    echo "${failed}"
}

# Runs one round of CONCURRENCY simultaneous requests.
# $1 phase, $2 round, $3 number of requests. Returns 1 if any request failed.
run_round() {
    local phase="$1" round="$2" count="$3"
    local -a ids=() pids=()
    local slot id start_ns end_ns failed

    start_ns="$(now_ns)"
    for (( slot = 1; slot <= count; slot++ )); do
        id="$(printf '%s-r%03d-s%02d' "${phase}" "${round}" "${slot}")"
        ids+=("${id}")
        run_request "${id}" "${phase}" "${round}" "${slot}" &
        pids+=("$!")
    done
    for id in "${pids[@]}"; do
        wait "${id}" || true
    done
    end_ns="$(now_ns)"

    collect_results "${ids[@]}"
    failed="$(count_failures "${ids[@]}")"

    jq -nc \
        --arg phase "${phase}" \
        --argjson round "${round}" \
        --argjson requests "${count}" \
        --argjson failed "${failed}" \
        --argjson wall_ns "$(( end_ns - start_ns ))" \
        '{phase: $phase, round: $round, requests: $requests, failed: $failed,
          wall_time_s: ($wall_ns / 1e9)}' >>"${RUN_DIR}/rounds.jsonl"

    log "  ${phase} round ${round}: ${count} request(s), ${failed} failed"
    (( failed == 0 ))
}

write_summary() {
    local ended_at="$1"
    local results="${RUN_DIR}/results.jsonl" rounds="${RUN_DIR}/rounds.jsonl"
    [[ -e "${results}" ]] || : >"${results}"
    [[ -e "${rounds}" ]] || : >"${rounds}"
    jq -n \
        --arg run_id "$(basename -- "${RUN_DIR}")" \
        --arg status "${RUN_STATUS}" \
        --arg started_at "${RUN_STARTED_AT}" \
        --arg ended_at "${ended_at}" \
        --slurpfile settings "${RUN_DIR}/settings.json" \
        --slurpfile model "${RUN_DIR}/model.json" \
        --slurpfile version "${RUN_DIR}/api-version.json" \
        --slurpfile cache "${RUN_DIR}/cache-state.json" \
        --slurpfile results <(jq -c . "${results}") \
        --slurpfile rounds <(jq -c . "${rounds}") \
        '
        def median: sort | if length == 0 then null
            elif length % 2 == 1 then .[length / 2 | floor]
            else (.[length / 2 - 1] + .[length / 2]) / 2 end;
        def stats: map(select(type == "number"))
            | if length == 0 then null
              else {min: min, median: median, max: max} end;
        def phase_summary($p):
            ($results | map(select(.phase == $p))) as $r
            | ($r | map(select(.ok))) as $ok
            | if ($r | length) == 0 then null else {
                requests: ($r | length),
                ok: ($ok | length),
                generation_tps: ($ok | map(.generation_tps) | stats),
                prompt_tps: ($ok | map(.prompt_tps) | stats),
                load_duration_s: ($ok | map(.load_duration_s) | stats),
                total_duration_s: ($ok | map(.total_duration_s) | stats),
                client_wall_time_s: ($ok | map(.client_wall_time_s) | stats),
                prompt_eval_count: ($ok | map(.prompt_eval_count) | stats),
                eval_count: ($ok | map(.eval_count) | stats),
                done_reasons: ($ok | map(.done_reason // "none") | group_by(.)
                    | map({key: .[0], value: length}) | from_entries)
              } end;
        {
            run_id: $run_id,
            status: $status,
            started_at: $started_at,
            ended_at: $ended_at,
            model: $model[0],
            server_version: $version[0].version,
            settings: $settings[0],
            cache: $cache[0],
            requests: ($results | length),
            failed_requests: ($results | map(select(.ok | not)) | length),
            phases: {
                load: phase_summary("load"),
                resident: phase_summary("resident")
            },
            rounds: ($rounds | map(. as $round
                | ($results | map(select(.phase == $round.phase and .round == $round.round and .ok)))
                    as $ok
                | $round + {
                    generated_tokens: ($ok | map(.eval_count // 0) | add // 0),
                    aggregate_generation_tps: (if $round.wall_time_s > 0 and ($ok | length) > 0
                        then (($ok | map(.eval_count // 0) | add) / $round.wall_time_s)
                        else null end)
                  }))
        }' >"${RUN_DIR}/summary.json"
}

print_summary() {
    jq -r '
        def f: if . == null then "-" else (. * 100 | round / 100 | tostring) end;
        "Status:   \(.status)",
        "Model:    \(.model.name)  digest \(.model.digest // "?")  \(.model.quantization // "?")",
        "Server:   Ollama \(.server_version // "?")",
        "Cache:    declared \(.cache.declared), resident at start: \(.cache.resident_at_start)",
        "Requests: \(.requests), failed \(.failed_requests)",
        (.phases | to_entries[] | select(.value != null)
            | "\(.key): generation tok/s median \(.value.generation_tps.median | f)"
              + " (min \(.value.generation_tps.min | f), max \(.value.generation_tps.max | f)),"
              + " load s median \(.value.load_duration_s.median | f),"
              + " prompt tokens \(.value.prompt_eval_count.min // "-")-\(.value.prompt_eval_count.max // "-")")
    ' "${RUN_DIR}/summary.json"
}

on_exit() {
    local rc=$?
    if [[ -n "${RUN_DIR}" && -d "${RUN_DIR}" && ! -e "${RUN_DIR}/summary.json" ]]; then
        printf '%s\n' "${RUN_STATUS}" >"${RUN_DIR}/STATUS"
        log "Run stopped before a summary was written (status: ${RUN_STATUS}); partial data kept in ${RUN_DIR}"
    fi
    exit "${rc}"
}

preflight() {
    api_call GET /api/version "${RUN_DIR}/api-version.json" \
        || die "${EXIT_PREFLIGHT}" "cannot reach Ollama at ${HOST}"
    api_call GET /api/tags "${RUN_DIR}/api-tags.json" \
        || die "${EXIT_PREFLIGHT}" "cannot list models"

    local tag_entry
    tag_entry="$(jq -c --arg m "${MODEL}" \
        '[.models[]? | select(.name == $m or .model == $m)] | first // empty' \
        "${RUN_DIR}/api-tags.json")"
    [[ -n "${tag_entry}" ]] \
        || die "${EXIT_PREFLIGHT}" "model ${MODEL} is not on the server; the harness does not pull models"

    api_call POST /api/show "${RUN_DIR}/api-show.json" \
        "$(jq -nc --arg m "${MODEL}" '{model: $m}')" \
        || die "${EXIT_PREFLIGHT}" "cannot read model details for ${MODEL}"

    jq -n \
        --arg name "${MODEL}" \
        --argjson tag "${tag_entry}" \
        --slurpfile show "${RUN_DIR}/api-show.json" \
        '{
            name: $name,
            digest: $tag.digest,
            size_bytes: $tag.size,
            modified_at: $tag.modified_at,
            format: ($show[0].details.format // $tag.details.format),
            family: ($show[0].details.family // $tag.details.family),
            parameter_size: ($show[0].details.parameter_size // $tag.details.parameter_size),
            quantization: ($show[0].details.quantization_level // $tag.details.quantization_level),
            capabilities: $show[0].capabilities,
            default_parameters: $show[0].parameters
        }' >"${RUN_DIR}/model.json"

    api_call GET /api/ps "${RUN_DIR}/api-ps-before.json" \
        || die "${EXIT_PREFLIGHT}" "cannot read loaded models"

    local entry resident=false loaded_ctx="null"
    entry="$(ps_entry "${RUN_DIR}/api-ps-before.json")"
    if [[ -n "${entry}" ]]; then
        resident=true
        loaded_ctx="$(jq '.context_length // null' <<<"${entry}")"
    fi

    # A loaded runner with another context length is reloaded by the first
    # request, so it is not resident for these settings.
    local reload_expected=false
    if [[ "${resident}" == true && "${loaded_ctx}" != "null" && "${loaded_ctx}" != "${NUM_CTX}" ]]; then
        reload_expected=true
    fi

    case "${CACHE_STATE}" in
        resident)
            [[ "${resident}" == true ]] \
                || die "${EXIT_PREFLIGHT}" "--cache-state resident, but ${MODEL} is not loaded"
            [[ "${reload_expected}" == false ]] \
                || die "${EXIT_PREFLIGHT}" "--cache-state resident, but ${MODEL} is loaded with context ${loaded_ctx}, not ${NUM_CTX}"
            ;;
        model-cold|storage-cold)
            [[ "${resident}" == false ]] \
                || die "${EXIT_PREFLIGHT}" "--cache-state ${CACHE_STATE}, but ${MODEL} is loaded; unload it in an approved window first (the harness does not unload models)"
            ;;
    esac

    if [[ "${resident}" == true && "${reload_expected}" == false ]]; then
        NEEDS_LOAD_PHASE=false
    else
        NEEDS_LOAD_PHASE=true
    fi

    jq -n \
        --arg declared "${CACHE_STATE}" \
        --argjson resident "${resident}" \
        --argjson loaded_ctx "${loaded_ctx}" \
        --argjson reload_expected "${reload_expected}" \
        --argjson load_phase "${NEEDS_LOAD_PHASE}" \
        '{
            declared: $declared,
            declared_verified: (if $declared == "storage-cold"
                then "model not loaded verified; page cache state not verifiable by the harness"
                elif $declared == "unknown" then "nothing declared"
                else "verified through /api/ps" end),
            resident_at_start: $resident,
            loaded_context_length_at_start: $loaded_ctx,
            reload_expected: $reload_expected,
            load_phase: $load_phase
        }' >"${RUN_DIR}/cache-state.json"
}

main() {
    parse_args "$@"
    validate_args
    check_dependencies

    if [[ "${DRY_RUN}" == true ]]; then
        dry_run
        return 0
    fi

    trap on_exit EXIT

    mkdir -p -- "${OUTPUT_BASE}"
    local slug
    slug="$(tr -c 'A-Za-z0-9._-' '_' <<<"${MODEL}" | sed 's/_*$//')"
    RUN_DIR="${OUTPUT_BASE%/}/$(date -u +%Y%m%dT%H%M%SZ)-${slug}-$$"
    mkdir -- "${RUN_DIR}" || die "${EXIT_USAGE}" "cannot create a new run directory ${RUN_DIR}"
    REQ_DIR="${RUN_DIR}/requests"
    mkdir -- "${REQ_DIR}"
    RUN_STARTED_AT="$(now_utc)"

    log "Ollama benchmark ${HARNESS_VERSION}"
    log "Model:  ${MODEL}"
    log "Host:   ${HOST}"
    log "Output: ${RUN_DIR}"

    settings_json >"${RUN_DIR}/settings.json"
    write_prompt_text "${RUN_DIR}/prompt.txt"
    PAYLOAD_FILE="${RUN_DIR}/request.json"
    build_payload "${RUN_DIR}/prompt.txt" "${PAYLOAD_FILE}"
    jq --arg sha "$(sha256sum "${RUN_DIR}/prompt.txt" | awk '{print $1}')" \
        '. + {prompt_sha256: $sha}' "${RUN_DIR}/settings.json" >"${RUN_DIR}/settings.json.tmp"
    mv -- "${RUN_DIR}/settings.json.tmp" "${RUN_DIR}/settings.json"
    write_environment "${RUN_DIR}/environment.json"

    RUN_STATUS="preflight-failed"
    preflight
    gpu_snapshot "${RUN_DIR}/gpu-before.csv"

    RUN_STATUS="failed"
    local ok=true round
    if [[ "${NEEDS_LOAD_PHASE}" == true ]]; then
        log "Model is not resident for these settings: one load request first."
        run_round load 0 1 || ok=false
    fi
    if [[ "${ok}" == true ]]; then
        for (( round = 1; round <= ROUNDS; round++ )); do
            if ! run_round resident "${round}" "${CONCURRENCY}"; then
                ok=false
                log "Stopping after the failed round."
                break
            fi
        done
    fi

    gpu_snapshot "${RUN_DIR}/gpu-after.csv"
    api_call GET /api/ps "${RUN_DIR}/api-ps-after.json" \
        || log "Warning: could not read loaded models after the run"

    if [[ "${ok}" == true ]]; then
        RUN_STATUS="ok"
    fi
    write_summary "$(now_utc)"
    rm -f -- "${RUN_DIR}/STATUS"

    print_summary
    log "Results: ${RUN_DIR}"
    if [[ "${ok}" != true ]]; then
        exit "${EXIT_REQUEST_FAILED}"
    fi
}

main "$@"
