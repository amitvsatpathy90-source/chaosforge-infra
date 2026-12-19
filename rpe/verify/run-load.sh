#!/usr/bin/env bash
# Runs one k6 load task in AWS and saves its result JSON for run-verify.sh.
# Usage: [RATE=20 DURATION=5m ACCOUNTS=200] rpe/verify/run-load.sh [out-dir]
# Needs: terraform apply with enable_loadgen=true, AWS credentials, AWS_REGION=us-east-1.
# Starts one billable Fargate task that sends signed webhooks to the public front door.
# Exit: 0 k6 passed and result saved, 1 k6 or retrieval failed, 2 could not start.
set -euo pipefail

OUT="$(mkdir -p "${1:-.}" && cd "${1:-.}" && pwd)"   # resolve before cd
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# out <name>: one terraform output
out() { terraform output -raw "$1"; }

RUN_ID="${RUN_ID:-load$(date +%s)}"
[[ "$RUN_ID" =~ ^[A-Za-z0-9]+$ ]] || { echo "bad RUN_ID"; exit 2; }
TARGET_URL="$(out ingest_webhook_url)" || { echo "ingest front door is off"; exit 2; }
[[ "$TARGET_URL" == https://* ]] || { echo "bad TARGET_URL"; exit 2; }
export RUN_ID TARGET_URL

# Pass only the variables that are set; k6 defaults cover the rest.
overrides="$(python3 - <<'PY'
import json, os
names = ("TARGET_URL", "RUN_ID", "RATE", "DURATION", "ACCOUNTS")
env = [{"name": n, "value": os.environ[n]} for n in names if os.environ.get(n)]
print(json.dumps({"containerOverrides": [{"name": "k6", "environment": env}]}))
PY
)"

CLUSTER="$(out loadgen_cluster_name)" || { echo "loadgen is off; set enable_loadgen=true and apply"; exit 2; }
task="$(aws ecs run-task --cluster "$CLUSTER" --task-definition rpe-loadgen --launch-type FARGATE \
  --network-configuration "$(out loadgen_network_configuration)" --overrides "$overrides" \
  --query 'tasks[0].taskArn' --output text)"
[[ "$task" == arn:* ]] || { echo "run-task started nothing"; exit 2; }
id="${task##*/}"
echo "started task=$id run=$RUN_ID"

deadline=$(( $(date +%s) + 1500 ))   # 25 min; DURATION must fit
while :; do
  status="$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task" \
    --query 'tasks[0].lastStatus' --output text)" || status="unknown"
  [[ "$status" == STOPPED ]] && break
  [ "$(date +%s)" -ge "$deadline" ] && { echo "FAIL timeout; stop task $id manually"; exit 1; }
  sleep 10
done

rc=0
code="$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task" \
  --query "tasks[0].containers[?name=='k6'].exitCode | [0]" --output text)" || code="unknown"
[[ "$code" == 0 ]] || { echo "FAIL k6 exit=$code (99 = thresholds crossed)"; rc=1; }

# k6 prints the result as one JSON line on stdout.
line=""
for _ in 1 2 3 4 5 6; do
  sleep 5   # CloudWatch ingestion delay
  line="$(aws logs get-log-events --log-group-name /rpe/loadgen --log-stream-name "k6/k6/$id" \
    --query 'events[].message' --output text | tr '\t' '\n' | grep -m1 '^{"runId"' || true)"
  [ -n "$line" ] && break
done
if [ -n "$line" ]; then
  printf '%s\n' "$line" > "$OUT/$RUN_ID.json"
  echo "saved $OUT/$RUN_ID.json"
  echo "next: rpe/verify/run-verify.sh $OUT/$RUN_ID.json"
else
  echo "FAIL no result line in /rpe/loadgen"; rc=1
fi
exit $rc
