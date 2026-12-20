#!/usr/bin/env bash
# Runs the in-VPC verification task for one k6 result file.
# Usage: rpe/verify/run-verify.sh <k6-result.json>   (after terraform apply)
# Needs: terraform init in rpe/, AWS credentials, AWS_REGION=us-east-1.
# Starts one billable Fargate task. Changes no application data.
# Exit: 0 pass, 1 check failed, 2 could not start.
set -euo pipefail

RESULT="$(cd "$(dirname "${1:?usage: run-verify.sh <k6-result.json>}")" && pwd)/$(basename "$1")"
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# field <name>: one value from the k6 result file
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$RESULT" "$1"; }
# out <name>: one terraform output
out() { terraform output -raw "$1"; }

RUN_ID="$(field runId)"; ACCOUNTS="$(field accounts)"; ACCEPTED="$(field acceptedUnique)"
num='^[1-9][0-9]*$'   # regex only; no arithmetic on file input
[[ "$RUN_ID" =~ ^[A-Za-z0-9]+$ && "$ACCOUNTS" =~ $num && "$ACCEPTED" =~ $num ]] || { echo "bad result file"; exit 2; }

rc=0
if [[ "$(field droppedIterations)" == 0 && "$(field failedRate)" == 0 ]]; then echo "PASS K1 k6 clean"
else echo "FAIL K1 k6 failures or dropped iterations"; rc=1; fi

overrides="$(python3 - "$RUN_ID" "$ACCOUNTS" "$ACCEPTED" <<'PY'
import json, sys
env = [{"name": n, "value": v} for n, v in zip(("RUN_ID", "ACCOUNTS", "ACCEPTED"), sys.argv[1:])]
print(json.dumps({"containerOverrides": [{"name": c, "environment": env} for c in ("redis", "postgres", "redpanda")]}))
PY
)"

CLUSTER="$(out verify_cluster_name)"
task="$(aws ecs run-task --cluster "$CLUSTER" --task-definition rpe-verify --launch-type FARGATE \
  --network-configuration "$(out verify_network_configuration)" --overrides "$overrides" \
  --query 'tasks[0].taskArn' --output text)"
[[ "$task" == arn:* ]] || { echo "run-task started nothing"; exit 2; }

aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$task" || { echo "wait failed"; rc=1; }
id="${task##*/}"

# check_exit <container>: fails unless it ran and exited 0
check_exit() {
  local code
  code="$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task" \
    --query "tasks[0].containers[?name=='$1'].exitCode | [0]" --output text)" || code="unknown"
  [[ "$code" == 0 ]] || { echo "FAIL $1 exit=$code"; rc=1; }
}
for c in redis redpanda postgres; do check_exit "$c"; done

sleep 10   # CloudWatch ingestion delay
aws logs tail /rpe/verify --since 15m --format short \
  --log-stream-names "redis/redis/$id" "redpanda/redpanda/$id" "postgres/postgres/$id" \
  || echo "log tail failed; see /rpe/verify"

echo "== RESULT: $([[ $rc == 0 ]] && echo PASS || echo FAIL) run=$RUN_ID task=$id"
exit $rc
