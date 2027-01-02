# VAY-1363: switch the old booking system off, reversibly. When true, its five services run no tasks and
# its addresses answer a fixed page instead of a bare load-balancer error. Services, images, target groups,
# DNS, secrets and databases all stay, so setting it back to false brings everything back within minutes.
# docs/legacy-switch-off.md lists what must be done first and how to undo it.
variable "legacy_system_switched_off" {
  description = "Run the five old-system services at 0 tasks and answer their addresses with a 'closed' response."
  type        = bool
  default     = false
}

locals {
  # Everything answers 503, not 410: browsers and search engines may remember a 410, and this can be undone.
  legacy_closed_page = {
    status_code  = "503"
    content_type = "text/html"
    message_body = "<!doctype html><html lang='en'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>Online booking is closed</title></head><body style='font-family:system-ui,sans-serif;max-width:32rem;margin:15vh auto;padding:0 1rem;text-align:center;color:#222'><h1>Online booking is closed</h1><p>This page no longer takes bookings. Please contact the property directly, also about a booking you already made.</p></body></html>"
  }
  legacy_closed_staff_page = {
    status_code  = "503"
    content_type = "text/html"
    message_body = "<!doctype html><html lang='en'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>This Vayada app is closed</title></head><body style='font-family:system-ui,sans-serif;max-width:32rem;margin:15vh auto;padding:0 1rem;text-align:center;color:#222'><h1>This Vayada app is closed</h1><p>The old Vayada system has been switched off. Questions? <a href='https://vayada.com/contact'>Contact us</a>.</p></body></html>"
  }
  legacy_closed_api = {
    status_code  = "503"
    content_type = "application/json"
    message_body = jsonencode({ detail = "The old Vayada system has been switched off." })
  }

  # The five old services, each with the answer its addresses give once it is off.
  legacy_service_closed_responses = {
    booking-frontend = local.legacy_closed_page
    booking-admin    = local.legacy_closed_staff_page
    pms-frontend     = local.legacy_closed_staff_page
    booking-backend  = local.legacy_closed_api
    pms-backend      = local.legacy_closed_api
  }

  # Load-balancer rule name => the answer that replaces its old service. Empty while the system is on.
  legacy_closed_listener_rules = {
    for name, rule in local.listener_rules : name => local.legacy_service_closed_responses[rule.target_group]
    if var.legacy_system_switched_off && contains(keys(local.legacy_service_closed_responses), try(rule.target_group, "-"))
  }

  # Kalima has a live page on the new system (VAY-2616), so its two old addresses go there instead of the
  # closed page: temporary redirects, ahead of the old rules (50 and 92). Its domain must stay on the old
  # list until it really moves: if the new system verified it, the new page would send guests back to the
  # domain in a loop. Once it leaves that list, this rule drops it and the domain serves the new page itself.
  legacy_kalima_hosts = concat(
    ["kalimahotellombok.booking.vayada.com"],
    [for host in local.legacy_booking_custom_domain_hosts : host if host == "www.kalimalombok.com"],
  )
  legacy_kalima_redirect_rules = {
    for name in ["legacy-kalima-to-new-page"] : name => {
      priority = 47
      hosts    = local.legacy_kalima_hosts
      redirect = { host = "kalima-hotel-lombok.next-booking.vayada.com", path = "/" }
    } if var.legacy_system_switched_off
  }
}
