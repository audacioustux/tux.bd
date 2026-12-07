# Cloudflare: each unit's tunnel and name, behind Access, which lets in only
# the developer's service token. As ../../docs/fabric.md, for every node.

data "cloudflare_zone" "domain" {
  filter = { name = var.domain }
}

locals {
  account = data.cloudflare_zone.domain.account.id
  # Each unit's lanes (lanes.json), by UNIT-LANE: a name of its own in Cloudflare,
  # to its own container on the unit, behind the same Access.
  lanes = merge([for unit, lanes in jsondecode(file("${path.module}/lanes.json")) : {
    for lane, l in lanes : "${unit}-${lane}" => { unit = unit, lane = lane, port = l.port, tunnel = "${var.units[unit].tunnel}-${lane}" }
  }]...)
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
    ingress = concat(
      [{ hostname = "${each.value.tunnel}.${var.domain}", service = "ssh://devbox:2222" }],
      [for l in values(local.lanes) : { hostname = "${l.tunnel}.${var.domain}", service = "ssh://${l.lane}:2222" } if l.unit == each.key],
      [{ service = "http_status:404" }],
    )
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

resource "cloudflare_dns_record" "lane" {
  for_each = local.lanes
  zone_id  = data.cloudflare_zone.domain.id
  name     = "${each.value.tunnel}.${var.domain}"
  type     = "CNAME"
  content  = "${cloudflare_zero_trust_tunnel_cloudflared.unit[each.value.unit].id}.cfargotunnel.com"
  proxied  = true
  ttl      = 1
}
resource "cloudflare_zero_trust_access_application" "lane" {
  for_each         = local.lanes
  account_id       = local.account
  name             = each.value.tunnel
  type             = "self_hosted"
  domain           = "${each.value.tunnel}.${var.domain}"
  session_duration = "24h"
  policies         = [{ id = cloudflare_zero_trust_access_policy.pool.id, precedence = 1 }]
}
