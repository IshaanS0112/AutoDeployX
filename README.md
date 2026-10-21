# AutoDeployX

[![CI](https://github.com/IshaanS0112/AutoDeployX/actions/workflows/ci.yml/badge.svg)](https://github.com/IshaanS0112/AutoDeployX/actions/workflows/ci.yml)
[![Terraform](https://github.com/IshaanS0112/AutoDeployX/actions/workflows/terraform-plan.yml/badge.svg)](https://github.com/IshaanS0112/AutoDeployX/actions/workflows/terraform-plan.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-C6F432?labelColor=0A0B0D)](LICENSE)
[![Terraform 1.11+](https://img.shields.io/badge/Terraform-1.11%2B-9097A1?labelColor=0A0B0D&logo=terraform&logoColor=C6F432)](terraform/)
[![ECS Fargate ARM64](https://img.shields.io/badge/ECS%20Fargate-ARM64-9097A1?labelColor=0A0B0D&logo=amazonwebservices&logoColor=C6F432)](docs/architecture.md)
[![ADRs](https://img.shields.io/badge/ADRs-23-9097A1?labelColor=0A0B0D)](docs/adr/README.md)

**A production CI/CD pipeline that deploys real services to real AWS.** Docker
· GitHub Actions · Terraform · ECS Fargate · RDS · ALB · CloudWatch.

Not a simulation and not a hello-world. It deploys two of my own FastAPI +
React services — [FinSight 360](https://github.com/IshaanS0112/FinSight-360)
and [StrategySphere AI](https://github.com/IshaanS0112/StrategySphere-AI) —
from `git push` to a health-checked, publicly reachable URL, with automatic
rollback when a deploy is bad.

![Architecture](docs/diagrams/architecture.svg)

---

## It runs

Screenshots below are FinSight 360 served by the images this pipeline builds,
running under `make up` — which reproduces the ECS task shape locally with
`network_mode: service:api`, so one nginx config serves both local and
production.

| | |
|---|---|
| ![Dashboard](docs/images/app-dashboard.png) | ![Company detail](docs/images/app-company-detail.png) |

```console
$ curl -s localhost:8080/api/health | jq
{
  "status": "healthy",
  "checks": { "database": "ok" },
  "commit": "demo1234",
  "service": "finsight"
}
```

That `commit` field is how you tell, from outside, exactly which revision is
serving traffic — and it is what the pipeline's smoke test asserts on.

---

## When a deploy is bad

![Rollback](docs/diagrams/rollback.svg)

---

## What is actually implemented

| | |
|---|---|
| **Multi-stage Docker builds** | Builder stage discarded; no `pip`/`setuptools`/`curl` in the runtime image; non-root uid 10001; dependency layer before source for cache reuse; `.dockerignore` that keeps `.env` and `.git` out of the build context |
| **GitHub Actions** | lint → pytest → buildx (with GHA layer cache) → Trivy → push to ECR tagged with the git SHA → deploy → poll health → smoke-test the live URL |
| **OIDC auth to AWS** | **No `AWS_ACCESS_KEY_ID` exists anywhere in this repo.** Short-lived STS credentials, trust policy pinned to one repo and one branch |
| **Terraform** | 9 modules — networking, ecr, iam, rds, alb, ecs-service, migrations, observability, budgets. S3 remote state with **native S3 locking**, no DynamoDB table. Nothing console-clicked |
| **Zero-downtime deploys** | New task starts alongside the old, ALB health-gates it, traffic shifts, old task drains |
| **Automatic rollback** | ECS deployment circuit breaker, `rollback = true`. Not hand-rolled — see below |
| **Real health checks** | `/health` opens a database connection and returns **503** if it fails, and reports the deployed commit SHA |
| **Secrets** | AWS Secrets Manager, referenced by ARN, injected by the ECS agent at task start. Never in an image, never a plaintext env var |
| **Observability** | 7 fixed-threshold CloudWatch alarms, a dashboard, structured JSON access logs, 7-day retention |
| **SLO burn-rate alarms** | Error budget against a 99% availability SLO, fast (14.4x/1h) and slow (6x/6h) windows. Metric math over ALB metrics AWS already publishes — **no custom metric, no added cost** |
| **Supply chain** | Trivy gates on HIGH/CRITICAL, an SPDX SBOM per image, and **keyless `cosign` signing** via GitHub OIDC → Fulcio → Rekor. The deploy job verifies the signature *and the certificate identity* before ECS is told to run anything |
| **Policy as code** | `checkov` for generic misconfiguration plus `policy/*.rego` — rules encoding *this project's* claims. Every rule has a fixture it must reject, and `--self-test` proves it does |
| **Drift detection** | Weekly `terraform plan -detailed-exitcode`. Opens one issue on drift, comments on it while it persists, closes it when reality matches state again |
| **Multi-environment** | One tfvars file and one state key per environment. `dev` gets a wider OIDC trust policy and its own role, because a looser boundary must not be the same boundary |
| **TLS, on a switch** | Set a domain and a zone: ACM with DNS validation, `:443`, host-header routing per service, `:80` → 301. Off by default because the prerequisite is a domain |
| **Cost control** | Budget alarms applied *before* any billable resource, plus AWS Cost Anomaly Detection. Fargate Spot, one-command teardown, and `make cost` to price a config before applying it |
| **Schema migrations, gated** | A separate one-off ECS task from the *same image* being deployed, run **between build and deploy**. Not a container in the service task — that runs once per *task*, so two or three times concurrently during a 200% rollout. If it fails, `deploy` never runs and old code keeps meeting old schema ([ADR 0016](docs/adr/0016-migrations-as-a-separate-pre-rollout-task.md)) |
| **A connection budget that is a gate** | `db.t3.micro` allows ~87 connections; a rolling deploy runs at 200%, so peak is **double** steady state. `make lint` fails if `Σ (pool_size + max_overflow) × desired_count × 2` exceeds it. Exhausting it does not fail the deploy — it fails the first real request *after* ECS reports COMPLETED ([ADR 0017](docs/adr/0017-connection-budget-and-graceful-shutdown.md)) |
| **Shutdown that drains in order** | `proxy_read_timeout` 25s < `web` stopTimeout 25s < `api` stopTimeout 30s, inside the ALB's 30s `deregistration_delay`. Get it backwards and SIGKILL lands while the ALB is still draining into the container — a connection reset on a green deploy |
| **Correlation IDs end to end** | nginx mints `$request_id` (or honours an inbound one), logs it as `correlation_id`, forwards it upstream and returns it. Paste it into saved query `04-trace-one-request` and get every line both containers wrote |
| **Eight saved Logs Insights queries** | Defined in Terraform, so they exist *before* the incident: p95 per path, pool-exhaustion errors, availability derived independently of the ALB metrics, and what happened during a deploy window |
| **Load shedding** | nginx `limit_req` on `/api/` at 20 r/s per IP, burst 40, returning 429. Static assets untouched — a page load legitimately fetches a dozen files at once |
| **Audited database access** | `make db SERVICE=finsight` runs psql through ECS Exec on a live task: works with private subnets and no bastion, logs the session to SSM against an IAM principal, and the credential never reaches your shell |
| **A restore drill, not just backups** | `make snapshot` before a risky migration; `make restore-drill` restores to a *new* instance to prove the snapshot is real. A backup nobody has restored is a hypothesis |
| **ARM64 / Graviton** | ~20% cheaper Fargate for identical work. The pipeline builds `linux/arm64` to match — a mismatch shows up as `exec format error`, not as an architecture problem ([ADR 0019](docs/adr/0019-arm64-fargate.md)) |
| **Autoscaling the budget knows about** | Target-tracking on CPU, off by default. Scaling out multiplies database connections, so `make lint` fails if `pool × (desired_count × max_capacity) × 2` exceeds `db.t3.micro`'s ~87 ([ADR 0020](docs/adr/0020-autoscaling-with-a-connection-ceiling.md)) |
| **A plan cannot deploy** | Pull requests and the drift check assume a **read-only** role — Describe/Get/List, IAM scoped to this project's own roles, Secrets Manager metadata but never `GetSecretValue`. Apply is a separate role behind a protected environment ([ADR 0021](docs/adr/0021-split-plan-and-apply-roles.md)) |
| **NAT at a tenth the cost** | `nat_mode = "instance"` runs a `t4g.nano` for ~$3/month against ~$32 for a managed gateway. It is a single point of failure and a host you patch, and the variable says so ([ADR 0023](docs/adr/0023-nat-instance-mode.md)) |
| **Expensive options, off by default** | NAT gateway, private subnets, VPC endpoints, WAF, flow logs, ALB access logs, multi-AZ RDS, Performance Insights, enhanced monitoring — all built, all gated, each naming its price. Default apply is unchanged at ~$0.033/hour; everything on is ~$254/month, and `make cost` prints both |

---

## Live

```bash
terraform -chdir=terraform output service_urls
curl -s http://<alb-dns>/api/health | jq
```

```json
{
  "status": "healthy",
  "checks": { "database": "ok" },
  "commit": "a3f9c21b",
  "service": "finsight"
}
```

That `commit` field is how you tell, from outside, exactly which commit is
serving traffic. The pipeline's smoke test asserts on it, so a rollout that
silently left the old revision in place fails the build instead of passing it.

> The stack is applied for demos and destroyed afterwards — ~$0.033/hour
> running, $0.00 idle. If the URL above is not answering, that is why. Bring it
> back with `terraform apply && ./scripts/seed-images.sh`
> ([setup.md](docs/setup.md)).

---

## The decisions, in short

Full reasoning in [`docs/architecture.md`](docs/architecture.md).

**One manifest for the pipeline and the infrastructure.**
`services/services.json` is read by the GitHub Actions matrix (`jq |
fromJSON`) *and* by Terraform (`jsondecode(file(...))`). Two lists kept in sync
by hand is how you get an image pushed to a repository with no service to
receive it. Adding a service is one JSON object.

**Rollback is ECS's, not mine.** The deployment circuit breaker already does
health-gated automatic rollback correctly. Reimplementing it would be a worse
version of a solved problem — and I have already implemented that logic
explicitly, in [OpsForge Nexus](https://github.com/IshaanS0112/OpsForge-Nexus),
against simulated infrastructure where the reasoning was the point.

> **"How is this different from OpsForge?"** OpsForge is the orchestration
> intelligence — the blue-green state machine, the z-score anomaly detection,
> the RCA pipeline — built against simulated infrastructure so the decision
> logic was the whole focus. AutoDeployX is the execution layer: real images,
> real pipelines, real AWS in Terraform, deploying my actual services to URLs
> you can click. **One is the brain, one is the hands.**

**`aws ecs wait services-stable` is the wrong tool** and `scripts/deploy.sh`
does not use it. A service the circuit breaker has just rolled back is
*perfectly stable* — that command returns success for it, reporting a failed
deploy as a green build. The script polls `rolloutState` instead, which
distinguishes `COMPLETED` from `FAILED` from `ROLLBACK_SUCCESSFUL`.

**Two health probes, two questions.** `/health/live` (shallow) drives the
container restart decision; `/health` (opens a DB connection) drives the
traffic decision. Restarting a container does not fix a database outage, so
using the deep check for restarts turns a 30-second RDS blip into a restart
storm.

**Two containers, one task.** nginx and uvicorn share an `awsvpc` network
namespace, so nginx proxies to `127.0.0.1:8000`. The API port is exposed
nowhere — there is no security group rule for 8000 in this repo — the frontend
is same-origin so CORS never enters the request path, and it is half the
Fargate bill.

**No NAT gateway.** ~$32/month, forever, more than the rest of the stack
combined, and the classic surprise bill. Public subnets with security groups
chained by ID instead. A real tradeoff, documented rather than hidden.

**The documented claims are executable.** Every sentence above is also a rule
in [`policy/autodeployx.rego`](policy/autodeployx.rego). "There is no NAT
gateway", "tags are immutable", "the circuit breaker is on", "no secret is a
plaintext environment variable" — a claim in prose rots the first time somebody
edits the Terraform, and a claim in a policy file fails the build. Each rule has
a fixture in `policy/fixtures/` that it must reject, because a policy that has
never failed is a policy nobody has verified.

**Nothing in this repo is trusted to be correct because it looks correct.** The
manifest validator is fed twelve broken manifests and must reject all twelve.
The policy rules are fed thirteen broken Terraform files. The patches are
re-applied to a fresh clone of each target repo and the suites re-run. That
discipline is the actual claim the project makes — see
[`docs/adr/`](docs/adr/README.md) for the fourteen decisions and what each one
cost.

---

## Repository layout

```
.github/workflows/
  deploy.yml            main pipeline — matrix over services/services.json
  rollback.yml          workflow_dispatch, takes a SHA, redeploys that image
  terraform-plan.yml    plan posted as a PR comment; never applies
  ci.yml                lints this repo + runs the policy gate
  drift.yml             weekly `plan -detailed-exitcode`; opens an issue on drift
docker/
  Dockerfile.api        multi-stage FastAPI
  Dockerfile.frontend   Vite build -> nginx
  nginx.ecs.conf        proxies /api/ to 127.0.0.1:8000
  docker-compose.yml    local parity, reproduces awsvpc with network_mode: service:api
  dockerignore.service  copied into the service checkout before build
services/services.json  single source of truth, read by CI *and* Terraform
terraform/
  bootstrap/            S3 + DynamoDB state backend (local state, by necessity)
  modules/              networking · ecr · iam · rds · alb · ecs-service · observability · budgets
  envs/                 one tfvars + one state key per environment
policy/
  autodeployx.rego      this project's rules about ITSELF, run with conftest
  fixtures/             deliberately broken Terraform each rule must reject
load/smoke.js           k6 profiles — ramp, stress, soak, with thresholds
patches/                changes required in the deployed repos, as reviewable diffs
scripts/
  bootstrap-state.sh    step 1 of setup, per environment
  init-databases.sh     one-time DB + least-privilege role creation
  seed-images.sh        first push, so the services come up without a pipeline run
  deploy.sh             register task def, update service, poll rolloutState
  smoke-test.sh         verify the LIVE url, including that the SHA matches
  migrate.sh            RunTask the migration, stream its logs, gate the deploy
  db-console.sh         psql on a live task via ECS Exec — audited, no bastion
  db-snapshot.sh        manual snapshot, and a restore DRILL that proves it
  validate-manifest.sh  services.json schema gate — with a --self-test
  policy-check.sh       conftest + checkov — with a --self-test
  load-test.sh          k6 against a live URL, appends the result to docs/
  export-metrics.sh     CloudWatch -> NDJSON, for anything that wants the stream
  measure-image-size.sh baseline vs optimised, measured not estimated
  teardown.sh           terraform destroy, with guardrails
  local-up.sh           run a service locally with the pipeline's images
  migrations/           one-off pre-rollout schema migration task
policy/
  autodeployx.rego      this project's rules about ITSELF, run with conftest
docs/
  adr/                  17 architecture decision records
  backend-operations.md connection budget, drain order, migrations, correlation ids
  architecture.md       decisions and their defences
  runbook.md            "the deploy failed, what do I do"
  cost-breakdown.md     honest monthly accounting
  setup.md              end to end on a fresh account
  image-size-report.md  measurement template — deliberately unfilled
  load-test-report.md   generated by scripts/load-test.sh from real runs
Makefile                make help
```

---

## Quick start

Full walkthrough: [`docs/setup.md`](docs/setup.md).

```bash
make help                                       # every entry point

make state                                      # S3 + DynamoDB state backend
cp terraform/envs/production.tfvars.example terraform/envs/production.tfvars
#   set operator_cidr to "$(curl -s ifconfig.me)/32" and your email
make init
make budgets                                    # cost alarms FIRST
make apply
make databases                                  # one-time
make seed                                       # first images + deploy
make outputs                                    # the live URLs
```

A second environment is a tfvars file and a state key, not a refactor
([terraform/envs/](terraform/envs/README.md)):

```bash
make state ENV=dev && make init ENV=dev && make apply ENV=dev
```

Run one locally with the same images the pipeline ships:

```bash
make up SERVICE=finsight           # http://localhost:8080
```

Everything that runs without an AWS account:

```bash
make check                         # lint + terraform gates
make policy                        # conftest + checkov
```

Tear it down:

```bash
make destroy                       # or: make destroy ENV=dev
```

---

## Cost

| | |
|---|---|
| Running continuously, inside free tier | **~$25–27/month** |
| Running continuously, after free tier | **~$38–40/month** |
| **Applied for a 3-hour demo, then destroyed** | **~$0.10** |
| Idle | **$0.00** |

The ALB (~$16/mo) is the largest line and is unavoidable for a stable public
URL with health checks. Avoided: NAT gateway (~$32/mo), EKS control plane
(~$73/mo), on-demand Fargate (~+$18/mo), Container Insights, Multi-AZ RDS.

Budget alarms at $5/$10/$20 with both actual *and* forecasted notifications are
the first module applied. Full accounting:
[`docs/cost-breakdown.md`](docs/cost-breakdown.md).

---

## Honest limitations

| | |
|---|---|
| **HTTP by default, TLS unexercised** | Built, but gated: set `domain_name` + `route53_zone_id` and the stack switches to ACM, `:443`, host-based routing and a `:80` redirect ([ADR 0011](docs/adr/0011-optional-tls-and-host-based-routing.md)). Default stays plain HTTP because the prerequisite is a domain. The TLS path is validated and policy-checked but has not been smoke-tested against a real certificate |
| **Port-based routing by default** (`:80`/`:8080`) | Both frontends are SPAs served from the root of their origin, and an ALB can redirect but cannot rewrite a path prefix. Host-based routing exists and needs a domain — same gate as TLS |
| **`desired_count = 1`** | No redundancy. A Spot reclaim is a brief outage. One variable, and it doubles the compute line |
| **Load test written, not run against a deployment** | `load/smoke.js` and `scripts/load-test.sh` exist with real thresholds; `docs/load-test-report.md` is generated from actual runs and is **empty until one happens**. No throughput claim is made until there is a row in it |
| **Public subnets, public RDS endpoint** | Cost decision, SG-restricted, and now enforced — a policy rule fails the build if 5432 is ever opened to `0.0.0.0/0`. Private subnets + NAT is the production-correct pattern at ~$32/month ([ADR 0008](docs/adr/0008-no-nat-gateway.md)) |
| **FinSight still has no migrations** | The pipeline stage is built; `migrations.enabled` is `false` for FinSight because that repo still calls `create_all()`, which only ever **adds** tables — it will not alter a column, so the first non-additive change deploys silently and fails at runtime. Every deploy prints that warning rather than pretending the stage ran. StrategySphere is `true` and already round-trips its migrations in its own CI |
| **Migrate-then-deploy means new schema meets old code** | For the four to six minutes of a rollout. Fine for additive changes, fatal for destructive ones — which is why [backend-operations.md](docs/backend-operations.md) documents expand-migrate-contract as three deploys, not one. The pipeline makes one deploy easy; it does not make the other two unnecessary |
| **Pool sizing is derived, not observed** | The connection budget is arithmetic against `db.t3.micro`'s ~87 limit, and the 87 is a hardcoded constant — override with `DB_MAX_CONNECTIONS` on a different instance class. `load/smoke.js` has a `soak` profile precisely because a pool leak is invisible in a two-minute ramp, and it has not been run against a live deployment |
| **Signature verification is pipeline-side** | Images are signed and verified before deploy, but nothing stops someone with ECR write access and `ecs:UpdateService` deploying an unsigned image out of band. That needs an admission controller, which ECS does not have ([ADR 0014](docs/adr/0014-keyless-signing-and-sbom.md)) |
| **Policy rules read HCL, not a plan** | So a value arriving through a variable at apply time is invisible to them. Plan-based policy would catch it and needs credentials ([ADR 0013](docs/adr/0013-policy-as-code-with-project-specific-rules.md)) |
| **Lint gate off for one service** | StrategySphere had no ruff config and its CI never linted. `patches/strategysphere-lint-parity.patch` fixes it; until applied, the manifest records the gate as off rather than failing every deploy on a standard that repo never adopted |
| **Image size reduction is modest, and that is the honest number** | Measured, not estimated: api **342 → 309 MB** on disk (9.6%), **71 → 63 MB** compressed (11.3%); web **93 → 76 MB** (18.3%). No 85% headline — these images install prebuilt wheels, so there is no compiler toolchain to discard. The stronger claim from this work is build time. [Full report](docs/image-size-report.md) |
| **Nine expensive options are built but unexercised** | NAT gateway, VPC endpoints, WAF, multi-AZ RDS and the rest are gated behind variables that default to off ([ADR 0015](docs/adr/0015-expensive-options-as-gated-switches.md)). They validate and pass the policy rules; none has been applied. Same status as TLS, and stated the same way |
| **No EKS, no multi-region** | Costed rather than built — [eks-migration.md](docs/eks-migration.md) puts EKS at ~$165/month against ~$48 for this stack, and explains that Kubernetes has no equivalent of the ECS circuit breaker without adding Argo Rollouts |

---

## Demo

1. GitHub Actions run: lint → test → build → scan → deploy, all green
2. **Open the live URL.** A real service on the internet
3. `/api/health` returning the deployed commit SHA
4. **Push a deliberately broken commit** — watch health checks fail, watch the
   circuit breaker roll back, `curl` the URL throughout to show it never stops
   answering ([procedure](docs/runbook.md#deliberately-breaking-a-deploy-to-prove-the-rollback-works))
5. CloudWatch dashboard with real metrics
6. `terraform plan` on a change — infrastructure as reviewable code

Step 4 is the one worth practising.

---

## License

MIT — see [LICENSE](LICENSE).
