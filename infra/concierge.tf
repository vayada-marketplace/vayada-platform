# VAY-2539: Concierge answers booking requests in a hotel's Instagram messages (P-VAY-34).
#
# next-api turns Concierge on only when all three are set: the Meta app secret (GitHub secret
# TF_VAR_META_CONCIERGE_APP_SECRET, App Dashboard > App settings > Basic), the Facebook Login for
# Business configuration id and at least one hotel in concierge_property_ids (both in
# concierge.auto.tfvars.json). Until then next-api's task definition doesn't change. Hotels not
# listed can't connect an account.
#
# The deploy role can't create KMS keys, so an administrator created the token key and its alias
# with scripts/bootstrap-concierge-token-kms.sh (docs/concierge-token-kms-bootstrap.md); the import
# blocks below bring them under Terraform.

variable "meta_concierge_app_secret" {
  description = "Meta app secret of the Vayada Concierge app; empty leaves Concierge off"
  type        = string
  sensitive   = true
  default     = ""
  validation {
    condition     = var.meta_concierge_app_secret == "" || can(regex("^[a-f0-9]{32}$", var.meta_concierge_app_secret))
    error_message = "The Meta app secret must be empty or 32 lowercase hex characters."
  }
}

variable "meta_concierge_login_config_id" {
  description = "Facebook Login for Business configuration id (Meta app > Facebook Login for Business > Configurations)"
  type        = string
  default     = ""
  validation {
    condition     = can(regex("^([0-9]{1,32})?$", var.meta_concierge_login_config_id))
    error_message = "The login configuration id must be empty or digits."
  }
}

variable "concierge_property_ids" {
  type        = list(string)
  default     = []
  description = "Hotels that may connect Instagram for Concierge (CONCIERGE_PROPERTY_IDS); TEST ONLY hotels until the pilot."
  validation {
    condition = (
      alltrue([for id in var.concierge_property_ids : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))]) &&
      length(distinct(var.concierge_property_ids)) == length(var.concierge_property_ids)
    )
    error_message = "concierge_property_ids must be distinct lowercase UUIDs."
  }
}

# VAY-2695 (decisions 305 and 306): Claude Haiku 4.5 (Amazon Bedrock, EU) sorts the first Instagram
# message of a chat at these hotels (CONCIERGE_AI_SORTING_PROPERTY_IDS, Concierge hotels only); the
# rules decide everywhere else and whenever the AI doesn't. Listing a hotel also sets
# AI_PROVIDERS_ENABLED=bedrock (the in-app assistant stays off: AI_ASSISTANT_ENABLED is unset) and
# lets next-api's role call that one model through the EU inference profile, nothing else. The
# hotel's owner account needs its own monthly AI budget (Vayada Admin > AI budgets;
# AI_DEFAULT_MONTHLY_BUDGET_USD stays unset): without one the rules decide. Empty leaves the task
# definition and the role as they are. Undo: empty the list and apply.
variable "concierge_ai_sorting_property_ids" {
  type        = list(string)
  default     = []
  description = "Concierge hotels whose first Instagram messages Claude sorts (CONCIERGE_AI_SORTING_PROPERTY_IDS)."
  validation {
    condition = (
      alltrue([for id in var.concierge_ai_sorting_property_ids : can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))]) &&
      length(distinct(var.concierge_ai_sorting_property_ids)) == length(var.concierge_ai_sorting_property_ids)
    )
    error_message = "concierge_ai_sorting_property_ids must be distinct lowercase UUIDs."
  }
}

locals {
  concierge_enabled = (
    nonsensitive(var.meta_concierge_app_secret != "") &&
    var.meta_concierge_login_config_id != "" &&
    length(var.concierge_property_ids) > 0
  )
  concierge_kms_purpose             = "concierge-channel-token-v1"
  concierge_kms_key_versions        = { v1 = {} }
  concierge_kms_current_key_version = "v1"
  concierge_kms_context_keys        = ["purpose", "propertyId", "connectionId", "revision"]
  concierge_kms_current_key_arn     = aws_kms_key.concierge_token[local.concierge_kms_current_key_version].arn
  concierge_kms_allowed_key_arns    = sort([for key in values(aws_kms_key.concierge_token) : key.arn])
  concierge_kms_context_condition = {
    StringEquals = {
      "kms:EncryptionAlgorithm"       = "SYMMETRIC_DEFAULT"
      "kms:EncryptionContext:purpose" = local.concierge_kms_purpose
    }
    StringLike = {
      "kms:EncryptionContext:propertyId"   = "????????-????-????-????-????????????"
      "kms:EncryptionContext:connectionId" = "????????-????-????-????-????????????"
      "kms:EncryptionContext:revision"     = "?*"
    }
    StringNotLike               = { "kms:EncryptionContext:revision" = ["0", "-*"] }
    "ForAllValues:StringEquals" = { "kms:EncryptionContextKeys" = local.concierge_kms_context_keys }
  }

  concierge_ai_sorting = local.concierge_enabled && length(var.concierge_ai_sorting_property_ids) > 0
  # The EU cross-region profile and the regions it sends calls to (aws bedrock get-inference-profile,
  # 2026-12-15). A region AWS adds later is refused until it's listed here.
  concierge_haiku_profile_arn = "arn:aws:bedrock:${var.aws_region}:${var.aws_account_id}:inference-profile/eu.anthropic.claude-haiku-4-5-20251001-v1:0"
  concierge_haiku_regions     = ["eu-central-1", "eu-north-1", "eu-south-1", "eu-south-2", "eu-west-1", "eu-west-3"]

  # Read by next-api's container definition (ecs.tf).
  concierge_next_api_environment = local.concierge_enabled ? concat([
    { name = "CONCIERGE_ENABLED", value = "true" },
    { name = "CONCIERGE_PROPERTY_IDS", value = join(",", var.concierge_property_ids) },
    { name = "META_APP_ID", value = "1887432625722338" },
    { name = "META_LOGIN_CONFIG_ID", value = var.meta_concierge_login_config_id },
    { name = "CONCIERGE_META_REDIRECT_URI", value = "https://next-booking-admin.vayada.com/concierge/connect/callback" },
    { name = "CONCIERGE_TOKEN_KMS_KEY_ARN", value = local.concierge_kms_current_key_arn },
    { name = "CONCIERGE_TOKEN_KMS_ALLOWED_KEY_ARNS", value = join(",", local.concierge_kms_allowed_key_arns) },
    ], local.concierge_ai_sorting ? [
    { name = "CONCIERGE_AI_SORTING_PROPERTY_IDS", value = join(",", var.concierge_ai_sorting_property_ids) },
    { name = "AI_PROVIDERS_ENABLED", value = "bedrock" },
  ] : []) : []
  concierge_next_api_secrets = local.concierge_enabled ? [
    { name = "META_APP_SECRET", valueFrom = "/vayada/prod/meta-concierge-app-secret" },
  ] : []
}

# The page access tokens of connected Instagram accounts; only next-api may use the key, and only
# with Concierge's encryption context. The description stays as the bootstrap set it (with its
# recovery marker), so Terraform doesn't manage it.
resource "aws_kms_key" "concierge_token" {
  for_each = local.concierge_kms_key_versions

  key_usage                = "ENCRYPT_DECRYPT"
  customer_master_key_spec = "SYMMETRIC_DEFAULT"
  enable_key_rotation      = true
  rotation_period_in_days  = 365
  deletion_window_in_days  = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableAccountAdministration"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${var.aws_account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "DenyCryptographicUseOutsideNextApi"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey", "kms:GenerateDataKeyWithoutPlaintext", "kms:ReEncryptFrom", "kms:ReEncryptTo"]
        Resource  = "*"
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.next_api_media.arn } }
      },
      {
        Sid       = "DenyGrantCreation"
        Effect    = "Deny"
        Principal = "*"
        Action    = "kms:CreateGrant"
        Resource  = "*"
      },
    ]
  })

  tags = {
    Name        = "vayada-concierge-token-${each.key}"
    Project     = "vayada"
    Environment = "production"
    Purpose     = "concierge-channel-token"
    Version     = each.key
    ManagedBy   = "terraform"
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "concierge_token_current" {
  name          = "alias/vayada/prod/concierge-token-current"
  target_key_id = aws_kms_key.concierge_token[local.concierge_kms_current_key_version].key_id

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_iam_role_policy" "next_api_concierge_token_kms" {
  name = "concierge-token-kms-access"
  role = aws_iam_role.next_api_media.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EncryptCurrentConciergeTokenKey"
        Effect    = "Allow"
        Action    = ["kms:Encrypt"]
        Resource  = local.concierge_kms_current_key_arn
        Condition = local.concierge_kms_context_condition
      },
      {
        Sid       = "DecryptAllowedConciergeTokenKeys"
        Effect    = "Allow"
        Action    = ["kms:Decrypt"]
        Resource  = local.concierge_kms_allowed_key_arns
        Condition = local.concierge_kms_context_condition
      },
      {
        Sid      = "DescribeAllowedConciergeTokenKeys"
        Effect   = "Allow"
        Action   = ["kms:DescribeKey"]
        Resource = local.concierge_kms_allowed_key_arns
      },
    ]
  })
}

# The key and alias that scripts/bootstrap-concierge-token-kms.sh created on 2026-12-05.
import {
  to = aws_kms_key.concierge_token["v1"]
  id = "3686b212-40a2-481c-8f63-88dba4708262"
}

import {
  to = aws_kms_alias.concierge_token_current
  id = "alias/vayada/prod/concierge-token-current"
}

# VAY-2695: Concierge's AI sorting may call Claude Haiku 4.5 through the EU inference profile only
# (one model, no streaming, no other region group), and only while a hotel is listed.
resource "aws_iam_role_policy" "next_api_concierge_bedrock" {
  count = local.concierge_ai_sorting ? 1 : 0
  name  = "concierge-ai-sorting-bedrock"
  role  = aws_iam_role.next_api_media.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "InvokeHaikuEuProfile"
        Effect   = "Allow"
        Action   = "bedrock:InvokeModel"
        Resource = local.concierge_haiku_profile_arn
      },
      {
        Sid      = "InvokeHaikuThroughTheEuProfile"
        Effect   = "Allow"
        Action   = "bedrock:InvokeModel"
        Resource = [for region in local.concierge_haiku_regions : "arn:aws:bedrock:${region}::foundation-model/anthropic.claude-haiku-4-5-20251001-v1:0"]
        Condition = {
          StringEquals = { "bedrock:InferenceProfileArn" = local.concierge_haiku_profile_arn }
        }
      }
    ]
  })
}
