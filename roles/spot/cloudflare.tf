# Cloudflare: each unit's tunnel and name, behind Access, which lets in only
# the developer's service token. As ../../docs/fabric.md, for every node.

data "cloudflare_zone" "domain" {
  filter = { name = var.domain }
}

locals {
  account = data.cloudflare_zone.domain.account.id
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "unit" {
  for_each   = var.units
  account_id = local.account
  name       = each.value.tunnel
  config_src = "cloudflare"
}

# Reaches the unit only in its user data.
data "cloudflare_zero_trust_tunnel_cloudflared_token" "unit" {
  for_each   = var.units
  account_id = local.account
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.unit[each.key].id
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "unit" {
  for_each   = var.units
  account_id = local.account
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.unit[each.key].id
  config = {
    ingress = [
      { hostname = "${each.value.tunnel}.${var.domain}", service = "ssh://devbox:2222" },
      { service = "http_status:404" },
    ]
  }
}

resource "cloudflare_dns_record" "unit" {
  for_each = var.units
  zone_id  = data.cloudflare_zone.domain.id
  name     = "${each.value.tunnel}.${var.domain}"
  type     = "CNAME"
  content  = "${cloudflare_zero_trust_tunnel_cloudflared.unit[each.key].id}.cfargotunnel.com"
  proxied  = true
  ttl      = 1
}

resource "cloudflare_zero_trust_access_service_token" "pool" {
  account_id = local.account
  name       = "pool from dev"
  duration   = "forever" # one that lapses would leave the units unreachable, and woken for nothing
}

resource "cloudflare_zero_trust_access_policy" "pool" {
  account_id = local.account
  name       = "pool from dev"
  decision   = "non_identity"
  include    = [{ service_token = { token_id = cloudflare_zero_trust_access_service_token.pool.id } }]
}

resource "cloudflare_zero_trust_access_application" "unit" {
  for_each         = var.units
  account_id       = local.account
  name             = each.value.tunnel
  type             = "self_hosted"
  domain           = "${each.value.tunnel}.${var.domain}"
  session_duration = "24h"
  policies         = [{ id = cloudflare_zero_trust_access_policy.pool.id, precedence = 1 }]
}
