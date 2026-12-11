# The spot units and all they need, in AWS and Cloudflare (README.md). Run it
# through ./spot.sh (task spot:plan, task spot:apply): its state and the
# secrets in it live outside the repository.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws        = { source = "hashicorp/aws", version = "~> 6.0" }
    cloudflare = { source = "cloudflare/cloudflare", version = "~> 5.0" }
    tls        = { source = "hashicorp/tls", version = "~> 4.0" }
  }
  backend "local" {} # its path from spot.sh
}

provider "aws" {
  region = var.region
  default_tags { tags = { "tux.bd" = "roles/spot" } }
}

provider "cloudflare" {} # CLOUDFLARE_API_TOKEN, from spot.sh

variable "units" {
  description = "The units, by name: the zone each lives in (two, so one short of capacity leaves the other), its tunnel (ssh-<n>, ../../docs/fabric.md), where it needs more than var.disk, its disk; whether it is a group's machine (group.tf), and whether its own instance is kept (the old one of a unit moved to a group, stopped, until instance = false)"
  type        = map(object({ zone = string, tunnel = string, disk = optional(number), group = optional(bool, false), instance = optional(bool, true) }))
  default = {
    # Room for its project's Rust builds beside the gates that need 18 GiB free (2026-12-08).
    n7 = { zone = "ap-south-1b", tunnel = "ssh-8", disk = 120 }
    # Room for several projects' trees and shells at once (it filled at 64, 2026-12-08).
    # A group's machine since 2026-12-11: m8g.2xlarge alone had no spot capacity in
    # 1c; its old instance (n8-old) stays, stopped, as the way back for a week.
    n8 = { zone = "ap-south-1c", tunnel = "ssh-9", disk = 100, group = true }
  }
  validation {
    condition     = alltrue([for u in values(var.units) : u.group || u.instance])
    error_message = "A unit is a group's machine, or has its own instance, or both while it moves."
  }
}

variable "region" {
  description = "Mumbai: the cheapest spot prices for these, and near"
  type        = string
  default     = "ap-south-1"
}

variable "type" {
  description = "8 Graviton4 cores and 32 GiB, as guest.conf expects"
  type        = string
  default     = "m8g.2xlarge"
}

variable "disk" {
  description = "GiB, paid for while stopped too"
  type        = number
  default     = 64
}

variable "revision" {
  description = "The commit of this repository on GitHub that a new unit's first start builds (spot.sh: origin/main)"
  type        = string
}

variable "domain" {
  description = "The Cloudflare zone the units' names are in"
  type        = string
  default     = "audacioustux.com"
}

variable "admin_key" {
  description = "The public key for root on the units' hosts (spot.sh: ~/.ssh/spot_admin.pub)"
  type        = string
}

variable "alert_email" {
  description = "Where the budget's warnings go (spot.sh: from ~/.config/tux.bd/spot.env, not git)"
  type        = string
}

variable "budget" {
  description = "USD a month: past half of it, all of it, or a forecast of all of it, a warning; nothing stops"
  type        = number
  default     = 75
}

output "units" {
  description = "Each unit's instance, name in Cloudflare and devbox host key: what place.sh gives the developer"
  value = { for name, u in var.units : name => {
    instance = u.group ? null : aws_instance.unit[name].id
    group    = u.group ? aws_autoscaling_group.unit[name].name : null
    volume   = u.group ? aws_ebs_volume.unit[name].id : null
    old      = u.group && u.instance ? aws_instance.unit[name].id : null
    hostname = cloudflare_zero_trust_access_application.unit[name].domain
    host_key = trimspace(tls_private_key.devbox[name].public_key_openssh)
    lanes = { for k, l in local.lanes : l.lane => {
      hostname = cloudflare_zero_trust_access_application.lane[k].domain
      port     = l.port
    } if l.unit == name }
  } }
}

output "region" {
  value = var.region
}

output "pool_access" {
  description = "The service token the developer's forwards show Access"
  sensitive   = true
  value       = { id = cloudflare_zero_trust_access_service_token.pool.client_id, secret = cloudflare_zero_trust_access_service_token.pool.client_secret }
}

output "wake_key" {
  description = "A key that may start the units and do nothing else"
  sensitive   = true
  value       = { id = aws_iam_access_key.wake.id, secret = aws_iam_access_key.wake.secret }
}
