# AWS: the region's defaults, a budget, and the units with the little they need.

# Every new disk encrypted; the metadata service only with a token, and only
# one hop away, so not from a container.
resource "aws_ebs_encryption_by_default" "on" {
  enabled = true
}

resource "aws_ec2_instance_metadata_defaults" "strict" {
  http_tokens                 = "required"
  http_put_response_hop_limit = 1
}

resource "aws_budgets_budget" "month" {
  name         = "tux.bd"
  budget_type  = "COST"
  limit_amount = tostring(var.budget)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  dynamic "notification" {
    for_each = { half = ["ACTUAL", 50], all = ["ACTUAL", 100], forecast = ["FORECASTED", 100] }
    content {
      comparison_operator        = "GREATER_THAN"
      notification_type          = notification.value[0]
      threshold                  = notification.value[1]
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = [var.alert_email]
    }
  }
}

# The stock NixOS image; a unit's first start makes it ours (user-data.sh).
data "aws_ami" "nixos" {
  owners      = ["427812963091"] # NixOS
  most_recent = true
  filter {
    name   = "name"
    values = ["nixos/26.05*"]
  }
  filter {
    name   = "architecture"
    values = ["arm64"]
  }
}

data "aws_subnet" "unit" {
  for_each          = var.units
  availability_zone = each.value.zone
  default_for_az    = true
}

locals {
  vpc = one(distinct([for s in data.aws_subnet.unit : s.vpc_id]))
}

# Out to anywhere (its tunnel, GitHub, registries); in, only the owner's ssh
# through the Instance Connect Endpoint below. Everything else reaches a unit
# through its tunnel.
resource "aws_security_group" "unit" {
  name        = "spot-unit"
  description = "Spot units: out anywhere; in only ssh from the Instance Connect Endpoint"
  vpc_id      = local.vpc
}

resource "aws_vpc_security_group_egress_rule" "unit_out" {
  security_group_id = aws_security_group.unit.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "unit_admin" {
  security_group_id            = aws_security_group.unit.id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
  referenced_security_group_id = aws_security_group.admin.id
}

resource "aws_security_group" "admin" {
  name        = "spot-admin"
  description = "The Instance Connect Endpoint: ssh to the units, nothing else"
  vpc_id      = local.vpc
}

resource "aws_vpc_security_group_egress_rule" "admin_ssh" {
  security_group_id            = aws_security_group.admin.id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
  referenced_security_group_id = aws_security_group.unit.id
}

# The owner's way to a unit's host (task spot:ssh): no public port, no charge.
resource "aws_ec2_instance_connect_endpoint" "admin" {
  subnet_id          = data.aws_subnet.unit[sort(keys(var.units))[0]].id
  security_group_ids = [aws_security_group.admin.id]
  preserve_client_ip = false
}

resource "aws_key_pair" "admin" {
  key_name   = "spot-admin"
  public_key = var.admin_key
}

# Each devbox's ssh host key, known to the developer before the unit first starts.
resource "tls_private_key" "devbox" {
  for_each  = var.units
  algorithm = "ED25519"
}

# A persistent spot request that stops, not ends, the machine: its disk, and
# with it the built devbox and the projects' caches, outlive each stop. The
# unit stops itself when idle (idle.sh); `remote` starts it (place.sh).
resource "aws_instance" "unit" {
  for_each                    = local.instances
  ami                         = data.aws_ami.nixos.id
  instance_type               = var.type
  subnet_id                   = data.aws_subnet.unit[each.key].id
  vpc_security_group_ids      = [aws_security_group.unit.id]
  key_name                    = aws_key_pair.admin.key_name
  associate_public_ip_address = true # for its way out; nothing listens on it
  # A poweroff from inside stops it: AWS's default, and what the units launch
  # with (checked 2026-12-07). Not set here: the provider then sets it again
  # after launch, which AWS refuses for spot instances (UnsupportedOperation).

  instance_market_options {
    market_type = "spot"
    spot_options {
      spot_instance_type             = "persistent"
      instance_interruption_behavior = "stop"
    }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = coalesce(each.value.disk, var.disk) # grown in place; the file system follows at the next start
    encrypted   = true
  }

  user_data = templatefile("${path.module}/user-data.sh", {
    node         = each.key
    revision     = var.revision
    tunnel_token = data.cloudflare_zero_trust_tunnel_cloudflared_token.unit[each.key].token
    host_key     = tls_private_key.devbox[each.key].private_key_openssh
  })

  # A unit moved to its group (group.tf) keeps this, stopped, as the way back.
  tags = { Name = each.value.group ? "${each.key}-old" : each.key }

  # A newer stock image or commit is for new units only (README.md, Updates). A
  # stopped unit has no public address to read back, which must not replace it.
  lifecycle {
    ignore_changes = [ami, user_data, associate_public_ip_address]
  }
}

# Outside the machine, for when what inside should stop it cannot: a system
# that does not come up, or a stock one whose first start never began.
resource "aws_iam_service_linked_role" "alarms" {
  aws_service_name = "events.amazonaws.com" # lets CloudWatch stop instances; the account had none (2026-12-06)
}

resource "aws_cloudwatch_metric_alarm" "unwell" {
  for_each            = local.instances
  alarm_name          = "spot-${each.key}-unwell"
  alarm_description   = "Stop ${each.key}: it has failed its status checks for 15 minutes"
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed"
  dimensions          = { InstanceId = aws_instance.unit[each.key].id }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  alarm_actions       = ["arn:aws:automate:${var.region}:ec2:stop"]
  treat_missing_data  = "notBreaching" # back to OK while stopped, so it can act again
  depends_on          = [aws_iam_service_linked_role.alarms]
}

resource "aws_cloudwatch_metric_alarm" "idle" {
  for_each            = local.instances
  alarm_name          = "spot-${each.key}-idle"
  alarm_description   = "Stop ${each.key}: next to no processor use for 45 minutes, which idle.sh should have stopped at 17"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  dimensions          = { InstanceId = aws_instance.unit[each.key].id }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 9
  threshold           = 2
  comparison_operator = "LessThanThreshold"
  alarm_actions       = ["arn:aws:automate:${var.region}:ec2:stop"]
  treat_missing_data  = "notBreaching"
  depends_on          = [aws_iam_service_linked_role.alarms]
}

# What `remote` wakes a unit with.
resource "aws_iam_user" "wake" {
  name = "spot-wake"
}

# It may start the units that are their own machine, and set the size of those
# that are a group's (and read how that went); 0 too, which cannot be ruled out.
resource "aws_iam_user_policy" "wake" {
  name = "start-the-units"
  user = aws_iam_user.wake.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [for arns in [[for k, u in aws_instance.unit : u.arn if !var.units[k].group]] : { Effect = "Allow", Action = "ec2:StartInstances", Resource = arns } if length(arns) > 0],
      [for g in aws_autoscaling_group.unit : { Effect = "Allow", Action = "autoscaling:SetDesiredCapacity", Resource = g.arn }],
      [for read in [["autoscaling:DescribeScalingActivities", "autoscaling:DescribeAutoScalingGroups"]] : { Effect = "Allow", Action = read, Resource = "*" } if length(local.groups) > 0],
    )
  })
}

resource "aws_iam_access_key" "wake" {
  user = aws_iam_user.wake.name
}
