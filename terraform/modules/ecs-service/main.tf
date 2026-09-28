# One ECS service = one task definition with two containers (nginx + uvicorn)
# sharing an awsvpc network namespace, fronted by one ALB target group.
#
# Why one task and not two services: the frontend talks to the API on
# 127.0.0.1, so the API port is never exposed outside the task and needs no
# security group rule, no service discovery, and no second target group. It is
# also literally half the Fargate bill. The cost is that web and api cannot
# scale independently — an honest limitation, written down in the README rather
# than dressed up as a microservice architecture.

locals {
  log_group_name = "/ecs/${var.name_prefix}/${var.service_key}"

  # Secrets are referenced by ARN. The VALUE never appears in the task
  # definition, so it never appears in `aws ecs describe-task-definition`, in
  # terraform state as plaintext, in the image, or in `docker inspect` on the
  # host. The ECS agent resolves each ARN with the task EXECUTION role and
  # injects the result into the container environment at start.
  #
  # This is the answer to "how do secrets get into your container". The wrong
  # answer is an ENV line in the Dockerfile, which bakes the value into an image
  # layer that anyone who can pull the image can read with `docker history`.
  api_secrets = concat(
    [{ name = "DATABASE_URL", valueFrom = var.database_url_secret_arn }],
    var.anthropic_secret_arn == "" ? [] : [
      { name = "ANTHROPIC_API_KEY", valueFrom = var.anthropic_secret_arn }
    ],
  )

  # --- Connection pool ----------------------------------------------------
  # db.t3.micro allows ~87 connections. Each task holds up to
  # pool_size + max_overflow, and a rolling deploy runs at 200% — so the peak
  # is double the steady-state count, plus one for a migration task.
  #
  # The failure mode when this is wrong is nasty precisely because the deploy
  # succeeds: ECS reports COMPLETED, the health check passes (it uses one
  # connection), and then real traffic exhausts the pool and every request
  # after that gets "FATAL: remaining connection slots are reserved".
  #
  # scripts/validate-manifest.sh gates the arithmetic so this cannot be
  # miscounted in the manifest.
  #
  # pool_recycle matters as much as the size: RDS closes idle connections and
  # a pooled socket that the server has already dropped fails the NEXT request
  # to borrow it, not the one that idled. Recycling under that window turns an
  # intermittent error into no error.
  db_environment = [
    { name = "DB_POOL_SIZE", value = tostring(var.db_pool_size) },
    { name = "DB_MAX_OVERFLOW", value = tostring(var.db_max_overflow) },
    { name = "DB_POOL_RECYCLE", value = tostring(var.db_pool_recycle_seconds) },
    { name = "DB_POOL_TIMEOUT", value = tostring(var.db_pool_timeout_seconds) },
    # Fail fast rather than hanging a worker on an unreachable database.
    { name = "DB_CONNECT_TIMEOUT", value = "5" },
  ]

  api_environment = concat(
    [
      { name = "GIT_SHA", value = var.image_tag },
      { name = "SERVICE_NAME", value = var.service_key },
      # Same-origin: the browser only ever talks to nginx, which proxies to the
      # API on loopback. CORS is therefore not in the request path at all — the
      # value is set to the public URL only so a misconfiguration surfaces as a
      # CORS error rather than as a silent success.
      { name = "CORS_ORIGINS", value = var.public_url },
    ],
    local.db_environment,
    [for k, v in var.extra_environment : { name = k, value = v }],
  )
}

resource "aws_cloudwatch_log_group" "this" {
  name              = local.log_group_name
  retention_in_days = var.log_retention_days
  tags              = merge(var.tags, { Service = var.service_key })
}

resource "aws_ecs_task_definition" "this" {
  family                   = "${var.name_prefix}-${var.service_key}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory

  execution_role_arn = var.execution_role_arn # ECS agent: pull, log, resolve secrets
  task_role_arn      = var.task_role_arn      # the app's own identity

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = "api"
      image     = "${var.api_image_repository}:${var.image_tag}"
      essential = true

      # No portMappings. Nothing outside the task should reach uvicorn; nginx
      # gets there on loopback because they share a namespace.

      environment = local.api_environment
      secrets     = local.api_secrets

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = local.log_group_name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "api"
        }
      }

      # The container-level health check, distinct from the ALB's.
      #
      # This one hits /health/live (shallow) because it decides whether ECS
      # restarts the container, and a restart cannot fix a database outage.
      # The ALB's check hits /health (deep, database-checking) because it
      # decides whether this task receives traffic — and a task that cannot
      # reach its database should receive none.
      #
      # Using the deep check here too would turn a 30-second RDS blip into a
      # container restart storm.
      healthCheck = {
        command     = ["CMD-SHELL", "python -c \"import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/health/live', timeout=4).status==200 else 1)\" || exit 1"]
        interval    = 30
        timeout     = 5
        retries     = 3
        startPeriod = 30 # create_all + benchmark load on first boot
      }

      # Prevents a runaway container from starving nginx of the task's memory.
      memoryReservation = floor(var.task_memory * 0.6)

      # --- Graceful shutdown, and why these three numbers are related -----
      #
      # On a rollout ECS sends SIGTERM, waits stopTimeout, then SIGKILL.
      # Meanwhile the ALB stops sending new requests and waits
      # deregistration_delay (30s) for in-flight ones to finish.
      #
      # stopTimeout MUST exceed the longest in-flight request or SIGKILL cuts
      # a response mid-write, which the client sees as a connection reset on a
      # deploy that reported success. nginx's proxy_read_timeout is 25s, so
      # nothing upstream can legitimately run longer than that — 30s here
      # gives a 5s margin and still lands inside the ALB's 30s drain.
      #
      # The ordering that matters: ALB stops routing -> in-flight drain ->
      # uvicorn exits -> ECS reaps. Set stopTimeout below the drain window and
      # the container dies while the ALB is still draining into it.
      stopTimeout = 30
    },
    {
      name      = "web"
      image     = "${var.web_image_repository}:${var.image_tag}"
      essential = true

      portMappings = [{
        containerPort = 80
        protocol      = "tcp"
      }]

      # nginx must not start proxying before uvicorn can answer, or the ALB
      # sees 502s from the new task and the circuit breaker trips on a healthy
      # deploy. HEALTHY (not START) is the correct condition here.
      dependsOn = [{
        containerName = "api"
        condition     = "HEALTHY"
      }]

      environment = [
        { name = "GIT_SHA", value = var.image_tag },
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = local.log_group_name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "web"
        }
      }

      # nginx drains after the API does, so it can keep answering until the
      # last proxied request completes. Shorter than the api container's, on
      # purpose: nginx has nothing of its own to finish.
      stopTimeout = 25
    },
  ])

  tags = merge(var.tags, { Service = var.service_key })
}

resource "aws_ecs_service" "this" {
  name            = "${var.name_prefix}-${var.service_key}"
  cluster         = var.cluster_arn
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.desired_count

  # --- Zero-downtime rollout -------------------------------------------
  # minimum_healthy_percent = 100 with maximum_percent = 200 means: never drop
  # below the current capacity, and allow up to double it. With desired_count 1
  # that is "start the new task, wait for it to pass health checks, shift
  # traffic, then stop the old one" — the old version keeps serving the entire
  # time the new one is booting.
  #
  # The default (min 100 / max 200) is correct here and is set explicitly so
  # that the intent is readable rather than inherited.
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  # --- Automatic rollback ----------------------------------------------
  # THIS is the feature. ECS watches the new deployment; if the tasks it starts
  # keep failing their health checks, it declares the deployment failed and —
  # with rollback = true — automatically redeploys the last task definition
  # that reached a steady state. No pipeline logic, no human.
  #
  # This is deliberately NOT hand-rolled. OpsForge Nexus implements this
  # decision logic explicitly, as a state machine, against simulated
  # infrastructure — that project is about the reasoning. Here the platform
  # already provides it correctly, so re-implementing it would be a worse
  # version of a solved problem. Knowing which one to do where is the point.
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  capacity_provider_strategy {
    capacity_provider = var.use_fargate_spot ? "FARGATE_SPOT" : "FARGATE"
    weight            = 1
  }

  network_configuration {
    subnets         = var.subnet_ids
    security_groups = [var.security_group_id]
    # Required in a PUBLIC subnet: the task needs a route to ECR and Secrets
    # Manager, and without a NAT gateway that means its own public IP.
    #
    # In a private subnet it must be false — there is no route to the internet
    # gateway, so a public IP would be an address nothing can reach and the
    # task would fail its first image pull with a timeout rather than an error
    # that says why.
    assign_public_ip = var.assign_public_ip
  }

  load_balancer {
    target_group_arn = var.target_group_arn
    container_name   = "web"
    container_port   = 80
  }

  # The ALB needs a moment after the task is running before its health checks
  # can pass. Without this grace period ECS kills the task as unhealthy while
  # it is still legitimately starting, and the deployment fails in a loop that
  # looks exactly like a broken build.
  health_check_grace_period_seconds = 90

  # Interactive shell into a running task for debugging. See docs/runbook.md.
  enable_execute_command = true

  propagate_tags = "SERVICE"
  tags           = merge(var.tags, { Service = var.service_key })

  lifecycle {
    ignore_changes = [
      # The PIPELINE owns which image is deployed, via `aws ecs update-service`
      # with a new task definition revision. Terraform owns the shape of the
      # infrastructure. Without this, every `terraform apply` after a deploy
      # would helpfully roll the service back to whatever tag was in the
      # tfvars, silently undoing the last deployment.
      task_definition,
      desired_count,
    ]
  }

  depends_on = [aws_cloudwatch_log_group.this]
}
