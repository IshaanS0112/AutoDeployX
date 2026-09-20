# Setup

End to end, on a fresh AWS account. Roughly 45 minutes, most of it waiting for
RDS.

## Prerequisites

```bash
aws --version          # v2
terraform -version     # >= 1.6
docker --version
jq --version
psql --version         # macOS: brew install libpq && brew link --force libpq
gh --version           # optional, for triggering workflows from the CLI
```

`aws sts get-caller-identity` must return your account. Repos checked out side
by side:

```
projects/
  AutoDeployX/
  FinSight-360/
  StrategySphere-AI/
```

---

## 0. Budget alarms, before anything else

Do this in the console now, not later, and not only in Terraform. Terraform
creates budgets in step 3 — but between account creation and step 3 you are
unprotected, and that is exactly the window in which people click something
expensive.

**Billing → Budgets → Create budget → Cost budget → $5/month**, with an email
notification at 100% actual *and* 100% forecasted.

Also enable **Billing → Billing preferences → Receive Free Tier alerts**.

---

## 1. Create the Terraform state backend

```bash
cd AutoDeployX
./scripts/bootstrap-state.sh
```

Creates the S3 bucket (versioned, encrypted, public access blocked) and the
DynamoDB lock table, then writes `terraform/backend.hcl`. Both carry
`prevent_destroy` — teardown never touches them.

Note the two names it prints; they become GitHub repository variables in step 5.

---

## 2. Configure

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
curl -s ifconfig.me            # your public IP
```

Edit `terraform.tfvars`:

- `operator_cidr` — `"<that IP>/32"`. **Not** `0.0.0.0/0`.
- `budget_notification_email` — a real address you read.

`terraform.tfvars` is gitignored. The Anthropic key does not go in it:

```bash
export TF_VAR_anthropic_api_key="sk-ant-..."     # optional
```

Optional because both services fall back to a deterministic template for
narration — every ratio, Z-score and strategy score is computed identically
without it.

---

## 3. Apply

```bash
terraform init -backend-config=backend.hcl
terraform plan       # read it
terraform apply
```

~10 minutes; RDS is most of it.

**Expected at this point:** the ECS services exist and their tasks are failing
with `CannotPullContainerError`. Nothing has pushed an image yet. That is
normal — step 6 fixes it.

Outputs you need:

```bash
terraform output service_urls
terraform output github_deploy_role_arn
terraform output dashboard_url
```

**Confirm the SNS subscription email.** Until you click the link, the
CloudWatch alarms are correctly configured and will never reach you.

---

## 4. Create the databases

```bash
cd .. && ./scripts/init-databases.sh
```

Creates one database and one least-privilege role per service, using the
passwords Terraform already generated in Secrets Manager. Idempotent — re-run
it after any teardown/rebuild.

If it cannot connect: your IP changed. `curl -s ifconfig.me`, update
`operator_cidr`, `terraform apply`, retry.

---

## 5. Wire up GitHub

**Repository variables** (Settings → Secrets and variables → Actions →
Variables). Variables, not secrets — none of these are sensitive:

| Variable | Value |
|---|---|
| `AWS_DEPLOY_ROLE_ARN` | `terraform output -raw github_deploy_role_arn` |
| `ECS_CLUSTER` | `terraform output -raw ecs_cluster_name` |
| `TF_STATE_BUCKET` | from step 1 |
| `TF_LOCK_TABLE` | from step 1 |
| `OPERATOR_CIDR` | same as tfvars |
| `BUDGET_EMAIL` | same as tfvars |

**Environment** (Settings → Environments → New environment → `production`).
The name must match — the IAM trust policy allows
`repo:IshaanS0112/AutoDeployX:environment:production`, so protection rules you
set here are a real control, not just a badge. Add a required reviewer if you
want manual approval before every production deploy.

There is **no** AWS secret to add. That is the point.

---

## 6. Apply the service patches

```bash
cd ../FinSight-360
git apply ../AutoDeployX/patches/finsight-health-endpoint.patch
git commit -am "health: check the database and report the deployed commit"
git push

cd ../StrategySphere-AI
git apply ../AutoDeployX/patches/strategysphere-health-endpoint.patch
git apply ../AutoDeployX/patches/strategysphere-lint-parity.patch
git commit -am "health: real check + lint parity with FinSight"
git push
```

Then set `checks.lint` to `true` for `strategysphere` in
`services/services.json`. See `patches/README.md` for what each one does and
why.

---

## 7. First deploy

```bash
cd ../AutoDeployX
./scripts/seed-images.sh
```

Builds and pushes the first images locally and deploys them, so you find out
whether the infrastructure works without waiting for a push-to-main cycle.

Then:

```bash
terraform -chdir=terraform output -json service_urls | jq
curl -s http://<alb-dns>:80/api/health | jq
```

You should see `{"status":"healthy","checks":{"database":"ok"},"commit":"<sha>"}`.

**Open the URL in a browser.** That is the thing this project exists to
produce.

---

## 8. Hand deployment over to the pipeline

```bash
git push origin main
```

Watch Actions. From here on, `seed-images.sh` is never needed again.

---

## 9. Measure the image sizes

```bash
./scripts/measure-image-size.sh ../FinSight-360 finsight
```

Writes to `docs/image-size-report.md`. **Put those numbers on the resume, not
estimated ones** — every pipeline run also records them in the job summary.

---

## 10. Prove the rollback works

The most valuable thing in the demo. Full procedure in
[`runbook.md`](runbook.md#deliberately-breaking-a-deploy-to-prove-the-rollback-works):
push a commit whose `/health` returns 503, watch ECS fail the rollout and
restore the previous task definition, and `curl` the URL throughout to show it
never stops answering.

Record it.

---

## 11. Tear down

```bash
./scripts/teardown.sh
```

~$0.033/hour running, $0.00 destroyed. Rebuild is `terraform apply` +
`seed-images.sh`.

---

## Common first-run problems

| Symptom | Cause |
|---|---|
| `EntityAlreadyExists: OIDC provider` | The account already has a GitHub OIDC provider — there can be only one per issuer. Set `create_oidc_provider = false` and pass `existing_oidc_provider_arn`. |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | The `sub` claim does not match `github_allowed_refs`. Check owner, repo and branch spelling — it is nearly always a typo here. |
| `CannotPullContainerError` | No image pushed yet. Expected before step 7. |
| `unable to pull secrets` | Secrets were recreated with new ARNs. `terraform apply` again. |
| `init-databases.sh` hangs | Your public IP changed. |
| Alarms never fire | The SNS subscription email was never confirmed. |
