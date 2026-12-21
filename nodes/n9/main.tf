terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "local" {}
}

provider "aws" {
  region              = "eu-north-1"
  allowed_account_ids = [var.account_id]
  default_tags { tags = { "tux.bd" = "nodes/n9" } }
}

variable "account_id" {
  type     = string
  nullable = false
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "Supply the expected 12-digit AWS account ID."
  }
}

variable "admin_key" {
  description = "SSH public key for root, independent of the data volume"
  type        = string
  nullable    = false
}

variable "ami_id" {
  type     = string
  nullable = false
  validation {
    condition     = can(regex("^ami-[0-9a-f]{17}$", var.ami_id))
    error_message = "Pin one n9 AMI by ID, not an image pattern."
  }
}

variable "running" {
  type     = bool
  default  = false
  nullable = false
}

variable "existing_endpoint" {
  description = "Existing Instance Connect Endpoint and its SSH security group, verified before planning; null creates both"
  type        = object({ id = string, security_group_id = string })
  default     = null
}

output "connection" {
  value = {
    group    = aws_autoscaling_group.n9.name
    volume   = aws_ebs_volume.data.id
    endpoint = var.existing_endpoint == null ? aws_ec2_instance_connect_endpoint.ssh[0].id : var.existing_endpoint.id
    subnet   = data.aws_subnet.n9.id
  }
}
