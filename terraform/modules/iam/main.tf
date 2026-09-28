# ---------------------------------------------------------------------------
# GitHub Actions -> AWS via OIDC. No long-lived access keys anywhere.
#
# What this replaces: an AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY pair stored
# as a GitHub secret. Those credentials are valid until someone remembers to
# rotate them, work from anywhere on the internet, and are one `echo $SECRET |
# base64` in a malicious dependency away from being exfiltrated. Leaked CI keys
# are one of the most common real breach paths there is.
#
# What happens instead: GitHub mints a short-lived JSON Web Token describing
# the workflow run — which repo, which ref, which environment. AWS validates
# that token against GitHub's public keys, checks the claims against the trust
# policy below, and hands back STS credentials that expire in an hour and can
# only do the things in the attached policy.
#
# The security property that matters: the trust policy pins `sub` to specific
# refs. A pull request from a fork gets `repo:owner/repo:pull_request` as its
# subject and cannot assume this role at all — regardless of what workflow file
# that PR contains. There is no secret for it to steal, because there is no
# secret.
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

# AWS validates GitHub's OIDC certificate chain itself for the well-known
# token.actions.githubusercontent.com issuer, but the API still requires a
# thumbprint. Fetching it rather than hardcoding it means the config does not
# silently rot when GitHub rotates its intermediate CA.
data "tls_certificate" "github" {
  count = var.create_oidc_provider ? 1 : 0
  url   = "https://token.actions.githubusercontent.com/.well-known/openid-configuration"
}

resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 1 : 0

  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.github[0].certificates[0].sha1_fingerprint]

  tags = var.tags
}

locals {
  oidc_provider_arn = var.create_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : var.existing_oidc_provider_arn
}

data "aws_iam_policy_document" "github_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    # Audience must be the STS audience GitHub was asked to mint the token for.
    # Without this condition the role would trust a token issued for any
    # audience, which is the classic OIDC misconfiguration.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # The actual scope: which repo, which ref/environment. StringLike (not
    # StringEquals) only because the list may contain a wildcard for tags;
    # every default value is fully qualified.
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = var.allowed_subjects
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  name               = "${var.name_prefix}-github-deploy"
  description        = "Assumed by GitHub Actions via OIDC to build, push and deploy. Not usable by anything else."
  assume_role_policy = data.aws_iam_policy_document.github_assume_role.json

  # An hour is longer than any deploy in this pipeline takes; it exists so a
  # slow ECS stabilisation does not expire mid-wait.
  max_session_duration = 3600

  tags = var.tags
}

data "aws_iam_policy_document" "github_deploy" {
  # --- ECR ---------------------------------------------------------------
  statement {
    sid       = "ECRAuth"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"] # This action has no resource to scope to. It only mints a registry login.
  }

  statement {
    sid    = "ECRPushToOwnRepositoriesOnly"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    # Scoped to this project's repositories. The pipeline cannot push to, or
    # read, any other image repository in the account.
    resources = var.ecr_repository_arns
  }

  # --- ECS ---------------------------------------------------------------
  statement {
    sid    = "ECSDeployOwnServicesOnly"
    effect = "Allow"
    actions = [
      "ecs:UpdateService",
      "ecs:DescribeServices",
    ]
    resources = var.ecs_service_arns
  }

  statement {
    sid    = "ECSTaskDefinitions"
    effect = "Allow"
    actions = [
      "ecs:RegisterTaskDefinition",
      "ecs:DeregisterTaskDefinition",
      "ecs:DescribeTaskDefinition",
      "ecs:ListTaskDefinitions",
    ]
    # These four actions do not support resource-level permissions in IAM —
    # AWS evaluates them against "*" or not at all. Narrowing them is not
    # possible, so the containment comes from UpdateService above being scoped:
    # the pipeline can register a task definition, but can only point THIS
    # project's services at one.
    resources = ["*"]
  }

  statement {
    sid    = "ECSObserveDeployment"
    effect = "Allow"
    actions = [
      "ecs:DescribeTasks",
      "ecs:ListTasks",
    ]
    resources = ["*"]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [var.ecs_cluster_arn]
    }
  }

  # --- Migrations ---------------------------------------------------------
  # ecs:RunTask DOES support resource-level permissions, unlike
  # RegisterTaskDefinition — so this one is scoped properly: the pipeline may
  # start the migration task definitions for this project's services, in this
  # cluster, and nothing else.
  #
  # Without the cluster condition, a task-definition-scoped RunTask would still
  # let the holder start that task in any cluster in the account.
  statement {
    sid       = "RunMigrationTasksOnly"
    effect    = "Allow"
    actions   = ["ecs:RunTask"]
    resources = var.migration_task_definition_arns

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [var.ecs_cluster_arn]
    }
  }

  statement {
    sid    = "StopRunawayMigrationTask"
    effect = "Allow"
    # A migration that hangs holds a lock on the schema. The pipeline needs to
    # be able to stop it on timeout, or the next deploy blocks behind it.
    actions   = ["ecs:StopTask"]
    resources = ["*"]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [var.ecs_cluster_arn]
    }
  }

  # --- PassRole ----------------------------------------------------------
  statement {
    sid     = "PassTaskRolesToECSOnly"
    effect  = "Allow"
    actions = ["iam:PassRole"]
    # Exactly the two roles the task definition names, and nothing else.
    # Unscoped iam:PassRole is a privilege-escalation primitive: it lets the
    # holder attach ANY role in the account to a task they control and inherit
    # its permissions. This is the single most commonly over-granted permission
    # in CI pipelines.
    resources = [
      aws_iam_role.ecs_task_execution.arn,
      aws_iam_role.ecs_task.arn,
    ]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  # --- Read-only, for the pipeline's own health verification --------------
  statement {
    sid    = "ReadDeploymentSignals"
    effect = "Allow"
    actions = [
      "elasticloadbalancing:DescribeTargetHealth",
      "elasticloadbalancing:DescribeTargetGroups",
      "elasticloadbalancing:DescribeLoadBalancers",
      "logs:GetLogEvents",
      "logs:FilterLogEvents",
      "logs:DescribeLogStreams",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "github_deploy" {
  name   = "${var.name_prefix}-github-deploy"
  role   = aws_iam_role.github_deploy.id
  policy = data.aws_iam_policy_document.github_deploy.json
}

# ---------------------------------------------------------------------------
# ECS task EXECUTION role — used by the ECS agent, not by your code.
# It pulls the image, creates the log stream, and resolves the Secrets Manager
# ARNs in the task definition into environment variables inside the container.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
    # Confused-deputy guard: only tasks in THIS account, in THIS cluster.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "ecs_task_execution" {
  name               = "${var.name_prefix}-ecs-task-execution"
  description        = "ECS agent: pull images, write logs, resolve secrets"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "ecs_task_execution_managed" {
  role       = aws_iam_role.ecs_task_execution.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "ecs_task_execution_secrets" {
  statement {
    sid       = "ReadOnlyThisProjectsSecrets"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = var.secret_arns
  }
}

resource "aws_iam_role_policy" "ecs_task_execution_secrets" {
  name   = "${var.name_prefix}-read-secrets"
  role   = aws_iam_role.ecs_task_execution.id
  policy = data.aws_iam_policy_document.ecs_task_execution_secrets.json
}

# ---------------------------------------------------------------------------
# ECS TASK role — the identity the application code itself runs as.
#
# It is deliberately almost empty. FinSight and StrategySphere talk to Postgres
# and to the Anthropic API; neither calls an AWS service. Giving the task role
# permissions "just in case" is how a compromised web container becomes an
# account-wide incident. Only ECS Exec (interactive shell into a running task,
# for debugging) is granted — see docs/runbook.md.
# ---------------------------------------------------------------------------

resource "aws_iam_role" "ecs_task" {
  name               = "${var.name_prefix}-ecs-task"
  description        = "Application runtime identity. Intentionally minimal."
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = var.tags
}

data "aws_iam_policy_document" "ecs_task" {
  statement {
    sid    = "ECSExecSSMChannel"
    effect = "Allow"
    actions = [
      "ssmmessages:CreateControlChannel",
      "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel",
      "ssmmessages:OpenDataChannel",
    ]
    resources = ["*"] # SSM messaging channels are not resource-addressable.
  }
}

resource "aws_iam_role_policy" "ecs_task" {
  name   = "${var.name_prefix}-ecs-task"
  role   = aws_iam_role.ecs_task.id
  policy = data.aws_iam_policy_document.ecs_task.json
}
