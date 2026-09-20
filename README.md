# AutoDeployX

**A production CI/CD pipeline that deploys real services to real AWS.** Docker
· GitHub Actions · Terraform · ECS Fargate · RDS · ALB · CloudWatch.

Not a simulation and not a hello-world. It deploys two of my own FastAPI +
React services — [FinSight 360](https://github.com/IshaanS0112/FinSight-360)
and [StrategySphere AI](https://github.com/IshaanS0112/StrategySphere-AI) —
from `git push` to a health-checked, publicly reachable URL, with automatic
rollback when a deploy is bad.

```
git push ──► lint ──► test ──► build ──► Trivy scan ──► ECR ──► ECS ──► health ──► live
                                                                         │
                                                          fails ─────────┘
                                                            │
                                              circuit breaker rolls back,
                                              previous version never stops
                                              serving traffic
```

---

## What is actually implemented

| | |
|---|---|
| **Multi-stage Docker builds** | Builder stage discarded; no `pip`/`setuptools`/`curl` in the runtime image; non-root uid 10001; dependency layer before source for cache reuse; `.dockerignore` that keeps `.env` and `.git` out of the build context |
| **GitHub Actions** | lint → pytest → buildx (with GHA layer cache) → Trivy → push to ECR tagged with the git SHA → deploy → poll health → smoke-test the live URL |
| **OIDC auth to AWS** | **No `AWS_ACCESS_KEY_ID` exists anywhere in this repo.** Short-lived STS credentials, trust policy pinned to one repo and one branch |
| **Terraform** | 8 modules — networking, ecr, iam, rds, alb, ecs-service, observability, budgets. S3 remote state + DynamoDB locking. Nothing console-clicked |
| **Zero-downtime deploys** | New task starts alongside the old, ALB health-gates it, traffic shifts, old task drains |
| **Automatic rollback** | ECS deployment circuit breaker, `rollback = true`. Not hand-rolled — see below |
| **Real health checks** | `/health` opens a database connection and returns **503** if it fails, and reports the deployed commit SHA |
| **Secrets** | AWS Secrets Manager, referenced by ARN, injected by the ECS agent at task start. Never in an image, never a plaintext env var |
| **Observability** | 7 CloudWatch alarms, a dashboard, structured JSON access logs, 7-day retention |
| **Cost control** | Budget alarms applied *before* any billable resource. No NAT gateway, no EKS, Fargate Spot, one-command teardown |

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

---

## Repository layout

```
.github/workflows/
  deploy.yml            main pipeline — matrix over services/services.json
  rollback.yml          workflow_dispatch, takes a SHA, redeploys that image
  terraform-plan.yml    plan posted as a PR comment; never applies
  ci.yml                lints this repo — actionlint, shellcheck, hadolint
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
patches/                changes required in the deployed repos, as reviewable diffs
scripts/
  bootstrap-state.sh    step 1 of setup
  init-databases.sh     one-time DB + least-privilege role creation
  seed-images.sh        first push, so the services come up without a pipeline run
  deploy.sh             register task def, update service, poll rolloutState
  smoke-test.sh         verify the LIVE url, including that the SHA matches
  measure-image-size.sh baseline vs optimised, measured not estimated
  teardown.sh           terraform destroy, with guardrails
  local-up.sh           run a service locally with the pipeline's images
docs/
  architecture.md       decisions and their defences
  runbook.md            "the deploy failed, what do I do"
  cost-breakdown.md     honest monthly accounting
  setup.md              end to end on a fresh account
  image-size-report.md  measurement template — deliberately unfilled
```

---

## Quick start

Full walkthrough: [`docs/setup.md`](docs/setup.md).

```bash
./scripts/bootstrap-state.sh                    # S3 + DynamoDB state backend
cd terraform && cp terraform.tfvars.example terraform.tfvars
#   set operator_cidr to "$(curl -s ifconfig.me)/32" and your email
terraform init -backend-config=backend.hcl && terraform apply
cd .. && ./scripts/init-databases.sh            # one-time
./scripts/seed-images.sh                        # first images + deploy
terraform -chdir=terraform output service_urls
```

Run one locally with the same images the pipeline ships:

```bash
./scripts/local-up.sh finsight     # http://localhost:8080
```

Tear it down:

```bash
./scripts/teardown.sh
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
| **HTTP only, no TLS** | ACM needs a domain. One certificate, one validation record, one `:443` listener — the prerequisite is what is missing, not the work |
| **Port-based routing** (`:80`/`:8080`) | Both frontends are SPAs served from the root of their origin, and an ALB can redirect but cannot rewrite a path prefix. Host-based routing needs a domain |
| **Single environment** | No dev → staging → prod promotion. `var.environment` exists so a second is a tfvars file, not a refactor |
| **`desired_count = 1`** | No redundancy. A Spot reclaim is a brief outage. One variable, and it doubles the compute line |
| **Not load tested** | Correctly configured, not battle-tested. No load test has been run and no throughput claim is made |
| **Public subnets, public RDS endpoint** | Cost decision, SG-restricted. Private subnets + NAT is the production-correct pattern at ~$32/month |
| **No migrations** | The services use `create_all` on startup. Alembic is the right answer the first time a column changes shape |
| **Lint gate off for one service** | StrategySphere had no ruff config and its CI never linted. `patches/strategysphere-lint-parity.patch` fixes it; until applied, the manifest records the gate as off rather than failing every deploy on a standard that repo never adopted |
| **Image size numbers not filled in** | [`docs/image-size-report.md`](docs/image-size-report.md) ships empty on purpose. Run `scripts/measure-image-size.sh` — a placeholder metric is worse than no metric |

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
