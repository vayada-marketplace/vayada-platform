# VAY-1363: the archive of the old booking system (databases and photos), kept after it is switched off.
# scripts/legacy-archive.sh fills it and proves a restore; docs/legacy-archive.md is the runbook.
#
# The dumps hold personal data of guests, so the bucket is private, encrypted and versioned, and only the
# operator (or the account root) can read, write or delete objects. Without the Deny below, the platform
# deploy role could: it may use objects in every vayada-* bucket. Terraform itself only needs the
# bucket's settings, never an object.

locals {
  legacy_archive_bucket    = "vayada-legacy-archive-${var.aws_account_id}"
  legacy_archive_operators = ["arn:aws:iam::${var.aws_account_id}:root", "arn:aws:iam::${var.aws_account_id}:user/VayadaUser"]
}

resource "aws_s3_bucket" "legacy_archive" {
  bucket = local.legacy_archive_bucket

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "legacy_archive" {
  bucket                  = aws_s3_bucket.legacy_archive.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "legacy_archive" {
  bucket = aws_s3_bucket.legacy_archive.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "legacy_archive" {
  bucket = aws_s3_bucket.legacy_archive.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_policy" "legacy_archive" {
  bucket     = aws_s3_bucket.legacy_archive.id
  depends_on = [aws_s3_bucket_public_access_block.legacy_archive]

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "OnlyTheOperatorUsesObjects"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:*Object", "s3:*ObjectVersion"]
        Resource  = "${aws_s3_bucket.legacy_archive.arn}/*"
        Condition = {
          ArnNotEquals = { "aws:PrincipalArn" = local.legacy_archive_operators }
        }
      },
      {
        Sid       = "OnlyEncryptedConnections"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.legacy_archive.arn, "${aws_s3_bucket.legacy_archive.arn}/*"]
        Condition = {
          Bool = { "aws:SecureTransport" = "false" }
        }
      },
    ]
  })
}
