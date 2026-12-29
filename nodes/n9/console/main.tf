terraform {
  required_version = ">= 1.10"
  required_providers {
    cloudflare = { source = "cloudflare/cloudflare", version = "~> 5.0" }
  }
  backend "local" {}
}

variable "owner" {
  type     = string
  nullable = false
}

variable "viewer" {
  type     = string
  nullable = false
}

variable "owner_also" {
  description = "Further exact emails allowed to the owner console, but not to Orca"
  type        = list(string)
  default     = []
  nullable    = false
}

variable "team_name" {
  description = "The team's prefix at cloudflareaccess.com"
  type        = string
  nullable    = false
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]+$", var.team_name))
    error_message = "Use the team slug, not a URL."
  }
}

variable "publish" {
  description = "Create DNS only after verifying the private origins and Access configuration"
  type        = bool
  default     = false
}

data "cloudflare_zone" "domain" {
  filter = { name = "audacioustux.com" }
}

locals {
  account = data.cloudflare_zone.domain.account.id
  consoles = {
    owner  = { host = "n9.audacioustux.com", emails = tolist(concat([var.owner], var.owner_also)), service = "unix:/run/n9-owner-gateway/http.sock" }
    viewer = { host = "tickify-n9.audacioustux.com", emails = tolist([var.viewer]), service = "unix:/run/n9-viewer-gateway/http.sock" }
    # Desktop pairs with the server through a local cloudflared access tcp listener.
    orca = { host = "orca.audacioustux.com", emails = tolist([var.owner]), service = "tcp://127.0.0.1:6768" }
  }
}

resource "cloudflare_zero_trust_access_application" "console" {
  for_each                   = local.consoles
  account_id                 = local.account
  name                       = "n9-${each.key}"
  type                       = "self_hosted"
  domain                     = each.value.host
  session_duration           = "4h"
  http_only_cookie_attribute = true
  policies = [{
    name       = "n9-${each.key}"
    decision   = "allow"
    precedence = 1
    include    = [for email in each.value.emails : { email = { email = email } }]
  }]
  lifecycle {
    precondition {
      condition     = lower(trimspace(var.owner)) != lower(trimspace(var.viewer)) && alltrue([for email in flatten([for c in values(local.consoles) : c.emails]) : can(regex("^[^@\\s]+@[^@\\s]+$", email))])
      error_message = "Provide distinct exact email addresses for the owner and project viewer."
    }
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "console" {
  account_id = local.account
  name       = "n9-console"
  config_src = "cloudflare"
}

# The connector must check the right application's JWT before forwarding even a WebSocket upgrade.
resource "cloudflare_zero_trust_tunnel_cloudflared_config" "console" {
  account_id = local.account
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.console.id
  config = {
    ingress = concat([for role, c in local.consoles : {
      hostname = c.host
      service  = c.service
      origin_request = {
        access = {
          required  = true
          team_name = var.team_name
          aud_tag   = [cloudflare_zero_trust_access_application.console[role].aud]
        }
      }
    }], [{ service = "http_status:404" }])
  }
}

resource "cloudflare_dns_record" "console" {
  for_each   = var.publish ? local.consoles : {}
  depends_on = [cloudflare_zero_trust_tunnel_cloudflared_config.console]
  zone_id    = data.cloudflare_zone.domain.id
  name       = each.value.host
  type       = "CNAME"
  content    = "${cloudflare_zero_trust_tunnel_cloudflared.console.id}.cfargotunnel.com"
  proxied    = true
  ttl        = 1
}

# Fetch the connector credential separately; keep it out of the state and plans.
output "tunnel" {
  value = { account = local.account, id = cloudflare_zero_trust_tunnel_cloudflared.console.id }
}
