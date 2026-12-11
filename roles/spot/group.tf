# Units that are an Auto Scaling group's machine (../../docs/plan-stable-spot.md,
# step 2; group.nix): any Graviton type with spot capacity in the unit's zone,
# booted from an image of the unit's system (spot.sh image), with what makes it
# the unit (Docker's data, its identity) on a volume of its own. AWS ends a
# machine it takes back and the group starts another, which takes the volume.

locals {
  groups = { for k, u in var.units : k => u if u.group }
  # The old instance of a unit being moved stays, stopped, as the way back.
  instances = { for k, u in var.units : k => u if u.instance }
}

data "aws_caller_identity" "me" {}

# The newest image of the unit's system (spot.sh image).
data "aws_ami" "unit" {
  count       = length(local.groups) > 0 ? 1 : 0
  owners      = ["self"]
  most_recent = true
  filter {
    name   = "name"
    values = ["tux-unit-*"]
  }
  filter {
    name   = "tag:tux.bd"
    values = ["roles/spot"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

# The unit: Docker's data and its identity, on a file system labelled `unit`
# (spot.sh migrate fills it). Never destroyed by a plan.
resource "aws_ebs_volume" "unit" {
  for_each          = local.groups
  availability_zone = each.value.zone
  type              = "gp3"
  size              = coalesce(each.value.disk, var.disk)
  encrypted         = true
  tags              = { Name = "${each.key}-unit", unit = each.key }
  lifecycle {
    prevent_destroy = true
  }
}

# A machine may attach its unit's volume, and end itself with the group's size
# lowered (spot-end); nothing else. Not from the devbox: the metadata service is
# one hop away, and the devbox has no route out but its proxy.
resource "aws_iam_role" "unit" {
  for_each = local.groups
  name     = "spot-${each.key}"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "ec2.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy" "unit" {
  for_each = local.groups
  name     = "be-the-unit"
  role     = aws_iam_role.unit[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "ec2:AttachVolume", Resource = aws_ebs_volume.unit[each.key].arn },
      {
        Effect    = "Allow", Action = "ec2:AttachVolume"
        Resource  = "arn:aws:ec2:${var.region}:${data.aws_caller_identity.me.account_id}:instance/*"
        Condition = { StringEquals = { "aws:ResourceTag/unit" = each.key } }
      },
      { Effect = "Allow", Action = "ec2:DescribeVolumes", Resource = "*" },
      { Effect = "Allow", Action = "autoscaling:TerminateInstanceInAutoScalingGroup", Resource = aws_autoscaling_group.unit[each.key].arn },
    ]
  })
}

resource "aws_iam_instance_profile" "unit" {
  for_each = local.groups
  name     = "spot-${each.key}"
  role     = aws_iam_role.unit[each.key].name
}

resource "aws_launch_template" "unit" {
  for_each                             = local.groups
  name                                 = "spot-${each.key}"
  image_id                             = data.aws_ami.unit[0].id
  key_name                             = aws_key_pair.admin.key_name
  instance_initiated_shutdown_behavior = "terminate" # a stopped machine would hold the volume
  update_default_version               = true
  # Which unit it is; no secrets (the tunnel's token is on the volume).
  user_data = base64encode("node=${each.key}\nvolume=${aws_ebs_volume.unit[each.key].id}\n")

  iam_instance_profile {
    arn = aws_iam_instance_profile.unit[each.key].arn
  }
  network_interfaces {
    associate_public_ip_address = true # for its way out; nothing listens on it
    security_groups             = [aws_security_group.unit.id]
    delete_on_termination       = true
  }
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  block_device_mappings {
    device_name = data.aws_ami.unit[0].root_device_name
    ebs {
      volume_type           = "gp3"
      volume_size           = 16
      encrypted             = true
      delete_on_termination = true
    }
  }
  tag_specifications {
    resource_type = "instance"
    tags          = { Name = each.key, unit = each.key, "tux.bd" = "roles/spot" }
  }
  tag_specifications {
    resource_type = "volume"
    tags          = { Name = "${each.key}-root", "tux.bd" = "roles/spot" }
  }
}

# Size 0 or 1: `remote`'s wake sets 1, the machine ends itself with 0. Any of the
# Graviton types that fit guest.conf, spot only, in the unit's zone; a machine
# AWS takes back is replaced while the size is 1. No capacity rebalancing: it
# starts the replacement while the old machine still holds the volume.
resource "aws_autoscaling_group" "unit" {
  for_each                  = local.groups
  name                      = "spot-${each.key}"
  min_size                  = 0
  max_size                  = 1
  desired_capacity          = 0
  vpc_zone_identifier       = [data.aws_subnet.unit[each.key].id]
  capacity_rebalance        = false
  health_check_type         = "EC2"
  health_check_grace_period = 300

  mixed_instances_policy {
    instances_distribution {
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = 0
      spot_allocation_strategy                 = "price-capacity-optimized"
    }
    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.unit[each.key].id
        version            = "$Latest"
      }
      override {
        instance_requirements {
          vcpu_count {
            min = 8
            max = 8 # the size guest.conf is made for; more would cost more for nothing
          }
          memory_mib {
            min = 32768
            max = 65536
          }
          cpu_manufacturers     = ["amazon-web-services"]
          burstable_performance = "excluded"
          instance_generations  = ["current"]
          accelerator_count {
            max = 0
          }
          # At most 20% over the cheapest such type's spot price at the time
          # (2026-12-11: m8g.2xlarge's in 1c, $0.1026/h, so $0.123/h).
          spot_max_price_percentage_over_lowest_price = 20
        }
      }
    }
  }

  tag {
    key                 = "tux.bd"
    value               = "roles/spot"
    propagate_at_launch = false # the template tags its machines
  }

  lifecycle {
    ignore_changes = [desired_capacity] # the wake's and the machine's
  }
}

# Outside the machine, for when what inside should end it cannot: no processor
# use for 45 minutes (idle.sh ends it at 17), or failed status checks for 15 (a
# machine that does not come up, which the group would otherwise replace again
# and again). Either sets the size to 0.
resource "aws_autoscaling_policy" "rest" {
  for_each               = local.groups
  name                   = "rest"
  autoscaling_group_name = aws_autoscaling_group.unit[each.key].name
  policy_type            = "StepScaling"
  adjustment_type        = "ExactCapacity"
  # AWS takes no step without a bound: below the threshold (idle) and at or above
  # it (unwell), both to 0.
  step_adjustment {
    scaling_adjustment          = 0
    metric_interval_upper_bound = 0
  }
  step_adjustment {
    scaling_adjustment          = 0
    metric_interval_lower_bound = 0
  }
}

resource "aws_cloudwatch_metric_alarm" "group_idle" {
  for_each            = local.groups
  alarm_name          = "spot-${each.key}-group-idle"
  alarm_description   = "Rest ${each.key}: next to no processor use for 45 minutes, which idle.sh should have ended at 17"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  dimensions          = { AutoScalingGroupName = aws_autoscaling_group.unit[each.key].name }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 9
  threshold           = 2
  comparison_operator = "LessThanThreshold"
  alarm_actions       = [aws_autoscaling_policy.rest[each.key].arn]
  treat_missing_data  = "notBreaching"
}

resource "aws_cloudwatch_metric_alarm" "group_unwell" {
  for_each            = local.groups
  alarm_name          = "spot-${each.key}-group-unwell"
  alarm_description   = "Rest ${each.key}: its machines have failed their status checks for 15 minutes"
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed"
  dimensions          = { AutoScalingGroupName = aws_autoscaling_group.unit[each.key].name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  alarm_actions       = [aws_autoscaling_policy.rest[each.key].arn]
  treat_missing_data  = "notBreaching"
}
