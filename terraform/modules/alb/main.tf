# One Application Load Balancer fronting every service.
#
# Routing is per-LISTENER-PORT, not per-path: :80 -> FinSight, :8080 ->
# StrategySphere. Both are single-page apps that assume they are served from
# the root of their origin, and an ALB can redirect but cannot rewrite a path
# prefix — so path-based routing would mean rebuilding each frontend with a
# Vite `base` and re-pointing every asset URL. Host-based routing
# (finsight.example.com) is the correct answer and needs a domain; that is the
# documented V2 step, and the only thing standing between here and it is a
# Route 53 hosted zone plus an ACM certificate.
#
# Extra listeners are free. ALB pricing is per load-balancer-hour plus LCUs, so
# running two services behind one ALB costs the same as running one — which is
# why there is one ALB and not two.

resource "aws_lb" "this" {
  name               = "${var.name_prefix}-alb"
  load_balancer_type = "application"
  internal           = false
  security_groups    = [var.security_group_id]
  subnets            = var.subnet_ids

  # 30s: longer than any request these APIs make (the LLM narration call is
  # capped at 30s in app config but runs in-request), short enough that a hung
  # upstream frees the connection instead of accumulating.
  idle_timeout = 30

  # False so `terraform destroy` works unattended. Production: true.
  enable_deletion_protection = false

  # Drops requests with header names ALB and the backend would parse
  # differently — the request-smuggling class of bug. Free, and off by default.
  drop_invalid_header_fields = true

  tags = merge(var.tags, { Name = "${var.name_prefix}-alb" })
}

resource "aws_lb_target_group" "this" {
  for_each = var.services

  # ALB target group names are capped at 32 characters and
  # "autodeployx-production-strategysphere" is 37. Truncating from the right
  # would collide across services if two shared a 32-char prefix; hashing the
  # full name into the suffix keeps it unique and stable across applies.
  name        = "${substr("${var.name_prefix}-${each.key}", 0, 24)}-${substr(md5("${var.name_prefix}-${each.key}"), 0, 6)}"
  port        = var.target_port
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip" # required for awsvpc / Fargate — targets are ENIs, not instances

  health_check {
    enabled = true
    # /api/health, not /. Hitting nginx's static root proves only that nginx is
    # up; this path goes through the proxy to uvicorn to the database. A task
    # whose database connection is gone is not healthy, and this is what makes
    # ECS notice.
    path                = each.value.health_path
    protocol            = "HTTP"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2 # 2 × 15s = healthy ~30s after the app answers
    unhealthy_threshold = 3 # 3 × 15s = removed ~45s after it stops
  }

  # 30s instead of the 300s default. This is the drain time before a stopping
  # task's target is fully deregistered; 300s makes every deploy and every
  # teardown five minutes slower for no benefit at this request volume.
  deregistration_delay = 30

  # Sticky sessions deliberately off. Both APIs are stateless; enabling
  # stickiness would mask a session-affinity bug rather than reveal it.
  stickiness {
    enabled = false
    type    = "lb_cookie"
  }

  tags = merge(var.tags, { Name = "${var.name_prefix}-${each.key}", Service = each.key })

  # No create_before_destroy here, deliberately. It is the usual advice for a
  # target group, because a listener forwards to one and it cannot be deleted
  # while that reference exists — but create_before_destroy with an explicit
  # `name` fails on replacement anyway, since the new one would need the same
  # name as the one still standing. The alternatives are `name_prefix` (capped
  # at 6 characters, so the names stop being readable) or accepting a brief
  # outage on replacement.
  #
  # Nothing in this project's lifecycle replaces a target group: only a change
  # to port, protocol, vpc_id or target_type does, and all four are fixed.
  # Readable names win. If that ever stops being true, switch to name_prefix.
}

resource "aws_lb_listener" "this" {
  for_each = var.services

  load_balancer_arn = aws_lb.this.arn
  port              = each.value.listener_port
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this[each.key].arn
  }

  tags = merge(var.tags, { Service = each.key })
}

# NOTE ON HTTPS: there is no :443 listener because that needs an ACM
# certificate, which needs a domain you control. Everything here is plain HTTP
# over the public internet. That is stated in the README rather than glossed
# over. Adding TLS is one aws_acm_certificate, one validation record, one extra
# listener, and a redirect action on :80 — the shape of the change is small,
# the prerequisite (a domain) is what is missing.
