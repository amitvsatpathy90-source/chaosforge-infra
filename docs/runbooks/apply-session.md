# Runbook — apply a session and prove the stack boots

**Status: live session executed and verified. The k6 load task ran on AWS (rpe-only window):
pipeline processed 5999 of 5999, but the k6 gate failed on both runs. Causes are under "Load session results".**
(single-operator AWS lab account, us-east-1, cluster `chaosforge-platform`). This is now a repeatable session runbook,
not a plan awaiting its first execution. Sharp edges called out inline (`nfsvers`, AL2023 package presence, EFS
ownership uids) were the ones that mattered on the first real run — kept here as the checklist for every
session after.

This runbook exists because the finding that produced ADR-0404 came from reading code, and reading
code is exactly what cannot prove a stack boots. The proof is here, at apply time.

Apply order is a hard invariant: **bootstrap → registry → foundation → rpe → chaosforge** (ADR-0401,
ADR-0408). Destroy is always a human action (cost-model.md rule 4).

**Working directory:** every phase starts from the infra repo root. Set it once per shell:
`export INFRA=$(pwd)` (run inside `chaosforge-infra/`). Sibling app repos are `$INFRA/../chaosforge`
and `$INFRA/../revenue-protection-engine`. Phase 0 and `run-load.sh` run from `$INFRA`.

**Scope:** foundation, rpe and the ingest front door are a supported window on their own. Skip chaosforge and
Phase 4 when only the load session is needed.

---

## Phase 0 — Pre-flight (cheap checks that pre-empt the known crashloops)

Each is the concrete verification for a finding the arch-audit left GATED. ~1 minute each; each
saves a failed session.

**0a. Verify the 5 EFS POSIX uids** — wrong uid = `Permission denied` on the data dir → crashloop,
with no Terraform-time error (`rpe/data-layer.tf`, `chaosforge/data-layer.tf` both flag these as
unverified placeholders):

```bash
docker run --rm --entrypoint id postgres:16.3                 # rpe claims 999
docker run --rm --entrypoint id redis:7.2.5                   # rpe claims 999
docker run --rm --entrypoint id redpandadata/redpanda:v24.1.11 # rpe claims 101
docker run --rm --entrypoint id postgres:16.4-alpine          # chaosforge claims 999
docker run --rm --entrypoint id redpandadata/redpanda:v24.2.7  # chaosforge claims 101
```

Any mismatch → override that key via `-var 'efs_posix_ids={...}'` at apply. (chaosforge's *app*
tier is immune: it forces `user=1000:1000`; only the data tier trusts the image default.)

**0b. Confirm chaosforge's health-path auth** — RPE's `/actuator/health/readiness` is verified
`permitAll`; chaosforge's was not. If it isn't, the ALB target health check (ALB mode) fails:

```bash
grep -rn "permitAll\|/actuator/health" \
  ../chaosforge/edge-gateway/src/main/java/io/chaosforge/gateway/config/SecurityConfig.java
```

**0c. Confirm the mTLS SANs** (deviation #11, unverifiable from infra) — each service cert needs
`<svc>.chaosforge.internal` in its SAN list or mTLS hostname verification fails against Cloud Map
DNS. `generate-certs.sh` already emits these; confirm before trusting a pre-existing cert set:

```bash
grep -n "chaosforge.internal" ../chaosforge/docker/mtls/generate-certs.sh
```

---

## Phase 1 — State backend, registry, foundation

```bash
# bootstrap — only if the state bucket does not exist yet
cd "$INFRA/bootstrap" && terraform init && terraform apply
# → note state_bucket_name; put bucket + region in each root's backend.hcl

# registry — owns every ECR repo; apply before the roots that read them
cd ../registry
cp backend.hcl.example backend.hcl            # fill in bucket + region
terraform init -backend-config=backend.hcl
terraform apply

# foundation — apply with an ADMIN identity, NOT the CI deploy role.
# (Module 1 audit HIGH: the deploy role cannot create its own permissions-boundary policy or the
#  OIDC provider — a real, unfixed gap. Admin sidesteps it for the session.)
cd ../foundation
terraform init -backend-config=backend.hcl
terraform apply \
  -var 'budget_alert_email=<you@example.com>' \
  -var 'github_repositories=["<org>/chaosforge","<org>/revenue-protection-engine"]'
# desired counts stay 0 — creates infra, no compute spend.
```

---

## Phase 2 — Build + push the foundation-owned images

```bash
cd "$INFRA"
ACCOUNT=<your-account-id>

# JWKS stub (ADR-0404). Keys first, then merge + push.
../revenue-protection-engine/deploy/oauth/generate-jwks.sh   # rpe-lab-1 keypair
../chaosforge/docker/jwks/generate-jwks.sh                    # chaosforge-lab-1 keypair
jwks-stub/build-push.sh $ACCOUNT              # merges PUBLIC sets; refuses a private component

observability/build-push.sh $ACCOUNT          # prometheus + grafana derived images
```

---

## Phase 3 — rpe, then chaosforge

Choose the mTLS keystore/truststore passwords (KS/TS) now. Phase 4 step 0 generates the certs with
these same values.

```bash
BUCKET=<state-bucket-name>

# rpe FIRST — chaosforge consumes its detection SG id.
cd "$INFRA/rpe"
terraform init -backend-config=backend.hcl
terraform apply -var "state_bucket_name=$BUCKET" -var 'image_tag=<12-char-sha>'
# → grab detection_security_group_id from the output.

# push rpe images: mirrors (README "One-time image pushes") + the 4 app images (rpe CI on main,
# or built+pushed manually to the IMMUTABLE repos at that SHA).

# chaosforge — needs rpe's SG id + the chosen mTLS passwords (certs are generated with them in Phase 4).
cd "$INFRA/chaosforge"
terraform init -backend-config=backend.hcl
terraform apply \
  -var "state_bucket_name=$BUCKET" \
  -var "rpe_detection_security_group_id=<from rpe output>" \
  -var 'image_tag=<12-char-sha>' \
  -var 'gateway_ingress_cidr=<your-ip>/32' \
  -var 'mtls_keystore_password=<KS>' -var 'mtls_truststore_password=<TS>'
# push chaosforge images: derived postgres (bakes init-databases.sql) + mirrors + 3 app images.
```

Images must exist in ECR before the desired-count bump (Phase 5), not before apply — the task defs
reference tags, but nothing pulls them until a task launches.

---

## Phase 4 — mTLS material onto EFS

EFS is VPC-only, and **ECS Exec is unavailable in this stack** — it needs an `ssmmessages` VPC
endpoint, and foundation provisions only `ecr.api`/`ecr.dkr`/`logs`/`ssm`. So population happens
from a throwaway EC2 mount helper inside the VPC.

### What goes where (disjoint sets — the CA signing key never leaves your host)

`generate-certs.sh` writes to `chaosforge/docker/mtls/certs/` in the app repo.

| EFS (access-point path, forced uid)            | Files                                                                                                         | Consumed by                      |
|------------------------------------------------|---------------------------------------------------------------------------------------------------------------|----------------------------------|
| `chaosforge-mtls-material` (`/mtls`, uid 1001) | `edge-gateway-keystore.p12`, `control-plane-keystore.p12`, `execution-service-keystore.p12`, `truststore.p12` | gateway/CP/exec at `/mnt/mtls/…` |
| `observability-mtls` (`/obs-mtls`, uid 65534)  | `prometheus-cert.pem`, `prometheus-key.pem`, `ca-cert.pem`                                                    | prometheus at `/mnt/mtls/…`      |

**Never upload** `ca-key.pem` (CA private key — "never leaves this host") or the per-service
`*-key.pem` (already sealed in the `.p12`).

### Why no EFS rule change is needed

Attach to the helper the two SGs already permitted to mount each volume — `control_plane` SG (`chaosforge-mtls` ingress)
and `prometheus` SG (`observability-mtls` ingress) — plus one throwaway
SSH SG scoped to your IP. Direct NFS mount (not via the access point) needs no instance profile and
avoids the R2 task-role boundary, which blocks the `s3:GetObject` a Fargate-based helper would need.

### Steps

```bash
REGION=us-east-1

# 0. Generate certs locally with the SAME passwords passed to chaosforge in Phase 3
cd "$INFRA/../chaosforge"                     # app repo, not the infra chaosforge/ root
MTLS_KEYSTORE_PASSWORD=<KS> MTLS_TRUSTSTORE_PASSWORD=<TS> ./docker/mtls/generate-certs.sh

# 1. Resolve ids
CF_FS=$(aws efs describe-file-systems --region $REGION \
  --query "FileSystems[?Tags[?Key=='Name'&&Value=='chaosforge-mtls-material']].FileSystemId" --output text)
OBS_FS=$(aws efs describe-file-systems --region $REGION \
  --query "FileSystems[?Tags[?Key=='Name'&&Value=='observability-mtls']].FileSystemId" --output text)
VPC=$(cd $INFRA/foundation && terraform output -raw vpc_id)
SUBNET=$(cd $INFRA/foundation && terraform output -json public_subnet_ids | jq -r '.[0]')
PROM_SG=$(cd $INFRA/foundation && terraform output -raw prometheus_security_group_id)
CP_SG=$(cd $INFRA/chaosforge && terraform output -raw control_plane_security_group_id)
AMI=$(aws ssm get-parameter --region $REGION \
  --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 --query Parameter.Value --output text)

# 2. Throwaway SSH SG + t3.micro in the public subnet with 3 SGs
SSH_SG=$(aws ec2 create-security-group --vpc-id $VPC --group-name mtls-helper --description tmp --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id $SSH_SG --protocol tcp --port 22 --cidr <your-ip>/32
EC2=$(aws ec2 run-instances --image-id $AMI --instance-type t3.micro --key-name <your-keypair> \
  --subnet-id $SUBNET --security-group-ids $CP_SG $PROM_SG $SSH_SG --associate-public-ip-address \
  --query 'Instances[0].InstanceId' --output text)
IP=$(aws ec2 describe-instances --instance-ids $EC2 --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)

# 3. Copy the two disjoint sets up (never ca-key.pem)
cd docker/mtls/certs
scp edge-gateway-keystore.p12 control-plane-keystore.p12 execution-service-keystore.p12 truststore.p12 ec2-user@$IP:/tmp/
scp prometheus-cert.pem prometheus-key.pem ca-cert.pem ec2-user@$IP:/tmp/

# 4. Mount each fs ROOT, place files under the access-point path, stamp ownership
ssh ec2-user@$IP <<EOF
  sudo mkdir -p /mnt/cf /mnt/obs
  sudo mount -t nfs4 -o nfsvers=4.1 $CF_FS.efs.$REGION.amazonaws.com:/  /mnt/cf
  sudo mount -t nfs4 -o nfsvers=4.1 $OBS_FS.efs.$REGION.amazonaws.com:/ /mnt/obs
  sudo mkdir -p /mnt/cf/mtls /mnt/obs/obs-mtls
  sudo cp /tmp/*-keystore.p12 /tmp/truststore.p12 /mnt/cf/mtls/
  sudo cp /tmp/prometheus-*.pem /tmp/ca-cert.pem   /mnt/obs/obs-mtls/
  sudo chown -R 1001:1001  /mnt/cf/mtls
  sudo chown -R 65534:65534 /mnt/obs/obs-mtls
  sudo chmod 0555 /mnt/cf/mtls /mnt/obs/obs-mtls
  ls -ln /mnt/cf/mtls /mnt/obs/obs-mtls    # VERIFY: 4 files @1001, 3 files @65534
  sudo umount /mnt/cf /mnt/obs
  rm -f /tmp/*.p12 /tmp/*.pem
EOF

# 5. Tear down the helper (zero residue)
aws ec2 terminate-instances --instance-ids $EC2
aws ec2 delete-security-group --group-id $SSH_SG   # after the instance is fully terminated
```

### Sharp edges

1. **Ownership must be uid 1001 / 65534.** Files land on the fs root (not via the access point), so
   ownership isn't auto-stamped — hence the explicit `chown`. `ls -ln` is the checkpoint. Wrong uid
   surfaces later as `keystore … cannot be opened` (app) or a prometheus cert-read error.
2. **Passwords must match Phase 3.** `generate-certs.sh` bakes `MTLS_*_PASSWORD` into the `.p12`;
   they must be byte-identical to the `-var mtls_*_password` values or the keystore silently won't
   open (`chaosforge/secrets.tf` warns of this).
3. **Repeat-session checks:** `nfsvers=4.1` and AL2023 `nfs-utils` were confirmed during the first live run.
   Recheck if the helper AMI or mount procedure changes.

### Alternative (no EC2)

Add a temporary `ssmmessages` interface endpoint (attach to the `vpc_endpoints` SG), run a
throwaway Fargate task with `enableExecuteCommand`, the `chaosforge-app-task` role (already holds
`ClientMount/ClientWrite`), and the `control_plane` SG, mounting the access point at `/mnt/mtls`.
`aws ecs execute-command` in and `base64 -d` each small file — the access point auto-stamps uid
1000, so no chown. More moving parts; reach for it only if EC2 access is inconvenient.

---

## Phase 5 — Bring the session up

```bash
# Raise desired counts and re-apply. jwks_stub_desired_count=1 is what makes tokens VALIDATE
# (ADR-0404) — at 0 the app tiers still boot and 401 (fail-closed), not crashloop.
cd "$INFRA/foundation" && terraform apply -var 'jwks_stub_desired_count=1' -var 'observability_desired_count=1' <foundation vars…>
cd ../rpe        && terraform apply -var 'desired_count=1' <rpe vars…>
cd ../chaosforge && terraform apply -var 'desired_count=1' <chaosforge vars…>
```

---

## Phase 5b — Ingest front door (optional, ADR-0407)

Needs the `rpe/ingest` image and the postgres mirror in ECR.

```bash
cd "$INFRA/rpe" && terraform apply -var 'desired_count=1' -var 'enable_ingest=true' <rpe vars…>
terraform output -raw ingest_webhook_url
aws ssm get-parameter --region us-east-1 --name /rpe/razorpay-webhook-secret \
  --with-decryption --query Parameter.Value --output text
```

In the Razorpay dashboard (test mode), create a webhook with that URL and secret, event `payment.captured`.
Set `notes.accountId` on test payments; unmappable events are stored `REJECTED` and not published.

Keep `enable_ingest=true` on every later apply in this session. Dropping it destroys the front door, and a
rebuilt API gets a new URL that must be re-registered. Run the README ingest smoke test next.

Check each delivery's status with `aws logs tail /apigw/rpe-ingest --since 15m`.
Export needed lines before destroy; the log group is removed with the front door.

---

## Phase 6 — Watch it settle (where ADR-0404's fix is proven)

```bash
aws logs tail /platform/jwks-stub --follow --since 5m
for s in ingest detection relay alert triage; do aws logs tail /rpe/$s --since 5m & done
for s in edge-gateway control-plane execution-service; do aws logs tail /chaosforge/$s --since 5m & done
```

**Confirms the crashloop is gone:**

- **Absent:** `IllegalArgumentException` / `jwkSetUri cannot be empty` / any `hasText` failure at
  startup. Its presence means the SSM value didn't take.
- **Present:** Spring context refresh completes; `/actuator/health/readiness` returns UP.
- **Token validation working** = a Prometheus scrape of `/actuator/prometheus` returns 200 (needs
  the real scrape token baked, deviation #18) rather than 401.

| Log signature                                                   | Cause                                    | Phase-0 check               |
|-----------------------------------------------------------------|------------------------------------------|-----------------------------|
| `Permission denied` / `could not access directory ".../pgdata"` | wrong `efs_posix_ids` uid                | 0a                          |
| `IllegalArgumentException: jwkSetUri cannot be empty`           | SSM value still `" "` (fix didn't apply) | — (must be absent)          |
| repeated 401 on inter-service calls                             | stub down, or issuer/aud mismatch        | `jwks_stub_desired_count=1` |
| `keystore ... cannot be opened`                                 | mTLS password mismatch, or wrong EFS uid | Phase 4 sharp edges         |
| mTLS `No subject alternative DNS name matching …`               | cert SANs missing                        | 0c                          |
| ALB target unhealthy (ALB mode only)                            | `/actuator/health` not `permitAll`       | 0b                          |

---

## Phase 6b — Verify a k6 run (optional)

Checks one k6 run from inside the VPC. You approve each step.

**Prerequisites:** Phase 6 is clean (stack proven healthy) and Phase 5b is applied. Every plan and apply
below must carry `enable_ingest=true` plus the session's other variables, or the front door is destroyed.
Run all commands from `$INFRA`.

| Step  | You do                                                                              | Continue only if              |
|-------|-------------------------------------------------------------------------------------|-------------------------------|
| Plan  | `terraform plan` in `rpe/` with the session's variables, incl. `enable_ingest=true` | Changes match what you expect |
| Apply | `terraform apply` with the same variables                                           | Apply succeeds                |
| Run   | Command below, after k6 has written its result file                                 | `RESULT: PASS`                |
| Keep  | Save the output and result file                                                     | Saved before teardown         |

### Pin the load generator

Repeat whenever the k6 image or `webhook-load.js` changes. Replace every `<placeholder>`.

```bash
# 1. Image: use the top-level Digest of the multi-arch index (MediaType must be an index)
docker buildx imagetools inspect grafana/k6:<x.y.z> | head -8
docker run --rm --platform linux/amd64 grafana/k6@sha256:<digest> version   # must print <x.y.z>

# 2. Script: full 40-character SHA of a commit that is already pushed
git -C "$INFRA/../revenue-protection-engine" rev-parse <commit>
curl -sfI https://raw.githubusercontent.com/<org>/revenue-protection-engine/<sha>/k6/webhook-load.js | head -1   # expect 200
```

Set both in the untracked `rpe/terraform.tfvars`:
`loadgen_image = "grafana/k6:<x.y.z>@sha256:<digest>"` and `loadgen_script_url` to the URL above.

Rehearse the exact pinned values locally before any AWS run, against a local ingest (`host.docker.internal` reaches it
from Docker on macOS):

```bash
docker run --rm --platform linux/amd64 \
  -e TARGET_URL=http://host.docker.internal:8084/webhooks/razorpay \
  -e WEBHOOK_SECRET=<local-secret> -e RUN_ID=rehearsal1 -e RATE=2 -e DURATION=20s \
  grafana/k6:<x.y.z>@sha256:<digest> run <loadgen_script_url> > /tmp/k6.out 2> /tmp/k6.err
echo "k6 exit=$?"; grep -m1 '^{"runId"' /tmp/k6.out; grep -i 'could not\|error\|crossed' /tmp/k6.err | head
```

Pass: exit 0 and one `{"runId"` line. The `could not open 'k6/results/...'` error is expected and harmless (the
container has no results directory). Exit 99 means thresholds crossed: a wrong secret, or a cold first run; rerun once
before investigating.

### Generate the load from AWS

`loadgen_image` (digest-pinned) and `loadgen_script_url` (commit-pinned) stay in tfvars. Keep
`enable_loadgen = false` there and pass it on the command line, so the load task exists only for the session:

```bash
cd "$INFRA/rpe"
terraform plan  -var desired_count=1 -var enable_loadgen=true
terraform apply -var desired_count=1 -var enable_loadgen=true
terraform output loadgen_cluster_name   # must print; run-load.sh fails without it
```

Expect `6 to add, 0 to change, 0 to destroy` (security group, three egress rules, log group, task
definition). Stop on any service change. `desired_count` defaults to 0, so omitting it scales every rpe service down.

```bash
cd "$INFRA"
export AWS_REGION=us-east-1
# one directory per run; load.log and verify.log are the evidence
RUN=<runId>; mkdir -p evidence/$RUN
# start the k6 task and save its result file
RUN_ID=$RUN RATE=<rate> DURATION=<duration> rpe/verify/run-load.sh evidence/$RUN | tee evidence/$RUN/load.log
# in-VPC checks against this run's counts
rpe/verify/run-verify.sh evidence/$RUN/$RUN.json | tee evidence/$RUN/verify.log
```

Runs longer than about 20 minutes need a longer timeout in `run-load.sh`.

The k6 task is started by `run-task`, so Terraform does not manage or stop it. Phase 7 checks for leftovers.

### Verify the result

To verify a saved result file from any k6 run:

```bash
export AWS_REGION=us-east-1
rpe/verify/run-verify.sh <path-to-result>.json
```

### Reading a failure

| Output                     | Meaning                                  | Look at                               |
|----------------------------|------------------------------------------|---------------------------------------|
| `K1`                       | k6 had failures or dropped iterations    | Result file, `/apigw/rpe-ingest` logs |
| `V1`, `V2`                 | Inbox rows missing, extra or unpublished | `/rpe/ingest` logs                    |
| `V3`                       | Detection did not count every event      | `/rpe/detection` logs                 |
| `V4`                       | A consumer group did not drain           | Logs of the named service             |
| `DLT`                      | Records present or topic unreadable      | Topic contents, including older runs  |
| `V5`, `V6`                 | The run raised alerts                    | `/rpe/detection`, `/rpe/alert` logs   |
| `exit=None`                | Container never started                  | ECS task stopped reason               |
| `run-task started nothing` | No task was created                      | Network settings, capacity            |

V4 groups share one deadline, so later groups get little time after an earlier timeout.

### Prove it can fail

Before trusting a pass, stop detection, run k6, then verify. Use the bare service name (`rpe-detection`),
not an ARN.

```bash
DET=rpe-detection
aws ecs update-service --cluster chaosforge-platform --service "$DET" --desired-count 0
aws ecs wait services-stable --cluster chaosforge-platform --services "$DET"
RUN=neg1; mkdir -p evidence/$RUN
RUN_ID=$RUN RATE=5 DURATION=60s rpe/verify/run-load.sh evidence/$RUN | tee evidence/$RUN/load.log
rpe/verify/run-verify.sh evidence/$RUN/$RUN.json | tee evidence/$RUN/verify.log
# restore before any terraform command; terraform state still says 1
aws ecs update-service --cluster chaosforge-platform --service "$DET" --desired-count 1
aws ecs wait services-stable --cluster chaosforge-platform --services "$DET"
```

Expect `V3` to fail (0 of N processed). `V4` can still pass with detection down (it did in the first AWS run),
so `V3` is the check that proves the failure.
Draining the backlog counts this run's events; use a new run for the baseline.

### Save the evidence before teardown

These log groups are deleted with the stack. Save them under `evidence/`, which is git-ignored; 
keep a copy outside the laptop:

```bash
for g in rpe/loadgen rpe/verify rpe/ingest apigw/rpe-ingest; do
  aws logs tail /$g --since 8h --format short > "evidence/${g//\//-}.log"
done
```

### Load session results

First rpe-only window on AWS (2026-12-19), digest-pinned k6 2.3.0, 1 vCPU / 2 GB load task.

| Run         | Load                       | Pipeline                           | k6 gate (K1)                        |
|-------------|----------------------------|------------------------------------|-------------------------------------|
| `neg1`      | 5/s for 60s, detection off | `V3` failed as expected (0 of 300) | n/a                                 |
| `baseline1` | 5/s for 2m                 | 601 events against 600 accepted    | Failed: 1 of 631 requests timed out |
| `measured1` | 20/s for 5m                | 5999 of 5999 processed, V1-V6 pass | Failed: 2 dropped iterations        |

Observed, causes not fixed yet:

- `baseline1`: the first request after about 13 minutes idle exceeded the 5 s k6 timeout (logged 5 s after
  start). The server count was one higher than k6's, so the request was probably ingested anyway.
- `measured1`: a stall of about 1 s at one moment (gateway latency 1010 to 1160 ms, backend status 200) while
  ingest CPU stayed at 41 to 59 percent. Two iterations were dropped. Cause unknown.
- The `DLT` check printed `<unreadable>` for all three topics in every run. Cause unconfirmed.

### Not yet verified on AWS

Confirmed on this window: the load task applies; the `tag@digest` image pulls; the script fetch, secret injection
and result retrieval work; the verify task reaches Postgres, Redis and Redpanda; `rpk group describe` works from
the task.

Still open:

- The `DLT` check (see above).
- Whether 1 vCPU and 2 GB hold 20 req/s with zero dropped iterations.
- Whether the verify timeouts suit a slower drain.

---

## Phase 7 — Teardown (the cost contract)

```bash
# reverse order; destroy is always a human action (never automated — cost-model.md rule 4)
# Fixed order: rpe, then list-tasks check, then foundation. Skip chaosforge if it was not applied.
cd "$INFRA/chaosforge" && terraform destroy <vars…>
cd ../rpe              && terraform destroy <vars…>

# Clear non-Terraform tasks (k6, stray rpe-ingest) BEFORE destroying foundation.
# They block cluster deletion; the cluster must still exist.

# 1. List running tasks; expect empty
aws ecs list-tasks --region us-east-1 --cluster chaosforge-platform

# 2. Identify owner: group "service:..." = service task, "family:..." = run-task
aws ecs describe-tasks --region us-east-1 --cluster chaosforge-platform \
  --tasks <task-arn> \
  --query 'tasks[].[taskArn,group,startedBy,lastStatus]' --output table

# 3. Stop standalone run-task orphans only
aws ecs stop-task --region us-east-1 --cluster chaosforge-platform \
  --task <task-arn>

cd ../foundation && terraform destroy <vars…>
# never destroy registry/ or bootstrap/: images and state persist
# EFS is wiped, no data is durable
```

After foundation is destroyed, the same `list-tasks` returns `ClusterNotFound`, which also counts as clean.
One `rpe-ingest` task once survived a teardown; root cause unknown.

---

## Confirmed on the live run

- **Phase 3 app-image push** — confirmed; all 10 rpe + foundation services reached steady state.
- **Phase 4 EFS population** — `nfsvers=4.1` and AL2023 `nfs-utils` presence confirmed on the live
  run. Ownership uid for `chaosforge-mtls-material` was found wrong (1000) and corrected to 1001
  to match the access point's real `owner_uid` — reflected in this doc's Phase 4 table above.
- **Task sizing** — CPU/memory values in `{rpe,chaosforge}/ecs-task-definitions.tf` are still not
  load-verified against real traffic. Record per-service CloudWatch utilization during Phase 6 and
  compare against the task-def comments — that recording is what closes this gap.

## Revision history

| Rev | Date       | Change                                                                                                                                                         |
|-----|------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------|
| 1.0 | 2026-08-16 | Initial — derived from code + README; no apply executed (`v1.0.0-lab` commit date).                                                                            |
| 1.1 | 2026-08-30 | Status banner updated from "derived, not run" to first live apply.                                                                                             |
| 1.2 | 2026-09-20 | Added "Confirmed on the live run"; `chaosforge-mtls-material` uid 1000 → 1001 (table, chown); machine paths → relative.                                        |
| 1.3 | 2026-11-10 | Status wording; added repeat-session checks; table/line reflow.                                                                                                |
| 1.4 | 2026-11-10 | Sharp edge #1 corrected to uid 1001 / 65534 (missed in 1.2); revision history added.                                                                           |
| 1.5 | 2026-12-12 | Added `registry` apply (ADR-0408), ingest Phase 5b, ingest logs, post-destroy task check.                                                                      |
| 1.6 | 2026-12-15 | Added in-VPC k6 run verification; not yet run on AWS.                                                                                                          |
| 1.7 | 2026-12-16 | Working-directory convention (`$INFRA`); k6 moved to Phase 6b with prerequisites; KS/TS chosen in Phase 3; teardown task check moved before foundation destroy |
| 1.8 | 2026-12-18 | Pin-the-load-generator steps (digest, script SHA, local rehearsal); stray-task cause check in teardown.                                                        |
| 1.9 | 2026-12-19 | First load window on AWS: load-task apply, negative test, evidence layout and log saving, results and open observations; teardown order warning; shell notes.  |
