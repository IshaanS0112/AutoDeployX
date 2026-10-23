# AutoDeployX

[![CI](https://github.com/IshaanS0112/AutoDeployX/actions/workflows/ci.yml/badge.svg)](https://github.com/IshaanS0112/AutoDeployX/actions/workflows/ci.yml)
[![Terraform](https://github.com/IshaanS0112/AutoDeployX/actions/workflows/terraform-plan.yml/badge.svg)](https://github.com/IshaanS0112/AutoDeployX/actions/workflows/terraform-plan.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-C6F432?labelColor=0A0B0D)](LICENSE)
[![Terraform 1.11+](https://img.shields.io/badge/Terraform-1.11%2B-9097A1?labelColor=0A0B0D&logo=terraform&logoColor=C6F432)](terraform/)
[![ECS Fargate ARM64](https://img.shields.io/badge/ECS%20Fargate-ARM64-9097A1?labelColor=0A0B0D&logo=amazonwebservices&logoColor=C6F432)](docs/architecture.md)
[![ADRs](https://img.shields.io/badge/ADRs-24-9097A1?labelColor=0A0B0D)](docs/adr/README.md)

**A CI/CD pipeline that deploys containerised FastAPI and React services to AWS ECS Fargate, and rolls itself back when a deploy is bad.**

It takes a `git push` to a health-checked public URL. If the new revision fails its health check, the ECS circuit breaker restores the previous one before traffic moves. Everything is Terraform; nothing is console-clicked.

It deploys two services, [FinSight 360](https://github.com/IshaanS0112/FinSight-360) and [StrategySphere AI](https://github.com/IshaanS0112/StrategySphere-AI), declared in one manifest that both the pipeline and Terraform read.

![Architecture](docs/diagrams/architecture.svg)

---

## What it proves, and what it doesn't

**Verified by running it:** the images build; the stack serves traffic in Docker; health reports the deployed commit SHA; SPA deep links return 200; security headers are present on API responses; correlation IDs pass end to end; rate limiting sheds load; image sizes are measured (api 342 → 309 MB on disk, 71 → 63 MB compressed).

**Built and validated, never applied to AWS:** TLS and host routing, private subnets with NAT or endpoints, WAF, multi-AZ RDS, autoscaling, the migration stage. They pass `terraform validate` and the policy rules. None has run against a real account.

**Still open:** G6, a smoke test against a live URL, and G7, the rollback drill. Until G7 runs, the headline claim is unproven. [`docs/setup.md`](docs/setup.md) walks through it.

---

## The pipeline

```
git push ─► plan ─► test ─► build ─► scan ─► sign ─► migrate ─► deploy ─► smoke
                                                                  │
                                       health check fails ────────┘
                                            │
                                  circuit breaker restores the
                                  previous revision; traffic never moves
```

- **Migrations** run as a separate one-off task from the same image, before the rollout. A container inside the service task would run once per task, so two or three times during a rolling deploy.
- **Images** are tagged with the git SHA, never `latest`, built for ARM64, scanned by Trivy, and signed with keyless `cosign`. The deploy job verifies the signature and its certificate identity before ECS runs anything.
- **Authentication** is GitHub OIDC to AWS. No long-lived key exists anywhere in the repo.

---

## Decisions, in short

Each one has a record in [`docs/adr/`](docs/adr/README.md) with the alternative rejected and what it cost. There are 24.

- **Rollback is ECS's.** The deployment circuit breaker already does health-gated rollback. Reimplementing it would be a worse version of a solved problem. The pipeline polls `rolloutState` rather than using `aws ecs wait services-stable`, which reports a rolled-back service as success.
- **Two health probes.** `/health/live` decides restarts and never touches the database. `/health` decides traffic and checks Postgres. Restarting a container does not fix a database outage.
- **A connection budget that is a gate.** `db.t3.micro` allows about 87 connections, and a rolling deploy runs at 200%. `make lint` fails if the pool arithmetic exceeds that, including the autoscaling ceiling.
- **Plans cannot deploy.** Pull requests and the drift check assume a read-only role. Apply is a separate role behind a protected environment.
- **Expensive options are switches.** NAT gateway, private subnets, WAF, multi-AZ RDS and the rest are built and default off. `make cost` prices any combination before you apply it. The default stack runs at about $0.033/hour.
- **ARM64 Fargate**, about 20% cheaper for identical work.
- **No Kubernetes, no unattended apply.** EKS is costed at about $165/month against about $48 for this stack, in [`docs/eks-migration.md`](docs/eks-migration.md).

---

## Repository layout

```
services/services.json   one manifest: the pipeline and Terraform both read it
docker/                  Dockerfiles, nginx config, compose for local parity
terraform/               root module + 9 modules + envs/ (tfvars examples only)
  modules/
    networking/  ecr/  iam/  rds/  alb/  ecs-service/
    migrations/  observability/  budgets/
.github/workflows/       deploy, rollback, ci, terraform-plan, drift
scripts/                 16 scripts; most are also `make` targets
policy/                  conftest rules about this project, with 21 fixtures
patches/                 changes to the two deployed repos, as reviewable diffs
load/                    k6 profiles: ramp, stress, soak
docs/                    24 ADRs, setup, runbook, backend-operations, cost, diagrams
Makefile                 `make help`
```

---

## Quick start

No AWS account is needed for any of this:

```bash
make help              # every target
make check             # lint, Terraform validation, manifest schema
make policy            # checkov plus this project's rules
make cost              # price the stack your tfvars describes
make up SERVICE=finsight   # run it locally in Docker on localhost:8080
```

To deploy for real, follow [`docs/setup.md`](docs/setup.md). It starts with the budget alarms, which are applied before anything billable exists.

---

## Honest limitations

- **Port-based routing by default** (`:80` and `:8080`). Host-based routing and TLS are built and turn on with a domain.
- **One task per service by default.** Autoscaling is built and off.
- **FinSight still uses `create_all()`** and has migrations disabled. The pipeline stage is built, and every deploy prints the warning. StrategySphere runs Alembic.
- **Migrate-then-deploy** means new schema meets old code for the length of a rollout. That is fine for additive changes. A destructive change needs expand, migrate, contract: three deploys, not one.
- **Pool sizing is derived, not measured.** The soak profile exists to test it.
- **The NAT instance option is a single point of failure.** It is cheap and it is named as such.

Full list: [`docs/architecture.md`](docs/architecture.md).

---

## License

MIT. See [LICENSE](LICENSE).
