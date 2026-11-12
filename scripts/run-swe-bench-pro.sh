#!/usr/bin/env bash
# Create an isolated model and benchmark pair from an external Coder session.
set -euo pipefail
scripts=$(cd -- "$(dirname -- "$0")" && pwd)
"$scripts/create-swe-workspace.sh" --check-origin

if (( $# != 4 )); then
    echo "Usage: run-swe-bench-pro.sh CODER_CONFIG_DIR EXPERIMENT_NAME NODE OUTPUT_DIR" >&2
    exit 64
fi
config_dir=$1
experiment=$2
node=$3
output=$4
if [[ ! "$experiment" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ || ! "$node" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    echo "Use lowercase Coder names for the experiment and node." >&2
    exit 64
fi

umask 077
mkdir -- "$output"
model_workspace="$experiment-npu"
cpu_workspace="$experiment-cpu"
model=Qwen3.8-27B
revision=53541118b3461705f1e61532710ff0a759d59af0
unset CODER_URL CODER_SESSION_TOKEN
session=(coder --global-config "$config_dir")
remote() { "${session[@]}" ssh --disable-autostart "$@"; }
create() { "$scripts/create-swe-workspace.sh" "$config_dir" "$@"; }

# The caller checks physical device occupancy, node capacity, and storage before creating.
create "$model_workspace" --template ascend-devbox --parameter "node=$node" \
    --parameter flavor=npu-2x --parameter home_disk_size=20 --use-parameter-defaults --yes
model_address=$(remote "$model_workspace" -- 'python3 -c '"'"'import ipaddress,socket; a=ipaddress.ip_address(socket.gethostbyname(socket.gethostname())); assert a.version == 4 and not a.is_loopback; print(a)'"'"'')
if [[ ! "$model_address" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Cannot establish the model workspace address." >&2
    exit 1
fi
key=$(openssl rand -hex 32)
printf '%s\n' "$key" | remote "$model_workspace" -- 'umask 077; mkdir /root/swe-model; cat >/root/swe-model/api.key'
remote "$model_workspace" -- 'bash -s' <<'MODEL'
set -e
umask 077
cd /root/swe-model
test -r /models/Qwen/Qwen3.8-27B/config.json
count=$(npu-smi info -l | awk '/NPU ID/ {n++} END {print n+0}')
test "$count" -eq 2
npu-smi info -l
source /usr/local/Ascend/ascend-toolkit/set_env.sh
source /usr/local/Ascend/nnal/atb/set_env.sh
export VLLM_API_KEY="$(cat api.key)" HF_HUB_OFFLINE=1
nohup vllm serve /models/Qwen/Qwen3.8-27B --served-model-name Qwen3.8-27B \
    --host 0.0.0.0 --port 8114 --tensor-parallel-size 2 --max-model-len 65536 \
    --gpu-memory-utilization 0.85 --max-num-seqs 2 --reasoning-parser qwen3 \
    --override-generation-config '{"repetition_penalty":1.08,"top_p":0.95}' \
    >vllm.log 2>&1 </dev/null &
echo "$!" >vllm.pid
MODEL

create "$cpu_workspace" --template swe-bench-pro-cpu --parameter "node=$node" \
    --parameter home_disk_size=40 --use-parameter-defaults --yes
printf '%s\n' "$key" | remote "$cpu_workspace" -- 'umask 077; mkdir /root/swe-launch; cat >/root/swe-launch/api.key'
unset key
remote "$cpu_workspace" -- 'cat >/root/swe-launch/run.sh' <<'BENCHMARK'
set -euo pipefail
umask 077
cd /root/swe-launch
export SWE_VLLM_API_KEY="$(cat api.key)"
model_api="http://$1:8114/v1"
model=$2
revision=$3
docker info --format 'DOCKER server={{.ServerVersion}} architecture={{.Architecture}} images={{.Images}}'
curl --fail --silent --show-error --location --retry 2 --max-time 60 \
    -H 'Accept: application/vnd.github.raw+json' \
    "https://api.github.com/repos/vLLM-HUST/vllm-hust-benchmark/contents/scripts/bootstrap_swe_bench_pro.py?ref=$revision" \
    -o bootstrap_swe_bench_pro.py
echo 'f4700673883af8447442c89193881efa314649cb949b2fdca00bf8ea88fecea9  bootstrap_swe_bench_pro.py' | sha256sum -c -
python3 - "$model_api" "$model" <<'PY'
import json, os, sys, time, urllib.request

base, model = sys.argv[1:]
headers = {"Authorization": "Bearer " + os.environ["SWE_VLLM_API_KEY"],
           "Content-Type": "application/json"}
for attempt in range(240):
    try:
        with urllib.request.urlopen(urllib.request.Request(base + "/models", headers=headers), timeout=5) as response:
            models = json.load(response)["data"]
        if any(item["id"] == model for item in models):
            break
    except OSError:
        pass
    time.sleep(5)
else:
    raise SystemExit("vLLM did not advertise the expected model")
body = {"model": model, "messages": [{"role": "user", "content": "Return one bash code block containing echo READY."}],
        "max_tokens": 128, "chat_template_kwargs": {"enable_thinking": False}}
request = urllib.request.Request(base + "/chat/completions", data=json.dumps(body).encode(), headers=headers)
with urllib.request.urlopen(request, timeout=90) as response:
    answer = json.load(response)["choices"][0]["message"]["content"]
if not answer or "READY" not in answer:
    raise SystemExit("vLLM inference probe did not return READY")
print("MODEL_INFERENCE_OK", model, flush=True)
PY
registry_flags=()
case "${SWE_BENCH_PRO_IMAGE_REGISTRY_INSECURE:-}" in
    1|true|TRUE) registry_flags=(--insecure-image-registry) ;;
esac
python3 bootstrap_swe_bench_pro.py --source-revision "$revision" \
    --work /root/swe-bench-run --model-api "$model_api" --model-name "openai/$model" \
    --api-key-env SWE_VLLM_API_KEY "${registry_flags[@]}"
cd /root/swe-bench-run
python3 - <<'PY'
import json
from pathlib import Path

settings = json.loads(Path("settings-private.json").read_text())
settings["agent"].update(wall_budget_seconds=3600, step_limit=150, temperature=0.7, max_tokens=3072)
Path("settings-validation-private.json").write_text(json.dumps(settings, indent=2) + "\n")
PY
client/bin/python -m vllm_hust_benchmark.swe_bench_pro run \
    --settings settings-validation-private.json --inputs inputs --output run
BENCHMARK
remote "$cpu_workspace" -- "bash /root/swe-launch/run.sh $model_address $model $revision" | tee "$output/benchmark.log"
remote "$cpu_workspace" -- 'cd /root/swe-bench-run/run && tar -czf - batch-report.json runner-provenance.json settings-private.json input-verification.json task-000' >"$output/agent.tar.gz"
remote "$model_workspace" -- 'cat /root/swe-model/vllm.log' >"$output/vllm.log"
python3 - "$output" <<'PY'
import hashlib, json, sys, tarfile
from pathlib import Path

output = Path(sys.argv[1])
with tarfile.open(output / "agent.tar.gz") as archive:
    report = json.load(archive.extractfile("batch-report.json"))
    task = report["tasks"][0]
    if report["submitted"] != 1 or task["status"] != "Submitted" or not task["agent_submitted"]:
        raise SystemExit("Agent did not submit. See agent.tar.gz and benchmark.log.")
    patch = archive.extractfile("task-000/patch-private.diff").read()
    if len(patch) != task["patch_bytes"] or hashlib.sha256(patch).hexdigest() != task["patch_sha256"]:
        raise SystemExit("Submitted patch differs from the official report")
    (output / "submitted.patch").write_bytes(patch)
    (output / "result.json").write_text(json.dumps(report, indent=2) + "\n")
print("Submitted", output / "submitted.patch")
PY
