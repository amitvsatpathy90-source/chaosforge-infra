# Changelog — chaosforge-infra

Release history (newest first), then the module-by-module build history. Neither is current state:
for what the stack does and its live constraints, read the [`README.md`](README.md); for what each
root actually declares, read the `.tf` files. Tags are `vX.Y.Z-lab`: lab only, no production claims.

## Releases

### v1.10.0-lab — 2026-12-20

#### Added

- Apply-session runbook rev 1.9: load-task apply, negative test, evidence layout and log saving, load session
results and open observations, teardown order warning, shell notes.
- `enable_ingest` and the digest-pinned `loadgen_image` in `rpe/terraform.tfvars.example`.

#### Changed

- The k6 load task ran on AWS for the first time (rpe-only window): pipeline processed 5999 of 5999 events, the k6
gate failed on both load runs (causes recorded in the runbook).
- Load task sets `WRITE_RESULT_FILE=false`, so the result is logged to stdout only. It needs the script from the RPE
commit that adds the flag; older pins ignore it.

### v1.9.0-lab — 2026-12-16

#### Added

- One-off k6 load task (`rpe/loadgen.tf`, `rpe/verify/run-load.sh`), off by default (`enable_loadgen`); not yet run on
  AWS.

#### Changed

- Apply-session runbook rev 1.7: `$INFRA` working directory, k6 moved to Phase 6b with prerequisites, mTLS passwords
  chosen before the rpe/chaosforge apply, task check moved before foundation destroy.

### v1.8.0-lab — 2026-12-15

#### Added

- API Gateway access logging for the ingest front door (`/apigw/rpe-ingest`), no source IP or payload.
  Not yet applied on AWS from Terraform.
- One-off in-VPC verification task for k6 runs (`rpe/verify.tf`, `rpe/verify/`); not yet run on AWS.

### v1.7.0-lab — 2026-12-12

#### Changed

- A new `registry/` root owns all 17 ECR repositories and lifecycle policies; `foundation`, `rpe` and `chaosforge`
  read them through data sources. Apply order is now `bootstrap`, `registry`, `foundation`, `rpe`, `chaosforge`.
  Session destroys no longer touch repositories or images.

#### Documentation

- ADR-0408 (PROPOSED): ECR repositories in a separate `registry/` root.
- Registry apply step, ingest front-door phase, post-destroy task check and ingest smoke test.

#### Verification

- AWS (2026-12-13 13:34 UTC): Razorpay test webhook returned 200; ingest published 1 row to Kafka.
- Correlated by timestamp only. Detection consumption not verified.

### v1.6.0-lab — 2026-12-11

#### Changed

- Ingest front door (`rpe/ingest-front-door.tf`) now uses an API Gateway HTTP API and a VPC link in front of the
  internal ALB. The CloudFront VPC origin and distribution are removed. Still off by default behind `enable_ingest`.
- The ALB security group admits only the VPC link security group on port 80 (was the CloudFront prefix list).
- `ingest_webhook_url` is now the `execute-api` endpoint.

#### Documentation

- ADR-0407 (PROPOSED): API Gateway HTTP API, VPC link, internal ALB. Supersedes ADR-0406, whose CloudFront
  distribution could not be created because the account is not verified for CloudFront.

#### Verification

- On AWS: unsigned POST returns 401, other routes 404; a signed test event and its resend both returned 200.

#### Known limitations

- Not verified: Razorpay accepting an `execute-api` URL, real Razorpay events, delivery to `payment.events`.
- One `rpe-ingest` task stayed running after teardown and was stopped by hand; root cause unknown.
- No WAF, no source-IP filtering and no throttling beyond account defaults; the HMAC signature is the only control.
- The API ID, and so the webhook URL, changes if the API is destroyed; the Razorpay webhook must be re-registered.

### v1.5.0-lab — 2026-12-11

#### Added

- Conftest guard for EC2 security-group descriptions, checking the documented AWS character set and 255-character limit
  across all four Terraform roots.
- Eight regression tests covering invalid characters, permitted characters, empty values, length boundaries, non-ASCII
  characters, newlines and omitted descriptions.

#### Fixed

- Ingest ALB security-group description (`rpe/ingest-front-door.tf`) contained an apostrophe, which EC2 rejects.
  Reworded; v1.4.0-lab shipped with the invalid text.

### v1.4.0-lab — 2026-12-08

#### Added

- Ingest front door (`rpe/ingest-front-door.tf`), off by default behind `enable_ingest`: internal ALB in private
  subnets (use1-az3 excluded), CloudFront VPC origin, and a CloudFront distribution on the default
  `*.cloudfront.net` domain (https-only, caching disabled, all viewer headers except Host forwarded).
- ALB forwards only `POST /webhooks/razorpay` to ingest; any other request gets a 404 from the ALB. Health check
  uses the management port (9084).
- `ingest_webhook_url` output; ingest ECS service attaches to the target group when `enable_ingest` is on.

#### Changed

- Ingest ECS service deploys stop-then-start (0/100) so the role bootstrap never runs twice at once.

#### Documentation

- ADR-0406 (PROPOSED): CloudFront default domain, VPC origin, internal ALB.

#### Known limitations

- The CloudFront-to-ALB hop is plain HTTP over the private VPC-origin path.
- The `*.cloudfront.net` name changes if the distribution is destroyed; the Razorpay webhook must be re-registered.
- Not verified: Razorpay accepting a `*.cloudfront.net` URL; `terraform validate`/`plan`/`apply`.
- No WAF and no source-IP filtering; the HMAC signature is the only control on the webhook.

### v1.3.0-lab — 2026-12-08

#### Added

- `rpe-ingest` ECS task definition and service (`rpe/ingest-service.tf`), 256 CPU / 512 MB, no ingress yet. An
  `ingest-bootstrap` init container creates or rotates `ingest_role` as `rpe` before the app starts (`dependsOn`
  `SUCCESS`); the SQL is copied verbatim from the RPE repo (`rpe/sql/ingest-role.sql`, source commit
  in its header).
- `rpe-ingest` security group with Postgres, Redpanda, JWKS stub, DNS, ECR and S3 egress, Postgres and Redpanda
  ingress rules, and a Prometheus scrape rule on the management port (9084).
- `/rpe/razorpay-webhook-secret` SSM SecureString (`random_password`), readable by the `rpe-app-execution` role.
- `ingest.rpe.internal` service discovery entry and an `rpe-ingest` Prometheus scrape job.
- `ingest_security_group_id` output for the front-door slice.

#### Documentation

- ADR-0405 v1.1.0 (PROPOSED): the bootstrap mechanism is an init container.

#### Known limitations

- No ingress: the internal ALB and CloudFront VPC origin are not built yet, so the webhook is unreachable.
- Redpanda on ECS has no SASL, so ingest connects to Kafka without a credential.
- The Prometheus image must be rebuilt for the new scrape job to take effect.
- The bootstrap is not race-safe; keep `desired_count` at 1 for ingest.
- Terraform plan/apply not yet run for these resources; the bootstrap script was run against Postgres 16 only.

### v1.2.0-lab — 2026-12-07

#### Added

- `rpe/ingest` ECR repository (immutable tags, scan on push, 7-day untagged expiry) for `rpe-ingest-service`.
- `/rpe/ingest-db-password` SSM SecureString (`random_password`), readable by the `rpe-app-execution` role, for the
  dedicated `ingest_role` login.

#### Documentation

- ADR-0405 (PROPOSED): dedicated ingest Postgres login; Kafka identity waits for broker auth. ADR-0403 scope
  clarified (1.0.2); its decision is unchanged.
- README documents the AWS infrastructure for RPE and ChaosForge.

#### Known limitations

- `ingest_role` is not created on ECS yet; the bootstrap step ships with the ingest ECS service (ADR-0405).
- Redpanda on ECS has no SASL, so there is no ingest Kafka credential or ACL.
- Terraform plan/apply not yet run for the new repository and parameter.
- Limitations listed under `v1.1.0-lab` still apply.

### v1.1.0-lab — 2026-11-10

Cumulative since `v1.0.0-lab`.
Diff: https://github.com/amitvsatpathy90-source/chaosforge-infra/compare/v1.0.0-lab...v1.1.0-lab

#### Added

- Mocked-input Rego regression tests for both S3 egress policies; `policy-tests` CI job gating the per-root `validate`
  matrix (#13).
- `enable_fis` gating of FIS resources (default `true`); `github_immutable_subs` for immutable GitHub OIDC subjects
  (#8).
- Revision history in the apply-session and validation runbooks; Changelog tables on ADR-0401…0404.

#### Changed

- Terraform `1.15.8` and Conftest `0.69.0` aligned across local and CI (#5).
- Fargate scratch volume replaced with `linuxParameters.tmpfs` (#11).
- `SERVER_FORWARD_HEADERS_STRATEGY` applied only when `enable_alb=true` (#15).

#### Fixed

- RPE DB `currentSchema`; edge-gateway actuator scrape on `9080`; Redpanda settings for EFS/NFS; build platform for JWKS
  and observability images (#11).
- Runbook EFS ownership for `chaosforge-mtls-material` corrected to UID 1001 (#13); remaining uid 1000 reference in
  sharp edge #1 fixed.

#### Documentation

- Apply-session runbook records the first live AWS session (#11, #13, #17); ADR-0404 amended with runtime evidence.

#### Known limitations

- Per-service CPU/memory sizing unverified; ALB-enabled runtime not live-verified.
- Terraform plan/apply not run in CI; plan-based S3 egress policy covered by mocked input only.
- No backup, PITR or replication; destroy wipes EFS session data.

### v1.0.0-lab — 2026-08-16

Baseline: unified AWS infrastructure for the 3-service chaos engine and 4-service fraud-detection
engine (tag annotation). Offline-validated (`docs/VALIDATION.md`); no AWS apply executed.

## Build history (pre-`v1.0.0-lab`)

The modules below are the build sequence, not runtime components. Every one is complete.

| # | Module                         | Status |
|---|--------------------------------|--------|
| 1 | Foundation                     | Done   |
| 2 | Networking                     | Done   |
| 3 | Data layer                     | Done   |
| 4 | Compute                        | Done   |
| 5 | Secrets & IAM                  | Done   |
| 6 | Observability                  | Done   |
| 7 | CI/CD pipeline                 | Done   |
| 8 | Chaos wiring                   | Done   |
| 9 | Local-parity & cost guardrails | Done   |

## Deploy-role IAM growth, by module

`foundation/iam-deploy-policy.tf` started deliberately narrow (Budgets/Cost Explorer only) and each
module extended it. This ledger keeps the policy's shape reviewable in one place; the authoritative
grants are in the `.tf` file itself.

| Module                                 | Added to the deploy role                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
|----------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| 1 Foundation                           | `s3:*` on the state bucket only (correction — missing in the first pass), `budgets:*`, `ce:Get*`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| 2 Networking                           | `ec2:*Vpc*`, `ec2:*Subnet*`, `ec2:*SecurityGroup*`, `ec2:*RouteTable*`, `ec2:*InternetGateway*`, `ec2:*VpcEndpoint*`                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| 3 Data layer                           | `elasticfilesystem:*` (scoped actions — see iam-deploy-policy.tf). Originally guessed `rds:*`/`elasticache:*`; superseded once the real design (self-hosted-on-Fargate + EFS) landed                                                                                                                                                                                                                                                                                                                                                                                                     |
| 4 Compute                              | `ecs:*`, `ecr:*`, `servicediscovery:*`, `elasticloadbalancing:*`, scoped `logs:*`/`iam:*Role*` for task roles, plus NAT/EIP actions (`ec2:*NatGateway*`, `ec2:AllocateAddress`) that Module 2's original grant didn't anticipate — the NAT Gateway itself was added in Module 4, not 2                                                                                                                                                                                                                                                                                                   |
| 5 Secrets                              | `secretsmanager:*`/`ssm:*` (scoped actions) on the deploy role — caught mid-module: the deploy role had no create/write permission for the very secrets it needed to provision, only the execution roles had read access. `iam:PassRole` for the ECS task roles was already added in Module 4                                                                                                                                                                                                                                                                                            |
| 6 Observability                        | Nothing new — self-hosted-on-Fargate reuses Module 4/5's grants (`ecs`/`ecr`/`logs`/`servicediscovery`/`efs`/`ssm`). One fix: `observability-*` role names added to the `PassEcsRolesOnly` patterns (would have failed `iam:PassRole` at apply)                                                                                                                                                                                                                                                                                                                                          |
| 8 Chaos                                | `fis:` template CRUD (scoped actions — see iam-deploy-policy.tf); `platform-fis` added to the `PassEcsRolesOnly` ARNs (templates reference it via `role_arn`). The FIS experiment role's OWN ecs:StopTask grant is in `foundation/fis.tf`, not the deploy role. **Stop conditions:** `cloudwatch:PutMetricAlarm`/`DeleteAlarms` (scoped to `*-fis-steady-state-breach`) + unscopeable `DescribeAlarms`/`ListTagsForResource` on the deploy role; the FIS experiment role separately gets `cloudwatch:DescribeAlarms` in `foundation/fis.tf` so it can evaluate the condition at run time |
| 1 Foundation (correction, caught late) | `sns:CreateTopic`/`DeleteTopic`/`SetTopicAttributes`/tagging, scoped to the budget topic. The role could `sns:Subscribe` but never create the topic it subscribes to, nor set the access policy that lets AWS Budgets publish to it — so `foundation` was never appliable by this role                                                                                                                                                                                                                                                                                                   |
