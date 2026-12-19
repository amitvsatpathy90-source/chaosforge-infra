# ADR Index

Single source of truth for ChaosForge-Infra's Architectural Decision Records. Root `README.md` links
here instead of duplicating this table.

| ADR      | Decision                                                                                                                            | File                    |
|----------|-------------------------------------------------------------------------------------------------------------------------------------|-------------------------|
| ADR-0401 | One-way `chaosforge → rpe` dependency via plain security-group variable; apply order `foundation → rpe → chaosforge`                | [ADR-0401](ADR-0401.md) |
| ADR-0402 | NAT Gateway as opt-in, triage-scoped egress; default-off to preserve the on-demand cost posture                                     | [ADR-0402](ADR-0402.md) |
| ADR-0403 | RPE database credentials follow compose parity: all four services use the single `rpe` login rather than k8s-only per-service roles | [ADR-0403](ADR-0403.md) |
| ADR-0404 | One shared lab JWKS stub in `foundation/` serves both systems                                                                       | [ADR-0404](ADR-0404.md) |
| ADR-0405 | `rpe-ingest-service` uses a dedicated Postgres login (`ingest_role`); Kafka identity waits for broker auth (PROPOSED)               | [ADR-0405](ADR-0405.md) |
| ADR-0406 | Ingest front door: CloudFront default domain, VPC origin, internal ALB (SUPERSEDED by ADR-0407)                                     | [ADR-0406](ADR-0406.md) |
| ADR-0407 | Ingest front door: API Gateway HTTP API, VPC link, internal ALB (PROPOSED)                                                          | [ADR-0407](ADR-0407.md) |
| ADR-0408 | ECR repositories live in a separate `registry/` root (PROPOSED)                                                                     | [ADR-0408](ADR-0408.md) |

---

## Changelog

| Date       | Change                                                                                       |
|------------|----------------------------------------------------------------------------------------------|
| 2026-08-09 | Index compiled from the full ADR corpus (ADR-0401–0404)                                      |
| 2026-08-30 | ADR-0404 revised (1.0.1): editorial wording                                                  |
| 2026-10-06 | Index header formatting fixed                                                                |
| 2026-11-10 | Changelog tables added to ADR-0401…0404; ADR-0404 revised (1.1.0): runtime evidence recorded |
| 2026-12-07 | ADR-0405 (PROPOSED) added: ingest database identity; ADR-0403 scope clarified (1.0.2)        |
| 2026-12-08 | ADR-0405 (PROPOSED) v1.1.0: ingest role bootstrap mechanism decided (init container)         |
| 2026-12-08 | ADR-0406 (PROPOSED) added: ingest front door                                                 |
| 2026-12-11 | ADR-0406 superseded by ADR-0407: CloudFront distribution blocked by account verification     |
| 2026-12-11 | ADR-0407 (PROPOSED) added: ingest front door on API Gateway                                  |
| 2026-12-12 | ADR-0408 (PROPOSED) added: ECR registry root                                                 |
