# Budget alarms. Created FIRST, before anything billable exists.
#
# This is not defensive documentation — it is the first module in the apply
# order for a reason. The failure mode this prevents is real and common: a
# student leaves a NAT Gateway or an unused ALB running, notices six weeks
# later, and eats a three-figure bill. An email at $5 catches that on day two.
#
# Three thresholds rather than one: $5 says "something is running that you
# forgot about", $10 says "this is now a real cost", $20 says "stop and go
# read the bill". They are absolute dollar budgets, not percentages, because a
# percentage of a small budget is noise.

resource "aws_budgets_budget" "monthly" {
  for_each = { for t in var.thresholds_usd : tostring(t) => t }

  name         = "${var.name_prefix}-monthly-${each.key}usd"
  budget_type  = "COST"
  limit_amount = tostring(each.value)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # ACTUAL: fire when spend has really crossed the line.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.notification_email]
  }

  # FORECASTED: fire when AWS's month-end projection crosses the line, which is
  # typically days earlier. This is the one that actually saves money — by the
  # time ACTUAL fires you have already spent it.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.notification_email]
  }
}

# A zero-spend alarm on the free tier is a different signal: it fires when a
# service that SHOULD be free starts charging, which usually means a free-tier
# allowance ran out (750 RDS hours, 12-month window expiring) rather than that
# something new was created.
resource "aws_budgets_budget" "free_tier_breach" {
  count = var.enable_free_tier_alarm ? 1 : 0

  name         = "${var.name_prefix}-free-tier-breach"
  budget_type  = "COST"
  limit_amount = "1"
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.notification_email]
  }
}

# ---------------------------------------------------------------------------
# Cost Anomaly Detection.
#
# The budgets above are thresholds. This is a baseline. AWS models the normal
# daily spend of the account and reports departures from it, which catches the
# failure the thresholds miss: something expensive created early in the month,
# while the running total is still well under $5.
#
# The service itself is not billed.
# ---------------------------------------------------------------------------

resource "aws_ce_anomaly_monitor" "this" {
  count = var.enable_cost_anomaly_detection ? 1 : 0

  name = "${var.name_prefix}-anomaly-monitor"
  # DIMENSIONAL on SERVICE rather than a custom monitor over a tag: tags only
  # cover resources this project created, and the bill that hurts is usually
  # something created outside it.
  monitor_type      = "DIMENSIONAL"
  monitor_dimension = "SERVICE"
}

resource "aws_ce_anomaly_subscription" "this" {
  count = var.enable_cost_anomaly_detection ? 1 : 0

  name      = "${var.name_prefix}-anomaly-alerts"
  frequency = "DAILY"

  monitor_arn_list = [aws_ce_anomaly_monitor.this[0].arn]

  subscriber {
    type    = "EMAIL"
    address = var.notification_email
  }

  # Without a threshold every rounding blip is an anomaly and the mail goes to
  # a filter. The expression form is required — the deprecated
  # `threshold` attribute is ignored by newer provider versions.
  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = [tostring(var.anomaly_threshold_usd)]
    }
  }
}
