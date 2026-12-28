data "aws_ami" "n9" {
  owners     = ["self"]
  name_regex = "^tux-n9-[0-9a-f]{40}$"

  filter {
    name   = "image-id"
    values = [var.ami_id]
  }
  filter {
    name   = "tag:tux.bd"
    values = ["nodes/n9"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
  filter {
    name   = "architecture"
    values = ["arm64"]
  }
  filter {
    name   = "boot-mode"
    values = ["uefi"]
  }
  filter {
    name   = "root-device-name"
    values = ["/dev/xvda"]
  }
}

resource "aws_key_pair" "admin" {
  key_name   = "n9-admin"
  public_key = var.admin_key
}

resource "aws_launch_template" "n9" {
  name                                 = "n9-host"
  image_id                             = data.aws_ami.n9.id
  key_name                             = aws_key_pair.admin.key_name
  instance_initiated_shutdown_behavior = "terminate"
  user_data                            = base64encode("volume=${aws_ebs_volume.data.id}\n")

  iam_instance_profile {
    arn = aws_iam_instance_profile.n9.arn
  }
  network_interfaces {
    associate_public_ip_address = true # outbound internet; SSH only via the endpoint
    security_groups             = [aws_security_group.n9.id]
    delete_on_termination       = true
  }
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    http_protocol_ipv6          = "disabled"
  }
  block_device_mappings {
    device_name = data.aws_ami.n9.root_device_name
    ebs {
      volume_type           = "gp3"
      volume_size           = 64
      encrypted             = true
      delete_on_termination = true
    }
  }
  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "n9", "tux.bd" = "nodes/n9" }
  }
  tag_specifications {
    resource_type = "volume"
    tags          = { Name = "n9-root", "tux.bd" = "nodes/n9" }
  }
}

resource "aws_autoscaling_group" "n9" {
  depends_on          = [aws_iam_role_policy.attach, aws_vpc_security_group_egress_rule.out]
  name                = "n9"
  vpc_zone_identifier = [data.aws_subnet.n9.id]
  min_size            = 0
  max_size            = 1
  desired_capacity    = var.running ? 1 : 0
  capacity_rebalance  = false # no preemptive replacement while the disk is attached

  mixed_instances_policy {
    instances_distribution {
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = 0
      spot_allocation_strategy                 = "capacity-optimized-prioritized"
      spot_max_price                           = "0.22"
    }
    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.n9.id
        version            = aws_launch_template.n9.latest_version # next launch only, no refresh
      }
      # In order of preference; AWS follows it where capacity allows. The first
      # four have 32 cores; the m6 types have 128 GiB instead of 256. On 24
      # December the zone ran out of both r types and n9 stayed down.
      override { instance_type = "r6g.8xlarge" }
      override { instance_type = "r7g.8xlarge" }
      override { instance_type = "m6g.8xlarge" }
      override { instance_type = "m6gd.8xlarge" }
      # On 28 December (UTC) AWS took n9 back nine times. Asked for alone that
      # night, r6g, r7g and m6g.8xlarge each scored 1 of 10 for Spot placement in
      # this zone and these three scored 3, all below the price cap. A score is
      # no promise of a longer life: judge by how long instances last. 48 cores
      # with 96 GiB, then 16 cores with 128 GiB.
      override { instance_type = "c6g.12xlarge" }
      override { instance_type = "r8g.4xlarge" }
      override { instance_type = "r7gd.4xlarge" }
    }
  }

  tag {
    key                 = "tux.bd"
    value               = "nodes/n9"
    propagate_at_launch = false
  }
}
