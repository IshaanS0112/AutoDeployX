# VPC with PUBLIC SUBNETS ONLY.
#
# The production-correct pattern is private subnets for the tasks and the
# database, with a NAT Gateway so tasks can still reach ECR and Secrets
# Manager. A NAT Gateway costs ~$32/month plus data processing, every month,
# whether or not anything is deployed behind it — more than the rest of this
# stack combined.
#
# So: public subnets, tasks with public IPs, and security groups doing the
# isolation work instead of network topology. The database is reachable only
# from the task security group and one operator CIDR; nothing else in the world
# can open a connection to it. This is a deliberate, documented cost tradeoff,
# not an oversight — see docs/cost-breakdown.md and the README's honest-
# limitations table.
#
# The alternative that keeps private subnets without NAT is VPC interface
# endpoints for ECR/Logs/SecretsManager, at ~$7/month each × 5 endpoints.
# Also more than the whole rest of the stack.

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  # Two AZs: an ALB requires subnets in at least two, and RDS needs a subnet
  # group spanning two even for a single-AZ instance.
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true # required for RDS endpoint resolution

  tags = merge(var.tags, { Name = "${var.name_prefix}-vpc" })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = merge(var.tags, { Name = "${var.name_prefix}-igw" })
}

resource "aws_subnet" "public" {
  for_each = { for idx, az in local.azs : az => idx }

  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, each.value)

  # Tasks need a public IP to reach ECR and Secrets Manager without a NAT.
  map_public_ip_on_launch = true

  tags = merge(var.tags, { Name = "${var.name_prefix}-public-${each.key}" })
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  tags = merge(var.tags, { Name = "${var.name_prefix}-public-rt" })
}

resource "aws_route_table_association" "public" {
  for_each = aws_subnet.public

  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

# --- Security groups -------------------------------------------------------
# Three groups, chained. Each one references the previous by ID rather than by
# CIDR, so the rule reads "traffic from the load balancer" rather than "traffic
# from 10.0.0.0/16" — it stays correct if the address plan changes, and it is
# self-documenting in the console.

resource "aws_security_group" "alb" {
  name        = "${var.name_prefix}-alb"
  description = "ALB: accepts public HTTP on the service listener ports"
  vpc_id      = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-alb" })
}

resource "aws_vpc_security_group_ingress_rule" "alb_listener" {
  for_each = toset([for p in var.alb_listener_ports : tostring(p)])

  security_group_id = aws_security_group.alb.id
  description       = "Public HTTP on listener port ${each.key}"
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = tonumber(each.key)
  to_port           = tonumber(each.key)
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "alb_all" {
  security_group_id = aws_security_group.alb.id
  description       = "ALB to targets"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_security_group" "tasks" {
  name        = "${var.name_prefix}-tasks"
  description = "ECS tasks: accept traffic ONLY from the ALB"
  vpc_id      = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-tasks" })
}

resource "aws_vpc_security_group_ingress_rule" "tasks_from_alb" {
  security_group_id            = aws_security_group.tasks.id
  description                  = "nginx port, from the ALB security group only"
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = var.task_ingress_port
  to_port                      = var.task_ingress_port
  ip_protocol                  = "tcp"
}

# Deliberately absent: any rule opening the API port (8000). Containers in one
# ECS task share a network namespace, so nginx reaches uvicorn on loopback and
# the API is not addressable from outside the task at all.

resource "aws_vpc_security_group_egress_rule" "tasks_all" {
  security_group_id = aws_security_group.tasks.id
  description       = "Outbound: ECR, Secrets Manager, CloudWatch, RDS, Anthropic API"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_security_group" "rds" {
  name        = "${var.name_prefix}-rds"
  description = "RDS: accept 5432 from the task SG and the operator only"
  vpc_id      = aws_vpc.this.id

  tags = merge(var.tags, { Name = "${var.name_prefix}-rds" })
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_tasks" {
  security_group_id            = aws_security_group.rds.id
  description                  = "Postgres from the ECS tasks"
  referenced_security_group_id = aws_security_group.tasks.id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_operator" {
  security_group_id = aws_security_group.rds.id
  description       = "Postgres from the operator, for the one-time database bootstrap"
  cidr_ipv4         = var.operator_cidr
  from_port         = 5432
  to_port           = 5432
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "rds_all" {
  security_group_id = aws_security_group.rds.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
