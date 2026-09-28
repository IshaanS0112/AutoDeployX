# Schema migrations as a one-off ECS task, run BEFORE the service rollout.
#
# Why this is a separate task definition and not a container in the service
# task:
#
#   A migration must run EXACTLY ONCE per deploy. A container inside the
#   service task runs once per TASK — so at desired_count = 2, or during a
#   rolling deploy where old and new tasks overlap, it runs two or three times
#   concurrently against the same database. Alembic takes a lock and the losers
#   fail, which turns a healthy deploy red for a reason that has nothing to do
#   with the change being deployed.
#
#   It also must run before ANY new task serves traffic. An init container
#   inside the service task runs after the rollout has already begun, so the
#   first new task is live against an unmigrated schema for the duration.
#
# So: RunTask, wait for exit code 0, then update the service. The pipeline
# stops if the migration fails and the previous revision keeps serving — which
# is the correct outcome, because the old code and the old schema still match.
#
# The image is the SAME image the deploy is about to ship. Running migrations
# from a different build is how you apply a migration that the deployed code
# does not expect.

locals {
  log_group_name = "/ecs/${var.name_prefix}/${var.service_key}-migrate"
}

resource "aws_cloudwatch_log_group" "this" {
  name              = local.log_group_name
  retention_in_days = var.log_retention_days
  tags              = merge(var.tags, { Service = var.service_key, Role = "migrations" })
}

resource "aws_ecs_task_definition" "this" {
  family                   = "${var.name_prefix}-${var.service_key}-migrate"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"

  # Deliberately small. A migration is IO-bound against the database; giving it
  # the service's CPU allocation just costs more for the 20 seconds it runs.
  cpu    = var.task_cpu
  memory = var.task_memory

  execution_role_arn = var.execution_role_arn
  task_role_arn      = var.task_role_arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = "migrate"
      image     = "${var.api_image_repository}:${var.image_tag}"
      essential = true
      command   = var.migration_command

      environment = [
        { name = "GIT_SHA", value = var.image_tag },
        { name = "SERVICE_NAME", value = var.service_key },
        # One connection, no pool. A migration opens a single session and holds
        # it; a pool here would reserve connections the running service needs,
        # and during a rolling deploy those are exactly the connections that are
        # scarcest.
        { name = "DB_POOL_SIZE", value = "1" },
        { name = "DB_MAX_OVERFLOW", value = "0" },
      ]

      secrets = [
        { name = "DATABASE_URL", valueFrom = var.database_url_secret_arn },
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = local.log_group_name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "migrate"
        }
      }

      # No healthCheck. This container is expected to exit, and an ECS health
      # check on a container that exits by design reports it as unhealthy.
    },
  ])

  tags = merge(var.tags, { Service = var.service_key, Role = "migrations" })
}
