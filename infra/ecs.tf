locals {
  auth_gateway_contracts_raw = jsondecode(file("${path.module}/auth-gateways.json"))
  auth_gateway_contracts = tomap({
    for contract in local.auth_gateway_contracts_raw : tostring(contract.service) => {
      public_origin   = try(tostring(contract.public_origin), "")
      surface         = try(tostring(contract.surface), "")
      upstream_origin = try(tostring(contract.upstream_origin), "")
    }
  })
  auth_gateway_public_origins_by_surface = tomap({
    for contract in values(local.auth_gateway_contracts) : contract.surface => contract.public_origin
  })
  auth_gateway_upstream_origin = one(toset([
    for contract in values(local.auth_gateway_contracts) : contract.upstream_origin
  ]))
  auth_first_party_surfaces = join(",", keys(local.auth_gateway_public_origins_by_surface))
  next_frontend_origins = concat(
    [local.auth_gateway_upstream_origin, "https://next-booking.vayada.com"],
    [for contract in local.auth_gateway_contracts_raw : tostring(contract.public_origin)],
  )
  next_frontend_allowed_origins = join(",", local.next_frontend_origins)
  # VAY-2271: next-affiliate-dashboard and next-marketplace-frontend left the contract
  # (the Marketplace and affiliate portals are switched off); apps/api treats their
  # AUTH_*_ORIGIN settings as optional since the A1 release.
  auth_gateway_expected_public_origins = {
    next-booking-admin     = "https://next-booking-admin.vayada.com"
    next-marketplace-admin = "https://next-admin.vayada.com"
    next-pms-frontend      = "https://next-pms.vayada.com"
  }
  auth_gateway_enabled_services                 = toset(keys(local.auth_gateway_expected_public_origins))
  auth_gateway_public_origin_environment_name   = "AUTH_PUBLIC_ORIGIN"
  auth_gateway_upstream_origin_environment_name = "AUTH_GATEWAY_UPSTREAM_ORIGIN"
  auth_gateway_reserved_environment_names = toset([
    local.auth_gateway_public_origin_environment_name,
    local.auth_gateway_upstream_origin_environment_name,
  ])
  auth_gateway_allowed_upstream_origins = toset([
    "https://next-api.vayada.com",
  ])

  base_services = {
    booking-backend = {
      name           = "vayada-booking-backend"
      container_port = 8001
      cpu            = 256
      memory         = 512
      desired_count  = var.legacy_booking_api_desired_count
      health_check   = "/health"
      log_group      = "/ecs/vayada-booking-backend"
      environment = [
        { name = "CORS_ORIGINS", value = "https://admin.booking.vayada.com,https://admin.vayada.com,https://pms.vayada.com" },
        { name = "CORS_ORIGIN_REGEX", value = ".*" },
        { name = "API_PORT", value = "8001" },
        { name = "CLOUDFLARE_ZONE_ID", value = var.cloudflare_zone_id },
        { name = "FRONTEND_URL", value = "https://admin.booking.vayada.com" },
        { name = "EMAIL_ENABLED", value = "true" },
        { name = "EMAIL_SERVICE_PROVIDER", value = "smtp" },
        { name = "EMAIL_FROM_ADDRESS", value = "noreply@vayada.com" },
        { name = "EMAIL_FROM_NAME", value = "vayada" },
        { name = "SMTP_HOST", value = "email-smtp.eu-west-1.amazonaws.com" },
        { name = "SMTP_PORT", value = "587" },
        { name = "SMTP_USE_TLS", value = "true" },
        { name = "ENVIRONMENT", value = "production" },
        { name = "DEBUG", value = "false" },
      ]
      secrets = [
        { name = "DATABASE_URL", valueFrom = "/vayada/prod/db-booking-url" },
        { name = "AUTH_DATABASE_URL", valueFrom = "/vayada/prod/db-auth-url" },
        { name = "PMS_DATABASE_URL", valueFrom = "/vayada/prod/db-pms-url" },
        { name = "JWT_SECRET_KEY", valueFrom = "/vayada/prod/jwt-secret-key" },
        { name = "CLOUDFLARE_API_TOKEN", valueFrom = "/vayada/prod/cloudflare-api-token" },
        { name = "SMTP_USER", valueFrom = "/vayada/prod/smtp-username" },
        { name = "SMTP_PASSWORD", valueFrom = "/vayada/prod/smtp-password" },
      ]
    }
    booking-frontend = {
      name           = "vayada-booking-frontend"
      container_port = 3002
      cpu            = 256
      memory         = 512
      health_check   = "/en"
      log_group      = "/ecs/vayada-booking-frontend"
      environment = [
        { name = "NEXT_PUBLIC_API_URL", value = "https://booking-api.vayada.com" },
        { name = "NEXT_PUBLIC_BOOKING_WEB_API_URL", value = "https://booking-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_API_URL", value = "https://pms-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_URL", value = "https://pms-api.vayada.com" },
        { name = "NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY", value = var.stripe_publishable_key },
      ]
      secrets = []
    }
    booking-admin = {
      name           = "vayada-booking-admin"
      container_port = 3003
      cpu            = 256
      memory         = 512
      health_check   = "/"
      log_group      = "/ecs/vayada-booking-admin"
      environment = [
        { name = "NEXT_PUBLIC_API_URL", value = "https://booking-api.vayada.com" },
        { name = "NEXT_PUBLIC_AUTH_API_URL", value = "https://booking-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_URL", value = "https://pms-api.vayada.com" },
      ]
      secrets = []
    }
    pms-backend = {
      name           = "vayada-pms-backend"
      container_port = 8002
      cpu            = 256
      memory         = 512
      desired_count  = var.legacy_pms_api_desired_count
      health_check   = "/health"
      log_group      = "/ecs/vayada-pms-backend"
      environment = concat([
        { name = "CORS_ORIGINS", value = "https://pms.vayada.com,https://admin.booking.vayada.com,https://admin.vayada.com" },
        { name = "CORS_ORIGIN_REGEX", value = ".*" },
        { name = "API_PORT", value = "8002" },
        { name = "AWS_REGION", value = var.aws_region },
        { name = "S3_BUCKET_NAME", value = "vayada-uploads-prod" },
        { name = "SMTP_HOST", value = "email-smtp.eu-west-1.amazonaws.com" },
        { name = "SMTP_PORT", value = "587" },
        { name = "SMTP_FROM", value = "noreply@vayada.com" },
        { name = "STRIPE_PLATFORM_ACCOUNT_ID", value = var.stripe_platform_account_id },
        { name = "BOOKING_ENGINE_API_URL", value = "https://booking-api.vayada.com" },
        { name = "CHANNEX_API_BASE_URL", value = "https://app.channex.io" },
        { name = "ENVIRONMENT", value = "production" },
        { name = "DEBUG", value = "false" },
      ], local.legacy_pms_freeze_environment)
      secrets = [
        { name = "DATABASE_URL", valueFrom = "/vayada/prod/db-pms-url" },
        { name = "AUTH_DATABASE_URL", valueFrom = "/vayada/prod/db-auth-url" },
        # Booking-engine DB is read by the PMS backend for:
        #  - multi-hotel ID mapping (dashboard + booking-engine cross-DB joins)
        #  - currency sync during payment settings updates
        #  - room-creation fallback when PMS payment settings don't exist yet
        { name = "BOOKING_ENGINE_DATABASE_URL", valueFrom = "/vayada/prod/db-booking-url" },
        { name = "JWT_SECRET_KEY", valueFrom = "/vayada/prod/jwt-secret-key" },
        { name = "SMTP_USERNAME", valueFrom = "/vayada/prod/smtp-username" },
        { name = "SMTP_PASSWORD", valueFrom = "/vayada/prod/smtp-password" },
        { name = "STRIPE_SECRET_KEY", valueFrom = "/vayada/prod/stripe-secret-key" },
        { name = "STRIPE_WEBHOOK_SECRET", valueFrom = "/vayada/prod/stripe-webhook-secret" },
        { name = "STRIPE_CONNECT_WEBHOOK_SECRET", valueFrom = "/vayada/prod/stripe-connect-webhook-secret" },
        { name = "CHANNEX_API_KEY", valueFrom = "/vayada/prod/channex-api-key" },
        { name = "ANTHROPIC_API_KEY", valueFrom = "/vayada/prod/anthropic-api-key" },
        { name = "FIRECRAWL_API_KEY", valueFrom = "/vayada/prod/firecrawl-api-key" },
      ]
    }
    pms-frontend = {
      name           = "vayada-pms-frontend"
      container_port = 3004
      cpu            = 256
      memory         = 512
      health_check   = "/"
      log_group      = "/ecs/vayada-pms-frontend"
      environment = [
        { name = "NEXT_PUBLIC_AUTH_API_URL", value = "https://booking-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_API_URL", value = "https://pms-api.vayada.com" },
      ]
      secrets = []
    }
  }

  staging_pms_service = var.enable_staging_pms_runtime ? {
    staging-pms-backend = {
      name           = "vayada-staging-pms-backend"
      container_port = 8002
      cpu            = 256
      memory         = 512
      task_role_arn  = null
      health_check   = "/health"
      log_group      = "/ecs/vayada-staging-pms-backend"
      environment = [
        { name = "CORS_ORIGINS", value = "https://staging-pms-api.vayada.com" },
        { name = "CORS_ORIGIN_REGEX", value = "" },
        { name = "API_PORT", value = "8002" },
        { name = "AWS_REGION", value = var.aws_region },
        { name = "S3_BUCKET_NAME", value = "vayada-staging-pms-noop" },
        { name = "SMTP_HOST", value = "127.0.0.1" },
        { name = "SMTP_PORT", value = "1025" },
        { name = "SMTP_FROM", value = "noreply@staging.vayada.com" },
        { name = "STRIPE_PLATFORM_ACCOUNT_ID", value = "acct_staging_noop" },
        { name = "BOOKING_ENGINE_API_URL", value = "http://127.0.0.1:9" },
        { name = "CHANNEX_API_BASE_URL", value = "https://example.invalid" },
        { name = "ENVIRONMENT", value = "staging" },
        { name = "DEBUG", value = "false" },
        { name = "PMS_SCHEDULER_ENABLED", value = "false" },
        { name = "PMS_LEGACY_WEBHOOK_MODE", value = "ack_only_with_receipt" },
        { name = "PMS_LEGACY_STRIPE_WEBHOOK_MODE", value = "ack_only_with_receipt" },
        { name = "PMS_LEGACY_XENDIT_WEBHOOK_MODE", value = "ack_only_with_receipt" },
        { name = "PMS_LEGACY_CHANNEX_WEBHOOK_MODE", value = "ack_only_with_receipt" },
        { name = "CHANNEX_ADMIN_DEFAULT_MODE", value = "disabled" },
        { name = "FINANCE_XENDIT_PAYOUT_RECONCILIATION_LEGACY_MODE", value = "disabled" },
      ]
      secrets = [
        { name = "DATABASE_URL", valueFrom = "/vayada/staging/pms-database-url" },
        { name = "AUTH_DATABASE_URL", valueFrom = "/vayada/staging/pms-auth-database-url" },
        { name = "BOOKING_ENGINE_DATABASE_URL", valueFrom = "/vayada/staging/pms-booking-engine-database-url" },
        { name = "JWT_SECRET_KEY", valueFrom = "/vayada/staging/pms-jwt-secret-key" },
        { name = "SMTP_USERNAME", valueFrom = "/vayada/staging/pms-smtp-username" },
        { name = "SMTP_PASSWORD", valueFrom = "/vayada/staging/pms-smtp-password" },
        { name = "STRIPE_SECRET_KEY", valueFrom = "/vayada/staging/pms-stripe-secret-key" },
        { name = "STRIPE_WEBHOOK_SECRET", valueFrom = "/vayada/staging/pms-stripe-webhook-secret" },
        { name = "CHANNEX_API_KEY", valueFrom = "/vayada/staging/pms-channex-api-key" },
        { name = "ANTHROPIC_API_KEY", valueFrom = "/vayada/staging/pms-anthropic-api-key" },
        { name = "FIRECRAWL_API_KEY", valueFrom = "/vayada/staging/pms-firecrawl-api-key" },
      ]
    }
  } : {}

  # VAY-2515: Next.js's standalone server keeps an idle keep-alive connection for Node's 5 s
  # default, but the load balancer reuses idle connections for up to 60 s (its idle timeout). A
  # request sent just as the server closes one gets the load balancer's 502. 65 s outlasts it.
  next_web_server_environment = [
    { name = "KEEP_ALIVE_TIMEOUT", value = "65000" },
  ]

  next_services = {
    next-target-backend = {
      name           = "vayada-next-api"
      container_port = 8003
      cpu            = 512
      memory         = 1024
      task_role_arn  = aws_iam_role.next_api_media.arn
      health_check   = "/health"
      # VAY-2084: startup waits up to 120s for the database before migrating; don't let ALB
      # health checks replace a task that is still waiting.
      health_check_grace_period_seconds = 180
      log_group                         = "/ecs/vayada-next-api"
      # VAY-2539: Concierge's settings come first, empty until it is configured (concierge.tf).
      environment = concat(local.concierge_next_api_environment, [
        { name = "HOST", value = "0.0.0.0" },
        { name = "PORT", value = "8003" },
        { name = "NODE_ENV", value = "production" },
        { name = "ENVIRONMENT", value = "production" },
        { name = "AWS_REGION", value = var.aws_region },
        { name = "FINANCE_BANK_TRANSFER_KMS_CURRENT_KEY_ARN", value = local.finance_bank_transfer_kms_current_key_arn },
        { name = "FINANCE_BANK_TRANSFER_KMS_ALLOWED_KEY_ARNS", value = join(",", local.finance_bank_transfer_kms_allowed_key_arns) },
        { name = "FINANCE_FOLIO_RECIPIENT_KMS_CURRENT_KEY_ARN", value = local.finance_folio_recipient_kms_current_key_arn },
        { name = "FINANCE_FOLIO_RECIPIENT_KMS_ALLOWED_KEY_ARNS", value = join(",", local.finance_folio_recipient_kms_allowed_key_arns) },
        { name = "FINANCE_FOLIO_RECIPIENT_KMS_FINGERPRINT_KEY_ARN", value = local.finance_folio_recipient_fingerprint_current_key_arn },
        { name = "PLATFORM_MEDIA_BUCKET", value = aws_s3_bucket.private_profile_media.id },
        { name = "PLATFORM_MEDIA_CDN_BASE_URL", value = local.private_profile_media_cdn_base_url },
        { name = "PLATFORM_MEDIA_CDN_ORIGIN_HOST", value = aws_s3_bucket.private_profile_media.bucket_regional_domain_name },
        { name = "PLATFORM_MEDIA_PUBLIC_PATH_PREFIX", value = "media" },
        { name = "PLATFORM_MEDIA_PUBLIC_CACHE_CONTROL", value = "public, max-age=31536000, immutable" },
        { name = "PLATFORM_MEDIA_PRIVATE_DOWNLOAD_TTL_SECONDS", value = "300" },
        { name = "PLATFORM_MEDIA_PRIVATE_DOWNLOAD_MAX_TTL_SECONDS", value = "900" },
        # VAY-2272: deleted public media is also cleared from the images.vayada.com cache.
        { name = "PLATFORM_MEDIA_CDN_DISTRIBUTION_ID", value = aws_cloudfront_distribution.private_profile_media.id },
        { name = "PLATFORM_MEDIA_RETIRED_PURGE_ENABLED", value = tostring(var.platform_media_retired_purge_enabled) },
        { name = "STRIPE_WEBHOOK_INTAKE_MODE", value = "mutating" },
        { name = "XENDIT_WEBHOOK_INTAKE_MODE", value = "observe_only" },
        { name = "CHANNEX_WEBHOOK_INTAKE_MODE", value = "observe_only" },
        { name = "CHANNEX_REVIEW_WEBHOOK_INTAKE_MODE", value = "mutating" },
        # VAY-2302: browser origins for /api/identity privacy requests (was MARKETPLACE_DISCOVERY_ALLOWED_ORIGINS).
        { name = "IDENTITY_PRIVACY_ALLOWED_ORIGINS", value = local.next_frontend_allowed_origins },
        # VAY-2286: the vayada.com contact form posts to POST /api/contact; only that route
        # answers this origin (no credentials, not in AUTH_ALLOWED_ORIGINS).
        { name = "CONTACT_INTAKE_ALLOWED_ORIGINS", value = "https://vayada.com" },
        # VAY-2504: AI_SPEND_ALERT_USD ($50 to begin with, Flamur's decision on 2026-11-22); the address
        # is in the secrets below (VAY-2693). AI_DEFAULT_MONTHLY_BUDGET_USD stays unset: a hotel gets no
        # AI until staff set its budget.
        { name = "AI_SPEND_ALERT_USD", value = "50" },
        { name = "PMS_OPERATIONS_ALLOWED_ORIGINS", value = local.next_frontend_allowed_origins },
        { name = "PUBLIC_HOTEL_PROFILE_SOURCE", value = "active_publication" },
        { name = "BOOKING_DOMAIN_RESOLUTION_SOURCE", value = "target" },
        { name = "PUBLIC_BOOKABILITY_SOURCE", value = "target" },
        { name = "BOOKING_SETTINGS_SOURCE", value = "target" },
        { name = "BOOKING_RESERVATIONS_SOURCE", value = "target" },
        { name = "PMS_OPERATIONS_SOURCE", value = "target" },
        { name = "CHANNEX_API_BASE_URL", value = "https://app.channex.io" },
        { name = "AIRBNB_IMPORT_ENABLED", value = "true" },
        # VAY-2262: the Airbnb connect/return pages live in Booking Admin now.
        { name = "AIRBNB_IMPORT_CALLBACK_ORIGIN", value = "https://next-booking-admin.vayada.com" },
        # VAY-2055: only the connection (enable) capability may run here, with the
        # dedicated worker credential; every other durable capability stays paused.
        # VAY-2108: the claimed scope adds booking sync for owned, claimed hotels; its
        # booking_ari stage adds ARI and provisioning for them, always together.
        { name = "PMS_CHANNEX_WORKER_ENABLED", value = tostring(var.channex_connection_worker_enabled) },
        { name = "PMS_CHANNEX_CONNECTION_MODE", value = var.channex_connection_worker_enabled ? "mutating" : "observe_only" },
        { name = "PMS_CHANNEX_PROVISIONING_MODE", value = var.channex_claimed_scope == "booking_ari" ? "mutating" : "observe_only" },
        { name = "PMS_CHANNEX_ARI_SYNC_MODE", value = var.channex_claimed_scope == "booking_ari" ? "mutating" : "observe_only" },
        { name = "PMS_CHANNEX_BOOKING_SYNC_MODE", value = var.channex_claimed_scope == "off" ? "observe_only" : "mutating" },
        { name = "PMS_CHANNEX_MARKUPS_MODE", value = "observe_only" },
        { name = "PMS_CHANNEX_MESSAGING_MODE", value = "observe_only" },
        { name = "PMS_CHANNEX_REVIEWS_MODE", value = "mutating" },
        { name = "PMS_ROOM_TYPE_DELETE_CLEANUP_PROPERTY_IDS", value = join(",", var.pms_room_type_delete_cleanup_property_ids) },
        # VAY-2247 switch-on, step 1: the server's first run and, with it, the setup checklist API.
        # Booking Admin's ONBOARDING_V2_ENABLED follows in its own apply once this is live (runbook).
        { name = "HOTEL_FIRST_RUN_ENABLED", value = "true" },
        { name = "FINANCE_SOURCE", value = "target" },
        { name = "BOOKING_CHECKOUT_COMMAND_SOURCE", value = "target" },
        { name = "BOOKING_WEB_EVENT_SINK", value = "target" },
        { name = "BOOKING_WEB_LEGACY_CHECKOUT_COMMAND_PROXY_ENABLED", value = "false" },
        # VAY-1543: card payment for public pricing-v2 bookings (instant, full prepayment on the
        # hotel's connected Stripe account). Flip only with Flamur's go, after VAY-2088 is live.
        { name = "REPLACEMENT_PRICING_CARD_ACCEPTANCE_ENABLED", value = "true" },
        # VAY-2139: bank transfer for public pricing-v2 bookings. The guest pays the hotel within 48 h
        # and the hotel marks it received in the PMS. PayPal stays off: since app #3949 it also needs
        # REPLACEMENT_PRICING_PAYPAL_ACCEPTANCE_ENABLED, which stays unset.
        { name = "REPLACEMENT_PRICING_MANUAL_PAYMENT_ACCEPTANCE_ENABLED", value = "true" },
        # VAY-2099: "hotel confirms each booking" (request mode) for public pricing-v2 bookings. Every
        # hotel set to request mode takes requests: rooms held 24 h, the hotel accepts or rejects in
        # PMS, unanswered requests expire; a card request is authorised and captured on accept.
        # Removing this line stops new requests only; pending ones can still be answered or expire.
        { name = "REPLACEMENT_PRICING_REQUEST_ACCEPTANCE_ENABLED", value = "true" },
        # VAY-2680: the guest's "Booking confirmed" email in the language of the booking page they booked
        # on (saved with each booking since 2026-12-14). On since Flamur's yes (decision 302); removing
        # this line sends every guest the English email again.
        { name = "GUEST_EMAIL_LANGUAGES_ENABLED", value = "true" },
        # VAY-2442: vayada Payment, guest card payments on Vayada's own Stripe account, paid out to the
        # hotel's bank. On since Flamur's go on 2026-11-03, only for var.vayada_payment_property_ids
        # (infra/vayada_payment.tf). Hotels on var.vayada_payment_live_property_ids take real money
        # with the live keys, every other hotel uses the test keys.
        { name = "VAYADA_PAYMENT_ENABLED", value = "true" },
        { name = "VAYADA_PAYMENT_PROPERTY_IDS", value = join(",", var.vayada_payment_property_ids) },
        { name = "VAYADA_PAYMENT_LIVE_PROPERTY_IDS", value = join(",", var.vayada_payment_live_property_ids) },
        { name = "VAYADA_PAYMENT_TEST_PROPERTY_IDS", value = join(",", sort(tolist(local.vayada_payment_test_property_ids))) },
        { name = "VAYADA_PAYMENT_STOPPED_PROPERTY_IDS", value = join(",", var.vayada_payment_stopped_property_ids) },
        { name = "BOOKING_HOST_BASE", value = "https://next-booking.vayada.com" },
        # VAY-2568: hotels' own booking domains are Cloudflare for SaaS custom hostnames on the
        # vayada.com zone; Booking Admin's domain check finds or creates them (token below).
        { name = "CLOUDFLARE_ZONE_ID", value = var.cloudflare_zone_id },
        # VAY-2579: the hotel domains the ALB still sends to the OLD booking frontend; next-api never
        # verifies them (a verified domain becomes the new page's address). "none" when there are none.
        { name = "BOOKING_CUSTOM_DOMAIN_OLD_FRONTEND_HOSTS", value = length(local.legacy_booking_custom_domain_hosts) > 0 ? join(",", sort(local.legacy_booking_custom_domain_hosts)) : "none" },
        { name = "BOOKING_EMAIL_FROM", value = "Vayada Bookings <bookings@vayada.com>" },
        { name = "WORKOS_AUDIENCE", value = var.workos_audience },
        { name = "WORKOS_ISSUER", value = var.workos_issuer },
        { name = "WORKOS_JWKS_URL", value = var.workos_jwks_url },
        { name = "AUTH_CALLBACK_URL", value = "https://next-api.vayada.com/auth/workos/callback" },
        { name = "AUTH_SUCCESS_URL", value = "https://next-admin.vayada.com/dashboard" },
        { name = "FINANCE_EXPENSE_WORKER_ENABLED", value = "false" },
        { name = "FINANCE_EXPENSE_WORKER_PROPERTY_ID", value = var.finance_expense_worker_property_id },
        { name = "FINANCE_EXPORT_WORKER_ENABLED", value = tostring(var.finance_export_worker_enabled) },
        { name = "FINANCE_EXPORT_WORKER_ACCEPTED_AFTER", value = var.finance_export_worker_accepted_after },
        { name = "FINANCE_EXPORT_WORKER_PROPERTY_ID", value = var.finance_export_worker_property_id },
        { name = "AUTH_LOGOUT_URL", value = "https://next-admin.vayada.com/login" },
        { name = "AUTH_ALLOWED_ORIGINS", value = local.next_frontend_allowed_origins },
        { name = "AUTH_FIRST_PARTY_SURFACES", value = local.auth_first_party_surfaces },
        { name = "AUTH_COMPATIBILITY_CALLBACK_ORIGIN", value = local.auth_gateway_upstream_origin },
        { name = "AUTH_PLATFORM_ADMIN_ORIGIN", value = local.auth_gateway_public_origins_by_surface["platform-admin"] },
        { name = "AUTH_BOOKING_ADMIN_ORIGIN", value = local.auth_gateway_public_origins_by_surface["booking-admin"] },
        { name = "AUTH_PMS_WEB_ORIGIN", value = local.auth_gateway_public_origins_by_surface["pms-web"] },
        { name = "AUTH_COOKIE_DOMAIN", value = ".vayada.com" },
        { name = "AUTH_COOKIE_SECURE", value = "true" },
        { name = "AUTH_PMS_WEB_SUCCESS_URL", value = "https://next-pms.vayada.com/dashboard" },
        { name = "AUTH_PMS_WEB_LOGOUT_URL", value = "https://next-pms.vayada.com/login" },
        # VAY-2515: AI apps (Claude, ChatGPT, Codex) connect at https://mcp.vayada.com/mcp (DNS and the
        # MCP-only listener rules: cloudflare.tf, alb.tf). These two mount /mcp and its sign-in metadata;
        # tokens come from the production AuthKit domain. Tools still answer only for accounts staff list
        # in Vayada Admin > AI budgets (platform.ai_switches), and only after a person said Yes on the PMS
        # connect page. Removing both lines turns /mcp off again.
        { name = "MCP_RESOURCE_URL", value = "https://mcp.vayada.com/mcp" },
        { name = "MCP_AUTHORIZATION_SERVER", value = "https://promising-palace-70.authkit.app" },
        # VAY-2528: AI changes (Ask first). Starts the Yes/No routes behind the PMS one-tap page, the
        # one executor and its recovery job (VAY-2524). An AI may ask for a change only where staff
        # list the account under "AI changes" in Vayada Admin > AI budgets (platform.ai_switches, off
        # for every account by default), and only the person's Yes on the PMS page makes it.
        # Removing this line turns AI changes off again: waiting changes can then not be answered.
        { name = "AI_CHANGES_ENABLED", value = "true" },
        { name = "AUTH_BOOKING_ADMIN_SUCCESS_URL", value = "https://next-booking-admin.vayada.com/dashboard" },
        { name = "AUTH_BOOKING_ADMIN_LOGOUT_URL", value = "https://next-booking-admin.vayada.com/login" },
        ], var.channex_claimed_scope == "off" ? [] : [
        { name = "PMS_CHANNEX_SCOPE", value = "claimed" },
        { name = "PMS_CHANNEX_OWNED_PROPERTY_IDS", value = join(",", var.channex_owned_property_ids) },
        { name = "CHANNEX_ADMIN_MANUAL_BOOKING_SYNC_MODE", value = "target-owned" },
        { name = "PMS_CHANNEX_OFFER_ARI_DELIVERY_ENABLED", value = tostring(var.channex_offer_ari_delivery_enabled) },
        # VAY-2565: only while a hotel is listed, so an empty list leaves the task definition as it is.
        ], length(var.channex_availability_batch_property_ids) == 0 ? [] : [
        { name = "PMS_CHANNEX_AVAILABILITY_BATCH_PROPERTY_IDS", value = join(",", var.channex_availability_batch_property_ids) },
        # VAY-2605: Booking.com and Airbnb messages in the PMS Inbox; each list only while it names a hotel.
        ], length(var.channex_message_property_ids) == 0 ? [] : [
        { name = "PMS_CHANNEX_MESSAGE_PROPERTY_IDS", value = join(",", var.channex_message_property_ids) },
        ], length(var.channex_message_reply_property_ids) == 0 ? [] : [
        { name = "PMS_CHANNEX_MESSAGE_REPLY_PROPERTY_IDS", value = join(",", var.channex_message_reply_property_ids) },
        # VAY-2654: ownership from claims; "list" leaves the task definition as it is.
        ], var.channex_claimed_scope == "off" || var.channex_claimed_ownership == "list" ? [] : [
        { name = "PMS_CHANNEX_OWNERSHIP", value = "claims" },
        # VAY-2656: self-serve set-up for the pilot hotels; off leaves the task definition as it is.
        ], !var.channex_self_serve ? [] : [
        { name = "PMS_CHANNEX_SELF_SERVE", value = "true" },
        ], !var.channex_self_serve || length(var.channex_self_serve_property_ids) == 0 ? [] : [
        { name = "PMS_CHANNEX_SELF_SERVE_PROPERTY_IDS", value = join(",", var.channex_self_serve_property_ids) },
        # VAY-2652: every hotel owner instead of the pilot list; off leaves the task definition as it is.
        ], !var.channex_self_serve || !var.channex_self_serve_all_owners ? [] : [
        { name = "PMS_CHANNEX_SELF_SERVE_ALL_OWNERS", value = "true" },
        # VAY-2679: only when switched off; on is the app's default and leaves the task definition as it is.
        ], var.channex_self_serve_batch ? [] : [
        { name = "PMS_CHANNEX_SELF_SERVE_BATCH", value = "false" },
        # VAY-2684: only when it isn't the app's default, so the default leaves the task definition as it is.
        ], var.channex_free_rooms_first == "self_serve" ? [] : [
        { name = "PMS_CHANNEX_FREE_ROOMS_FIRST", value = var.channex_free_rooms_first },
        # VAY-2675: only when switched on, so the default (off) leaves the task definition as it is.
        ], var.channex_offer_auto_update == "off" ? [] : [
        { name = "PMS_CHANNEX_OFFER_AUTO_UPDATE", value = var.channex_offer_auto_update },
      ])
      secrets = concat([
        # VAY-2693: staff addresses, kept out of this public repo. Put into SSM outside Terraform (the
        # values in git history before this stay there). Emailed through the booking email provider
        # (RESEND_API_KEY / BOOKING_EMAIL_FROM):
        # - each contact-form message, Reply-To the visitor (VAY-2286);
        # - the daily card check's differences and the stale-prices alert (VAY-2205, VAY-2088);
        # - once a month, vayada's AI spend passing AI_SPEND_ALERT_USD (VAY-2504).
        { name = "CONTACT_NOTIFICATION_RECIPIENT", valueFrom = "/vayada/prod/contact-notification-recipient" },
        { name = "PRICING_PUBLICATION_FRESHNESS_ALERT_EMAIL", valueFrom = "/vayada/prod/pricing-publication-freshness-alert-email" },
        { name = "AI_SPEND_ALERT_EMAIL", valueFrom = "/vayada/prod/ai-spend-alert-email" },
        { name = "TARGET_DATABASE_URL", valueFrom = "/vayada/prod/target-database-runtime-url" },
        { name = "TARGET_DATABASE_MIGRATION_URL", valueFrom = "/vayada/prod/target-database-url" },
        { name = "CHANNEX_API_KEY", valueFrom = "/vayada/prod/channex-api-key" },
        { name = "CHANNEX_WEBHOOK_SECRET", valueFrom = "/vayada/prod/next-channex-webhook-token" },
        { name = "AUTH_DATABASE_URL", valueFrom = "/vayada/prod/target-database-identity-runtime-url" },
        { name = "STRIPE_SECRET_KEY", valueFrom = "/vayada/prod/stripe-secret-key" },
        { name = "STRIPE_WEBHOOK_SECRET", valueFrom = "/vayada/prod/stripe-webhook-secret" },
        # VAY-2442: vayada Payment's Stripe TEST MODE keys and webhook signing secret. Put into SSM from
        # the Keychain outside Terraform (no value in GitHub secrets or state); all three must exist
        # before this applies, or the new next-api task can't start.
        { name = "VAYADA_PAYMENT_STRIPE_SECRET_KEY", valueFrom = "/vayada/prod/vayada-payment-stripe-test-secret-key" },
        { name = "VAYADA_PAYMENT_STRIPE_PUBLISHABLE_KEY", valueFrom = "/vayada/prod/vayada-payment-stripe-test-publishable-key" },
        { name = "VAYADA_PAYMENT_STRIPE_WEBHOOK_SECRET", valueFrom = "/vayada/prod/vayada-payment-stripe-test-webhook-secret" },
        # VAY-2442: vayada Payment's Stripe LIVE MODE keys (restricted rk_live_ key, pk_live_) and the
        # signing secret of the live endpoint /webhooks/stripe/vayada-payment-live, from the main Vayada
        # Stripe account. Put into SSM from the Keychain the same way; all three must exist before this
        # applies. They take real money only for hotels on var.vayada_payment_live_property_ids.
        { name = "VAYADA_PAYMENT_STRIPE_LIVE_SECRET_KEY", valueFrom = "/vayada/prod/vayada-payment-stripe-live-secret-key" },
        { name = "VAYADA_PAYMENT_STRIPE_LIVE_PUBLISHABLE_KEY", valueFrom = "/vayada/prod/vayada-payment-stripe-live-publishable-key" },
        { name = "VAYADA_PAYMENT_STRIPE_LIVE_WEBHOOK_SECRET", valueFrom = "/vayada/prod/vayada-payment-stripe-live-webhook-secret" },
        { name = "RESEND_API_KEY", valueFrom = "/vayada/prod/resend-api-key" },
        # VAY-2578: next-api's own Cloudflare token, for custom hostnames only (Zone → SSL and
        # Certificates: Edit on vayada.com; no DNS or zone settings). Created by hand in Cloudflare and
        # put into SSM outside Terraform (no value in GitHub secrets or state); it must exist before
        # this applies, or the new next-api task can't start. booking-api and Terraform keep
        # /vayada/prod/cloudflare-api-token.
        { name = "CLOUDFLARE_API_TOKEN", valueFrom = "/vayada/prod/next-api-cloudflare-hostnames-token" },
        # VAY-2579: keys each hotel's custom-domain ownership code (TXT `_vayada.<domain>`). Created by
        # hand (`openssl rand -hex 32` straight into SSM) outside Terraform, like the token above; it
        # must exist before this applies. Never change it: every hotel's code would change with it.
        { name = "BOOKING_CUSTOM_DOMAIN_PROOF_SECRET", valueFrom = "/vayada/prod/next-api-custom-domain-proof-secret" },
        { name = "WORKOS_API_KEY", valueFrom = "/vayada/prod/workos-api-key" },
        { name = "WORKOS_CLIENT_ID", valueFrom = "/vayada/prod/workos-client-id" },
        { name = "WORKOS_WEBHOOK_SECRET", valueFrom = "/vayada/prod/workos-webhook-secret" },
        { name = "AUTH_COOKIE_SECRET", valueFrom = "/vayada/prod/auth-cookie-secret" },
        { name = "AUTH_LEGACY_BOOKING_JWT_SECRET", valueFrom = "/vayada/prod/jwt-secret-key" },
        { name = "AUTH_LEGACY_PMS_JWT_SECRET", valueFrom = "/vayada/prod/jwt-secret-key" },
        # VAY-2438: partner booking updates. Each partner app's webhook signing secret is derived from
        # this key (base64 of 32 random bytes). Written into SSM outside Terraform and never shown; it
        # must exist before this applies (tf-apply checks), or the new next-api task can't start.
        # Changing it changes every partner's signing secret at once.
        { name = "PARTNER_WEBHOOK_SIGNING_KEY", valueFrom = "/vayada/prod/partner-webhook-signing-key" },
        ], var.finance_expense_worker_secret_mapped ? [
        { name = "FINANCE_EXPENSE_WORKER_DATABASE_URL", valueFrom = "/vayada/prod/target-database-finance-expense-worker-url" },
        ] : [], (var.finance_export_worker_secret_mapped || var.finance_export_worker_enabled) ? [
        { name = "FINANCE_EXPORT_WORKER_DATABASE_URL", valueFrom = "/vayada/prod/target-database-finance-export-worker-url" },
        ] : [], (var.channex_connection_worker_secret_mapped || var.channex_connection_worker_enabled) ? [
        { name = "PMS_CHANNEX_MANAGEMENT_DATABASE_URL", valueFrom = "/vayada/prod/target-database-channex-management-worker-url" },
        ] : [], local.resend_receipts_enabled ? [
        { name = "RESEND_WEBHOOK_SECRET", valueFrom = "/vayada/prod/resend-webhook-secret" },
      ] : [], local.concierge_next_api_secrets)
    }
    next-pms-frontend = {
      name           = "vayada-next-pms-frontend"
      container_port = 3004
      cpu            = 256
      memory         = 512
      health_check   = "/"
      log_group      = "/ecs/vayada-next-pms-frontend"
      environment = concat([
        { name = "NEXT_PUBLIC_AUTH_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_OPERATIONS_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_PLATFORM_MEDIA_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_OPERATIONS_READS_ENABLED", value = "true" },
        { name = "NEXT_PUBLIC_AUTHKIT_LOGIN_ENABLED", value = "true" },
        { name = "NEXT_PUBLIC_AUTHKIT_LEGACY_FALLBACK_ENABLED", value = "false" },
        { name = "NEXT_PUBLIC_AUTHKIT_COMPATIBILITY_TOKEN_ENABLED", value = "false" },
      ], local.next_web_server_environment)
      secrets = []
    }
    # VAY-2515 (decision 277): 0.5 vCPU. At 0.25 vCPU a burst of page loads with a cold image cache
    # (after each deploy) held the one task at ~100% CPU, and its server-side fetches to next-api
    # timed out. 1024 MB is the smallest Fargate memory size for 0.5 vCPU.
    next-booking-frontend = {
      name           = "vayada-next-booking-frontend"
      container_port = 3002
      cpu            = 512
      memory         = 1024
      health_check   = "/en"
      log_group      = "/ecs/vayada-next-booking-frontend"
      environment = concat([
        { name = "NEXT_PUBLIC_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_BOOKING_WEB_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY", value = var.stripe_publishable_key },
      ], local.next_web_server_environment)
      secrets = []
    }
    next-booking-admin = {
      name           = "vayada-next-booking-admin"
      container_port = 3003
      cpu            = 256
      memory         = 512
      health_check   = "/"
      log_group      = "/ecs/vayada-next-booking-admin"
      environment = concat([
        # VAY-2262: serves /setup/airbnb-connect and /setup/airbnb-return (moved from marketplace-web).
        { name = "AIRBNB_IMPORT_CALLBACK_ENABLED", value = "true" },
        { name = "NEXT_PUBLIC_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_AUTH_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_AUTHKIT_LOGIN_ENABLED", value = "true" },
        { name = "NEXT_PUBLIC_AUTHKIT_LEGACY_FALLBACK_ENABLED", value = "false" },
        { name = "NEXT_PUBLIC_AUTHKIT_COMPATIBILITY_TOKEN_ENABLED", value = "false" },
        { name = "NEXT_PUBLIC_PLATFORM_MEDIA_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_FRONTEND_URL", value = "https://next-pms.vayada.com" },
        { name = "NEXT_PUBLIC_BOOKING_URL_TEMPLATE", value = "https://{slug}.next-booking.vayada.com" },
        { name = "NEXT_PUBLIC_BOOKING_RESERVATIONS_ENABLED", value = "true" },
        # VAY-2247 switch-on, step 2: /setup opens the new first run (read per request on the server).
        # Needs next-api's HOTEL_FIRST_RUN_ENABLED live first (step 1).
        { name = "ONBOARDING_V2_ENABLED", value = "true" },
      ], local.next_web_server_environment)
      secrets = []
    }
    next-marketplace-admin = {
      name           = "vayada-next-marketplace-admin"
      container_port = 3001
      cpu            = 256
      memory         = 512
      health_check   = "/"
      log_group      = "/ecs/vayada-next-marketplace-admin"
      environment = concat([
        { name = "NEXT_PUBLIC_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_AUTH_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_AUTHKIT_LOGIN_ENABLED", value = "true" },
        { name = "NEXT_PUBLIC_AUTHKIT_LEGACY_FALLBACK_ENABLED", value = "false" },
        { name = "NEXT_PUBLIC_AUTHKIT_COMPATIBILITY_TOKEN_ENABLED", value = "false" },
        { name = "NEXT_PUBLIC_BOOKING_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_PMS_API_URL", value = "https://next-api.vayada.com" },
        { name = "NEXT_PUBLIC_BOOKING_URL_TEMPLATE", value = "https://{slug}.next-booking.vayada.com" },
      ], local.next_web_server_environment)
      secrets = []
    }
  }

  services = merge(local.base_services, local.staging_pms_service, local.next_services)

  # Map from service key to ECR repo name
  ecr_repo_map = {
    "booking-backend"        = "vayada-booking-backend"
    "booking-frontend"       = "vayada-booking-frontend"
    "booking-admin"          = "vayada-booking-admin-frontend"
    "pms-backend"            = "vayada-pms-backend"
    "pms-frontend"           = "vayada-pms-frontend"
    "staging-pms-backend"    = "vayada-pms-backend"
    "next-target-backend"    = "vayada-next-api"
    "next-pms-frontend"      = "vayada-next-pms-frontend"
    "next-booking-frontend"  = "vayada-next-booking-frontend"
    "next-booking-admin"     = "vayada-next-booking-admin-frontend"
    "next-marketplace-admin" = "vayada-next-admin-frontend"
  }
}

resource "aws_ecs_task_definition" "services" {
  for_each = local.services

  family                   = each.value.name
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = each.value.cpu
  memory                   = each.value.memory
  enable_fault_injection   = false
  execution_role_arn       = data.aws_iam_role.ecs_task_execution.arn
  task_role_arn            = try(each.value.task_role_arn, data.aws_iam_role.ecs_task.arn)

  container_definitions = jsonencode([
    merge({
      name      = each.value.name
      image     = "${var.aws_account_id}.dkr.ecr.${var.aws_region}.amazonaws.com/${local.ecr_repo_map[each.key]}:${startswith(each.key, "next-") ? "next-latest" : "latest"}"
      essential = true

      portMappings = [
        {
          containerPort = each.value.container_port
          hostPort      = each.value.container_port
          protocol      = "tcp"
        }
      ]

      environment = concat(contains(local.auth_gateway_enabled_services, each.key) ? concat([
        { name = local.auth_gateway_public_origin_environment_name, value = local.auth_gateway_contracts[each.key].public_origin },
        { name = local.auth_gateway_upstream_origin_environment_name, value = local.auth_gateway_contracts[each.key].upstream_origin },
        ], each.value.environment) : each.value.environment, each.key == "next-target-backend" && var.finance_export_worker_enabled ? [
        { name = "NODE_EXTRA_CA_CERTS", value = "/tmp/finance-export-rds-ca.pem" },
        { name = "FINANCE_EXPORT_RDS_CA", value = file("${path.module}/../rehearsal/rds-ca-rsa2048-g1.pem") },
      ] : [])
      secrets = length(each.value.secrets) > 0 ? concat([
        for s in each.value.secrets : {
          name      = s.name
          valueFrom = "arn:aws:ssm:${var.aws_region}:${var.aws_account_id}:parameter${s.valueFrom}"
        }
      ]) : null

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = each.value.log_group
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ecs"
        }
      }
      }, each.key == "next-target-backend" && var.finance_export_worker_enabled ? {
      command = ["sh", "-c", "umask 077; printf '%s' \"$FINANCE_EXPORT_RDS_CA\" > \"$NODE_EXTRA_CA_CERTS\" && exec ./scripts/start-next-api.sh"]
    } : {})
  ])

  tags = contains(["staging-pms-backend", "next-target-backend"], each.key) ? {} : {
    Service = each.value.name
  }

  lifecycle {
    create_before_destroy = true

    precondition {
      condition = each.key != "next-target-backend" || (
        var.finance_export_worker_enabled ? (
          var.finance_export_worker_property_id == "" &&
          var.finance_export_worker_accepted_after != "" &&
          filesha256("${path.module}/../rehearsal/rds-ca-rsa2048-g1.pem") == "f5c5f92ae025987c76dc49bdb1ace8556fdf332b4788d719a923bc274779d869"
          ) : (
          var.finance_export_worker_accepted_after == "" &&
          var.finance_export_worker_property_id == "" &&
          !var.finance_export_worker_secret_mapped
        )
      )
      error_message = "Ongoing exports require a fixed cutoff, no exact-property scope and the pinned RDS CA; disabled exports must be unmapped."
    }

    precondition {
      condition     = each.key != "next-target-backend" || local.vayada_payment_lists_consistent
      error_message = "VAY-2442: every hotel on vayada_payment_property_ids must be live or one of Vayada's test hotels; a test hotel may never be on an explicit live list; the charge list [\"*\"] needs the live list [\"*\"]; and the live list [\"*\"] needs TEST ONLY Agent pinned as a test hotel (infra/vayada_payment.tf)."
    }

    precondition {
      condition     = each.key != "next-target-backend" || trimspace(var.channex_webhook_secret) != ""
      error_message = "Next review intake requires a non-empty CHANNEX_WEBHOOK_SECRET."
    }

    precondition {
      condition     = each.key != "next-target-backend" || !var.channex_connection_worker_enabled || var.channex_connection_worker_secret_mapped
      error_message = "Channex connection processing requires the dedicated worker secret to be mapped and preflighted first."
    }

    precondition {
      condition     = each.key != "next-target-backend" || var.channex_claimed_scope == "off" || var.channex_connection_worker_enabled
      error_message = "The claimed Channex scope requires the enabled, preflighted connection worker."
    }

    precondition {
      condition     = each.key != "next-target-backend" || var.channex_claimed_ownership == "list" || var.channex_claimed_scope != "off"
      error_message = "VAY-2654: channex_claimed_ownership = claims requires the claimed Channex scope."
    }

    precondition {
      condition = each.key != "next-target-backend" || !var.channex_self_serve || (
        contains(["booking_ari"], var.channex_claimed_scope) && var.channex_claimed_ownership == "claims" &&
        var.channex_connection_worker_enabled
      )
      error_message = "VAY-2656: channex_self_serve requires channex_claimed_scope = booking_ari, channex_claimed_ownership = claims and the connection worker."
    }

    precondition {
      condition     = each.key != "next-target-backend" || var.channex_self_serve || length(var.channex_self_serve_property_ids) == 0
      error_message = "VAY-2656: channex_self_serve_property_ids needs channex_self_serve = true."
    }

    precondition {
      condition = each.key != "next-target-backend" || !var.channex_self_serve_all_owners || (
        var.channex_self_serve && length(var.channex_self_serve_property_ids) == 0
      )
      error_message = "VAY-2652: channex_self_serve_all_owners needs channex_self_serve = true and an empty channex_self_serve_property_ids (the app refuses both)."
    }

    precondition {
      condition = each.key != "next-target-backend" || length(setintersection(
        toset(var.channex_self_serve_property_ids),
        toset(concat(var.channex_owned_property_ids, [
          "17621565-40b5-4ebc-8727-3a301ac947a2", "46906724-72cb-4acf-a2eb-b740a3bdbcf7",
          "65f6b2fc-c783-4963-9d6b-a85f82319769", "8f4c1e47-3de1-4150-8bde-ad031a013842",
        ]))
      )) == 0
      error_message = "VAY-2656: a self-serve pilot hotel is never on channex_owned_property_ids or a reserved staging/test property."
    }

    precondition {
      condition     = each.key != "next-target-backend" || (var.channex_claimed_scope == "off") == (length(var.channex_owned_property_ids) == 0)
      error_message = "The claimed Channex scope needs at least one owned property, and owned properties need the claimed scope."
    }

    precondition {
      condition     = each.key != "next-target-backend" || !var.channex_offer_ari_delivery_enabled || contains(["booking_ari"], var.channex_claimed_scope)
      error_message = "Channex offer ARI delivery requires channex_claimed_scope = booking_ari (a mutating ARI sync)."
    }

    precondition {
      condition = each.key != "next-target-backend" || length(var.channex_availability_batch_property_ids) == 0 || (
        contains(["booking_ari"], var.channex_claimed_scope) &&
        length(setsubtract(toset(var.channex_availability_batch_property_ids), toset(var.channex_owned_property_ids))) == 0
      )
      error_message = "Batched Channex availability lists only owned hotels and requires channex_claimed_scope = booking_ari (a mutating ARI sync)."
    }

    precondition {
      condition     = each.key != "next-target-backend" || length(setsubtract(toset(var.concierge_ai_sorting_property_ids), toset(var.concierge_property_ids))) == 0
      error_message = "VAY-2695: Concierge's AI sorting lists only Concierge hotels (concierge_property_ids)."
    }

    precondition {
      condition = each.key != "next-target-backend" || (
        (length(var.channex_message_property_ids) == 0 || var.channex_claimed_scope != "off") &&
        length(setsubtract(toset(var.channex_message_property_ids), toset(var.channex_owned_property_ids))) == 0 &&
        length(setsubtract(toset(var.channex_message_reply_property_ids), toset(var.channex_message_property_ids))) == 0
      )
      error_message = "VAY-2605: Channex message hotels must be owned hotels under the claimed scope, and reply hotels must be message hotels."
    }

    precondition {
      condition = (
        each.key != "next-target-backend" ||
        (
          length(setsubtract(local.auth_gateway_enabled_services, toset(keys(local.auth_gateway_contracts)))) == 0 &&
          length(setsubtract(toset(keys(local.auth_gateway_contracts)), local.auth_gateway_enabled_services)) == 0 &&
          length(setsubtract(local.auth_gateway_enabled_services, toset(keys(local.next_services)))) == 0
        )
      )
      error_message = "Auth gateway contracts must exactly match enabled services that exist in local.next_services."
    }

    precondition {
      condition = (
        each.key != "next-target-backend" ||
        alltrue([
          for service, contract in local.auth_gateway_contracts :
          lookup(local.auth_gateway_expected_public_origins, service, "") == contract.public_origin &&
          contains(local.auth_gateway_allowed_upstream_origins, contract.upstream_origin) &&
          can(regex("^[a-z][a-z0-9-]*$", contract.surface))
        ])
      )
      error_message = "Auth gateway public origins must match the expected service mapping, upstream origins must be allowlisted, and surfaces must use lowercase kebab-case."
    }

    precondition {
      condition = (
        each.key != "next-target-backend" ||
        alltrue([
          for service in values(local.next_services) :
          length(setintersection(
            toset([for entry in service.environment : entry.name]),
            local.auth_gateway_reserved_environment_names,
          )) == 0
        ])
      )
      error_message = "AUTH_PUBLIC_ORIGIN and AUTH_GATEWAY_UPSTREAM_ORIGIN are reserved for generated auth gateway contracts."
    }

    precondition {
      condition = (
        each.key != "next-target-backend" ||
        (
          length(distinct([for contract in values(local.auth_gateway_contracts) : contract.public_origin])) == length(local.auth_gateway_contracts) &&
          length(distinct([for contract in values(local.auth_gateway_contracts) : contract.surface])) == length(local.auth_gateway_contracts) &&
          length(distinct([for contract in values(local.auth_gateway_contracts) : contract.upstream_origin])) == 1
        )
      )
      error_message = "Auth gateway public origins and surfaces must be unique, and every gateway must share one upstream origin."
    }

    precondition {
      condition = (
        each.key != "next-target-backend" ||
        (
          nonsensitive(length(trimspace(var.target_database_url)) > 0) &&
          nonsensitive(length(trimspace(var.workos_api_key)) > 0) &&
          nonsensitive(length(trimspace(var.workos_webhook_secret)) > 0) &&
          nonsensitive(length(trimspace(var.auth_cookie_secret)) > 0) &&
          nonsensitive(length(trimspace(var.resend_api_key)) > 0) &&
          nonsensitive(length(trimspace(var.stripe_secret_key)) > 0) &&
          nonsensitive(length(trimspace(var.stripe_webhook_secret)) > 0) &&
          length(trimspace(var.workos_audience)) > 0 &&
          length(trimspace(var.workos_issuer)) > 0 &&
          length(trimspace(var.workos_jwks_url)) > 0
        )
      )
      error_message = "next-api.vayada.com requires production target migration DB, Auth, booking email, and Stripe values: TF_VAR_TARGET_DATABASE_URL, TF_VAR_WORKOS_API_KEY, TF_VAR_WORKOS_WEBHOOK_SECRET, TF_VAR_AUTH_COOKIE_SECRET, TF_VAR_RESEND_API_KEY, TF_VAR_STRIPE_SECRET_KEY, TF_VAR_STRIPE_WEBHOOK_SECRET, TF_VAR_WORKOS_AUDIENCE, TF_VAR_WORKOS_ISSUER, and TF_VAR_WORKOS_JWKS_URL. It also requires externally provisioned /vayada/prod/target-database-runtime-url, /vayada/prod/target-database-identity-runtime-url, and /vayada/prod/workos-client-id SSM parameters."
    }

  }
}

resource "aws_ecs_service" "services" {
  for_each = local.services

  name            = "${each.value.name}-service"
  cluster         = data.aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.services[each.key].arn
  desired_count   = var.legacy_system_switched_off && contains(keys(local.legacy_service_closed_responses), each.key) ? 0 : try(each.value.desired_count, 1)
  launch_type     = "FARGATE"

  health_check_grace_period_seconds = try(each.value.health_check_grace_period_seconds, null)

  network_configuration {
    subnets          = var.subnet_ids
    security_groups  = [aws_security_group.ecs_tasks.id]
    assign_public_ip = true
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.services[each.key].arn
    container_name   = each.value.name
    container_port   = each.value.container_port
  }

  depends_on = [
    aws_lb_listener_rule.services,
  ]

  lifecycle {
    ignore_changes = [task_definition]

    precondition {
      condition     = each.key != "next-target-backend" || try(each.value.desired_count, 1) == 1
      error_message = "The next-api Financials export activation is limited to exactly one ECS task."
    }
  }

  tags = contains(["staging-pms-backend", "next-target-backend"], each.key) ? {} : {
    Service = each.value.name
  }
}
