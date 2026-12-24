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

override_resource {
  target = aws_iam_role.backup
  values = { arn = "arn:aws:iam::123456789012:role/n9-workspace-backup" }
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
      aws_dlm_lifecycle_policy.workspace.state == "ENABLED" &&
      aws_dlm_lifecycle_policy.workspace.policy_details[0].resource_types == tolist(["VOLUME"]) &&
      aws_dlm_lifecycle_policy.workspace.policy_details[0].target_tags == tomap({ Name = "n9-data" }) &&
      aws_ebs_volume.data.tags["Name"] == "n9-data" &&
      alltrue([for t in aws_launch_template.n9.tag_specifications : t.tags["Name"] != "n9-data" if t.resource_type == "volume"])
    )
    error_message = "Protect the workspace even when stopped, without matching disposable root disks."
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
      aws_dlm_lifecycle_policy.workspace.state == "ENABLED" &&
      length(aws_dlm_lifecycle_policy.workspace.policy_details[0].schedule) == 1 &&
      aws_dlm_lifecycle_policy.workspace.policy_details[0].schedule[0].create_rule[0].interval == 24 &&
      aws_dlm_lifecycle_policy.workspace.policy_details[0].schedule[0].retain_rule[0].count == 3
    )
    error_message = "Starting n9 must preserve daily backups with three recovery points."
  }

  assert {
    condition = (
      aws_autoscaling_group.n9.desired_capacity == 1 && aws_autoscaling_group.n9.max_size == 1 &&
      !aws_autoscaling_group.n9.capacity_rebalance &&
      aws_autoscaling_group.n9.mixed_instances_policy[0].launch_template[0].launch_template_specification[0].version == "7" &&
      aws_autoscaling_group.n9.mixed_instances_policy[0].instances_distribution[0].on_demand_base_capacity == 0 &&
      aws_autoscaling_group.n9.mixed_instances_policy[0].instances_distribution[0].on_demand_percentage_above_base_capacity == 0 &&
      aws_autoscaling_group.n9.mixed_instances_policy[0].instances_distribution[0].spot_max_price == "0.22"
    )
    error_message = "Start just one Spot instance on a pinned template, capped at $0.22/h with no On-Demand fallback."
  }

  assert {
    condition = (
      aws_autoscaling_group.n9.mixed_instances_policy[0].instances_distribution[0].spot_allocation_strategy == "capacity-optimized-prioritized" &&
      alltrue([for o in slice(aws_autoscaling_group.n9.mixed_instances_policy[0].launch_template[0].override, 0, 2) : startswith(o.instance_type, "r")])
    )
    error_message = "Prefer the 256 GiB types; the 128 GiB ones are for when the zone has none."
  }
}
