mock_provider "aws" {
  mock_resource "aws_iam_instance_profile" {
    defaults = { arn = "arn:aws:iam::123456789012:instance-profile/n9" }
  }
  mock_resource "aws_security_group" {
    defaults = { id = "sg-0abcde12345678901" }
  }
  mock_data "aws_ami" {
    defaults = { id = "ami-0123456789abcdef0", root_device_name = "/dev/xvda" }
  }
  mock_resource "aws_ebs_volume" {
    defaults = { id = "vol-0123456789abcdef0" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0", latest_version = 7 }
  }
}

variables {
  account_id = "123456789012"
  admin_key  = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkwHOg7hcvPaEmI0KBA2jy0Wca"
  ami_id     = "ami-0123456789abcdef0"
}

run "provision_without_starting" {
  command = plan

  assert {
    condition = (
      aws_autoscaling_group.n9.desired_capacity == 0 && aws_ebs_volume.data.encrypted &&
      base64decode(aws_launch_template.n9.user_data) == "volume=${output.connection.volume}\n" &&
      output.connection.volume == "vol-0123456789abcdef0"
    )
    error_message = "Provision the encrypted disk while stopped; send only its ID to the guest."
  }

  assert {
    condition = (
      aws_vpc_security_group_egress_rule.ssh[0].referenced_security_group_id == aws_security_group.n9.id &&
      aws_vpc_security_group_egress_rule.ssh[0].from_port == 22 && aws_vpc_security_group_egress_rule.ssh[0].to_port == 22 &&
      aws_vpc_security_group_ingress_rule.ssh.referenced_security_group_id == aws_security_group.endpoint[0].id
    )
    error_message = "A new endpoint must be confined to SSH to n9."
  }
}

run "start_via_existing_endpoint" {
  command = plan
  variables {
    running           = true
    existing_endpoint = { id = "eice-0123456789abcdef0", security_group_id = "sg-0123456789abcdef0" }
  }

  assert {
    condition = (
      length(aws_ec2_instance_connect_endpoint.ssh) == 0 && length(aws_vpc_security_group_egress_rule.ssh) == 0 &&
      output.connection.endpoint == var.existing_endpoint.id &&
      aws_vpc_security_group_ingress_rule.ssh.referenced_security_group_id == var.existing_endpoint.security_group_id
    )
    error_message = "Reuse the selected endpoint without creating another or editing its egress."
  }

  assert {
    condition = (
      aws_autoscaling_group.n9.desired_capacity == 1 && aws_autoscaling_group.n9.max_size == 1 &&
      !aws_autoscaling_group.n9.capacity_rebalance &&
      aws_autoscaling_group.n9.mixed_instances_policy[0].launch_template[0].launch_template_specification[0].version == "7" &&
      aws_autoscaling_group.n9.mixed_instances_policy[0].instances_distribution[0].on_demand_base_capacity == 0 &&
      aws_autoscaling_group.n9.mixed_instances_policy[0].instances_distribution[0].on_demand_percentage_above_base_capacity == 0 &&
      aws_autoscaling_group.n9.mixed_instances_policy[0].instances_distribution[0].spot_max_price == "0.14"
    )
    error_message = "Start just one Spot instance on a pinned template, capped at $0.14/h with no On-Demand fallback."
  }
}
