#!/usr/bin/env bash
set -euo pipefail

for command_name in aws base64 gzip jq; do
  command -v "${command_name}" >/dev/null || { echo "Required command not found: ${command_name}" >&2; exit 1; }
done

region="eu-west-1"
mode="${1:-preflight}"
ca_bundle=""
ca_payload=""
grant_scope=""
ca_required=false
extra_secret_name=""
extra_secret_parameter=""
provision_scope=""
finance_property=""
export_property=""
export_id=""
export_ongoing="false"
channex_property=""
channex_scope=""
channex_image=""
task_image=""
log_group="/ecs/vayada-next-api"
helper_file=""
financials_readiness_property=""
financials_readiness_image_digest=""
code_in_definition="false"
vay2017_source_sha=""
vay2017_execution_id=""
vay2017_phase=""
vay2017_source_import_phase=""
role_retirement_step=""
role_retirement_phase=""
role_retirement_frozen=""
capture_login_phase=""
capture_login_frozen=""
runtime_timeouts_phase=""
runtime_timeouts_frozen=""
case "${mode}" in
  preflight)
    [[ "$#" -le 1 ]] || { echo "Unexpected arguments." >&2; exit 2; }
    code_file="target-database-runtime-preflight.mjs"
    code_in_definition="true"
    secret_name="TARGET_DATABASE_URL"
    secret_parameter="/vayada/prod/target-database-runtime-url"
    family="vayada-next-api-db-runtime-preflight"
    ;;
  --grant-runtime-product-dml|--inspect-runtime-product-dml)
    # VAY-2054: the one reviewed grant set for the ordinary API login and its dry run.
    [[ "$#" -eq 1 ]] || { echo "Unexpected arguments." >&2; exit 2; }
    # Granting before the posture-aware preflight is on main would fail every tf-apply.
    grep -q 'runtime_product_dml_posture_partial' "$(dirname "${BASH_SOURCE[0]}")/target-database-runtime-preflight.mjs" || {
      echo "The posture-aware runtime preflight must be merged before the product DML grant modes run." >&2; exit 2;
    }
    ca_required=true
    code_file="grant-target-database-runtime-product-dml.mjs"
    code_in_definition="true"
    grant_scope="product_dml"
    [[ "${mode}" == "--inspect-runtime-product-dml" ]] && grant_scope="inspect_product_dml"
    secret_name="TARGET_DATABASE_MIGRATION_URL"
    secret_parameter="/vayada/prod/target-database-url"
    family="vayada-next-api-db-runtime-preflight"
    ;;
  --audit-financials-readiness)
    [[ "$#" -eq 2 && "$2" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || {
      echo "Financials readiness audit requires one property UUID." >&2; exit 2;
    }
    ca_required=true
    code_file="financials-activation-readiness.mjs"
    secret_name="TARGET_DATABASE_URL"
    secret_parameter="/vayada/prod/target-database-url"
    family="vayada-next-api-db-runtime-preflight"
    financials_readiness_property="$2"
    ;;
  --provision-finance-expense-worker|--grant-finance-expense-worker|--preflight-finance-expense-worker)
    ca_required=true
    family="vayada-next-api-db-runtime-preflight"
    code_file="finance-expense-worker-database.mjs"
    secret_name="FINANCE_EXPENSE_WORKER_DATABASE_URL"
    secret_parameter="/vayada/prod/target-database-finance-expense-worker-url"
    if [[ "${mode}" == "--provision-finance-expense-worker" ]]; then
      [[ "$#" -eq 1 ]] || { echo "Unexpected arguments." >&2; exit 2; }
      code_file="provision-target-database-identity-runtime.mjs"
      provision_scope="finance_expense"
      secret_name="TARGET_DATABASE_ADMIN_URL"
      secret_parameter="/vayada/prod/db-marketplace-url"
      extra_secret_name="FINANCE_EXPENSE_WORKER_DATABASE_URL"
      extra_secret_parameter="/vayada/prod/target-database-finance-expense-worker-url"
    else
      [[ "$#" -eq 2 && "$2" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || {
        echo "Finance grant/preflight requires the reviewed property UUID." >&2; exit 2;
      }
      finance_property="$2"
      if [[ "${mode}" == "--grant-finance-expense-worker" ]]; then
        grant_scope="finance_expense"
        secret_name="TARGET_DATABASE_MIGRATION_URL"
        secret_parameter="/vayada/prod/target-database-url"
      fi
    fi
    ;;
  --provision-channex-management-worker|--grant-channex-management-worker|--preflight-channex-management-worker|--grant-channex-connection-worker|--preflight-channex-connection-worker|--grant-channex-claimed-worker|--preflight-channex-claimed-worker|--revoke-channex-claimed-worker|--grant-channex-delivery-worker|--preflight-channex-delivery-worker|--revoke-channex-delivery-worker|--grant-channex-batch-worker|--preflight-channex-batch-worker|--revoke-channex-batch-worker|--grant-channex-self-serve-worker|--preflight-channex-self-serve-worker|--revoke-channex-self-serve-worker)
    ca_required=true
    family="vayada-next-api-db-runtime-preflight"
    code_file="channex-management-worker-database.mjs"
    helper_file="channex-policy-consumer-roles.mjs"
    secret_name="PMS_CHANNEX_MANAGEMENT_DATABASE_URL"
    secret_parameter="/vayada/prod/target-database-channex-management-worker-url"
    if [[ "${mode}" == "--provision-channex-management-worker" ]]; then
      [[ "$#" -eq 1 ]] || { echo "Unexpected arguments." >&2; exit 2; }
      code_file="provision-target-database-identity-runtime.mjs"
      provision_scope="channex_management"
      secret_name="TARGET_DATABASE_ADMIN_URL"
      secret_parameter="/vayada/prod/db-marketplace-url"
      extra_secret_name="PMS_CHANNEX_MANAGEMENT_DATABASE_URL"
      extra_secret_parameter="/vayada/prod/target-database-channex-management-worker-url"
    elif [[ "${mode}" == *channex-connection-worker || "${mode}" == *channex-claimed-worker || "${mode}" == *channex-delivery-worker || "${mode}" == *channex-batch-worker || "${mode}" == *channex-self-serve-worker ]]; then
      # VAY-2055: operation scope ('enable' for unbound hotels); no property argument.
      # VAY-2108: the claimed scope (sync_ari, provision for owned hotels) on top of it, and the
      # D3 delivery scope (the 0520 delivery tables) on top of that. Their modes run only on a
      # reviewed image whose worker boundary accepts the post-0519 (claimed) or post-0521
      # (delivery) database: one list per scope pins those digests, one line per admitted image.
      # VAY-2565: the batch scope (the 0560 batched availability tables, row security 0561) works
      # the same way, on images whose boundary accepts the post-0561 database.
      # VAY-2656: the self-serve scope (the claimed room-type mapping insert, app 0580) too, on images
      # whose boundary lists it (scripts/next-api-channex-self-serve-worker-images.txt).
      # VAYADA_DB_CHANNEX_SCOPE for channex-management-worker-database.mjs (moved here for its size budget):
      # The checked-in runner selects grant vs preflight; the matrix is shipped in the
      # attested application image, shared with the worker startup check.
      # VAYADA_DB_CHANNEX_SCOPE=connection (VAY-2055) admits the 'enable' operation for
      # unbound hotels instead of one canary property; the allowlist is left untouched.
      # VAYADA_DB_CHANNEX_SCOPE=claimed (VAY-2108, app 0519) adds, on top of the connection scope, the
      # worker's SELECT on the owner table platform.channex_management_worker_claimed_operations and
      # its two rows (sync_ari, provision); claimed_revoke takes both back. The claimed table is not
      # in the privilege matrix on purpose: the matrix gates every next-api start.
      # VAYADA_DB_CHANNEX_SCOPE=delivery (VAY-2108 D3, app 0520/0521) grants the matrix entries of the
      # optional delivery relations on top of the claimed scope; delivery_revoke takes them back.
      # VAYADA_DB_CHANNEX_SCOPE=batch (VAY-2565, app 0560/0561) does the same for the four batched
      # availability relations; batch_revoke takes them back. Every other mode leaves them out.
      # VAYADA_DB_CHANNEX_SCOPE=self-serve (VAY-2656, app 0580) grants the claimed-only INSERT on
      # pms.channel_room_type_mappings, only once 0580's insert policy exists, and the image's
      # optionalChannexReadGrants (the bank-transfer read); self-serve_revoke takes them back. Every
      # other mode leaves them out, so an image listing them never gets them by another grant.
      [[ "$#" -eq 2 && "$2" =~ ^sha256:[a-f0-9]{64}$ ]] || {
        echo "Channex connection/claimed/delivery/batch/self-serve grant, preflight and revoke require the immutable image digest." >&2; exit 2;
      }
      channex_scope="connection"
      if [[ "${mode}" != *channex-connection-worker ]]; then
        channex_scope="${mode##*channex-}"; channex_scope="${channex_scope%-worker}"
        grep -Eq "^[0-9a-f]{40} $2\$" "$(dirname "${BASH_SOURCE[0]}")/next-api-channex-${channex_scope}-worker-images.txt" || {
          echo "Image $2 is not listed in scripts/next-api-channex-${channex_scope}-worker-images.txt." >&2; exit 2;
        }
        [[ "${mode}" == --revoke-* ]] && channex_scope="${channex_scope}_revoke"
      fi
      channex_image="269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@$2"
      if [[ "${mode}" == --grant-* || "${mode}" == --revoke-* ]]; then
        grant_scope="channex_management"
        secret_name="TARGET_DATABASE_MIGRATION_URL"
        secret_parameter="/vayada/prod/target-database-url"
      fi
    else
      [[ "$#" -eq 3 && "$2" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ && "$3" =~ ^sha256:[a-f0-9]{64}$ ]] || {
        echo "Channex grant/preflight requires the reviewed property UUID and immutable image digest." >&2; exit 2;
      }
      channex_property="$2"
      channex_image="269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@$3"
      if [[ "${mode}" == "--grant-channex-management-worker" ]]; then
        grant_scope="channex_management"
        secret_name="TARGET_DATABASE_MIGRATION_URL"
        secret_parameter="/vayada/prod/target-database-url"
      fi
    fi
    ;;
  --preflight-vay2017-historical-bindings)
    [[ "$#" -eq 5 && "$2" =~ ^(prepare|execute|cleanup)$ && "$3" =~ ^sha256:[a-f0-9]{64}$ && "$4" =~ ^[0-9a-f]{40}$ && "$5" =~ ^[0-9]{1,20}-[0-9]{1,3}$ ]] || {
      echo "Historical binding preflight requires a phase, immutable digest, source SHA, and run-attempt ID." >&2; exit 2;
    }
    ca_required=true
    family="vayada-next-api-db-runtime-preflight"
    code_file=""
    secret_name="TARGET_DATABASE_ADMIN_URL"
    secret_parameter="/vayada/prod/db-marketplace-url"
    task_image="269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@$3"
    vay2017_phase="$2"
    vay2017_source_sha="$4"
    vay2017_execution_id="$5"
    if [[ "${vay2017_phase}" != "cleanup" ]]; then
      [[ "${VAY2017_PREFLIGHT_SIGNING_KEY_ID:-}" =~ ^[a-z0-9][a-z0-9._-]{2,127}$ ]] || {
        echo "Historical binding preflight requires the reviewed signing key ID." >&2; exit 2;
      }
    fi
    if [[ "${vay2017_phase}" == "execute" ]]; then
      [[ "${VAY2017_PREFLIGHT_INPUT_GZIP_BASE64:-}" =~ ^[A-Za-z0-9+/]+={0,2}$ &&
         "${VAY2017_PREFLIGHT_SIGNATURE:-}" =~ ^[A-Za-z0-9_-]{86}$ &&
         "${VAY2017_PREFLIGHT_PUBLIC_KEY_BASE64:-}" =~ ^[A-Za-z0-9+/]+={0,2}$ &&
         "${CHANNEX_ADOPTION_EXECUTION_PRINCIPAL:-}" == "github:vayada-platform:vay2017-production-preflight" ]] || {
        echo "Historical binding execute phase requires the externally signed input." >&2; exit 2;
      }
    fi
    ;;
  --import-vay2017-source-snapshot)
    [[ "$#" -eq 6 && "$2" =~ ^(prepare|extract|cleanup)$ && "$3" =~ ^sha256:[a-f0-9]{64}$ && "$4" =~ ^[0-9a-f]{40}$ && "$5" == "vay1351-61ec013e79ed2a042caadef8" && "$6" =~ ^[0-9]{1,20}-[0-9]{1,3}$ ]] || {
      echo "Source snapshot import requires a phase, immutable digest/source, pinned run ID, and run-attempt ID." >&2; exit 2;
    }
    ca_required=true
    family="vayada-next-api-db-runtime-preflight"
    if [[ "$2" == "extract" ]]; then
      code_file="vay2017-source-snapshot-extract.mjs"
    else
      code_file="vay2017-source-snapshot-import.mjs"
    fi
    task_image="269416271598.dkr.ecr.eu-west-1.amazonaws.com/vayada-next-api@$3"
    vay2017_source_import_phase="$2"
    vay2017_source_sha="$4"
    vay2017_execution_id="$6"
    extra_secret_name="VAY2017_SOURCE_READER_URL"
    extra_secret_parameter="/vayada/prod/vay2017-source-import-url"
    if [[ "$2" == "extract" ]]; then
      secret_name="TARGET_DATABASE_MIGRATION_URL"
      secret_parameter="/vayada/prod/target-database-url"
    else
      secret_name="VAY2017_SOURCE_ADMIN_URL"
      secret_parameter="/vayada/prod/db-marketplace-url"
    fi
    ;;
  --provision-finance-export-worker|--grant-finance-export-worker|--preflight-finance-export-worker|--preflight-finance-export-ongoing)
    ca_required=true
    family="vayada-next-api-db-runtime-preflight"
    code_file="finance-export-worker-database.mjs"
    secret_name="FINANCE_EXPORT_WORKER_DATABASE_URL"
    secret_parameter="/vayada/prod/target-database-finance-export-worker-url"
    if [[ "${mode}" == "--preflight-finance-export-ongoing" ]]; then
      [[ "$#" -eq 1 ]] || { echo "Unexpected arguments." >&2; exit 2; }
      export_ongoing="true"
    elif [[ "${mode}" == "--provision-finance-export-worker" ]]; then
      [[ "$#" -eq 1 ]] || { echo "Unexpected arguments." >&2; exit 2; }
      code_file="provision-target-database-identity-runtime.mjs"
      provision_scope="finance_export"
      secret_name="TARGET_DATABASE_ADMIN_URL"
      secret_parameter="/vayada/prod/db-marketplace-url"
      extra_secret_name="FINANCE_EXPORT_WORKER_DATABASE_URL"
      extra_secret_parameter="/vayada/prod/target-database-finance-export-worker-url"
    else
      [[ "$#" -eq 3 && "$2" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ && "$3" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || {
        echo "Finance export grant/preflight requires the reviewed property and export UUIDs." >&2; exit 2;
      }
      export_property="$2"
      export_id="$3"
      if [[ "${mode}" == "--grant-finance-export-worker" ]]; then
        grant_scope="finance_export"
        secret_name="TARGET_DATABASE_MIGRATION_URL"
        secret_parameter="/vayada/prod/target-database-url"
      fi
    fi
    ;;
  --provision-identity-role|--grant-identity-runtime|--inspect-identity-role|--inspect-cluster-database-acl|--harden-cluster-database-acl)
    [[ "$#" -eq 1 ]] || { echo "Unexpected arguments." >&2; exit 2; }
    ca_required=true
    secret_name="TARGET_DATABASE_MIGRATION_URL"
    secret_parameter="/vayada/prod/target-database-url"
    family="vayada-next-api-db-runtime-preflight"
    if [[ "${mode}" == "--provision-identity-role" ]]; then
      code_file="provision-target-database-identity-runtime.mjs"
      secret_name="TARGET_DATABASE_ADMIN_URL"
      secret_parameter="/vayada/prod/db-marketplace-url"
      extra_secret_name="IDENTITY_DATABASE_URL"
      extra_secret_parameter="/vayada/prod/target-database-identity-runtime-url"
    elif [[ "${mode}" == "--inspect-cluster-database-acl" || "${mode}" == "--harden-cluster-database-acl" ]]; then
      if [[ "${mode}" == "--inspect-cluster-database-acl" ]]; then
        code_file="inspect-target-database-cluster-acl.mjs"
      else
        code_file="harden-target-database-cluster-acl.mjs"
      fi
      secret_name="TARGET_DATABASE_ADMIN_URL"
      secret_parameter="/vayada/prod/db-marketplace-url"
    elif [[ "${mode}" == "--inspect-identity-role" ]]; then
      code_file="inspect-target-database-identity-role.mjs"
    else
      code_file="grant-target-database-identity-runtime.mjs"
    fi
    ;;
  --check-rds-admin-login)
    # VAY-2259: the RDS administrator rotation proves the rotated URL logs in (read-only).
    [[ "$#" -eq 1 ]] || { echo "Unexpected arguments." >&2; exit 2; }
    ca_required=true
    code_file="check-rds-admin-login.mjs"
    code_in_definition="true"
    secret_name="TARGET_DATABASE_ADMIN_URL"
    secret_parameter="/vayada/prod/db-marketplace-url"
    family="vayada-next-api-db-runtime-preflight"
    ;;
  --retire-hotel-setup-roles)
    # VAY-2056 step 6a/6c: vayada_admin disables (NOLOGIN, its own grants, sessions), later drops,
    # the retired hotel-setup roles. inspect is read-only; apply must repeat its PLAN fingerprint.
    [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/main &&
       "${GITHUB_EVENT_NAME:-}" == workflow_dispatch && "${GITHUB_REPOSITORY:-}" == vayada-marketplace/vayada-platform &&
       "$#" -eq 4 && "$2" =~ ^(disable|drop)$ ]] || exit 2
    [[ ( "$3" == inspect && -z "$4" ) || ( "$3" == apply && "$4" =~ ^[a-f0-9]{64}$ ) ]] || exit 2
    ca_required=true
    code_file="retire-hotel-setup-database-roles.mjs"
    code_in_definition="true"
    secret_name="TARGET_DATABASE_ADMIN_URL"
    secret_parameter="/vayada/prod/db-marketplace-url"
    family="vayada-next-api-db-runtime-preflight"
    role_retirement_step="$2"
    role_retirement_phase="$3"
    role_retirement_frozen="$4"
    ;;
  --retire-affiliate-capture-login)
    # VAY-2272: vayada_admin drops vayada_next_affiliate_capture once app migration 0497 is live.
    # inspect is read-only; apply must repeat its PLAN fingerprint.
    [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/main &&
       "${GITHUB_EVENT_NAME:-}" == workflow_dispatch && "${GITHUB_REPOSITORY:-}" == vayada-marketplace/vayada-platform &&
       "$#" -eq 3 ]] || exit 2
    [[ ( "$2" == inspect && -z "$3" ) || ( "$2" == apply && "$3" =~ ^[a-f0-9]{64}$ ) ]] || exit 2
    ca_required=true
    code_file="retire-affiliate-capture-login.mjs"
    code_in_definition="true"
    secret_name="TARGET_DATABASE_ADMIN_URL"
    secret_parameter="/vayada/prod/db-marketplace-url"
    family="vayada-next-api-db-runtime-preflight"
    capture_login_phase="$2"
    capture_login_frozen="$3"
    ;;
  --set-api-runtime-timeouts)
    # VAY-2247: vayada_admin sets (apply) or resets (rollback) lock_timeout and
    # idle_in_transaction_session_timeout for vayada_next_api_runtime in vayada_target_prod.
    # inspect is read-only; apply and rollback must repeat its PLAN fingerprint.
    [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/main &&
       "${GITHUB_EVENT_NAME:-}" == workflow_dispatch && "${GITHUB_REPOSITORY:-}" == vayada-marketplace/vayada-platform &&
       "$#" -eq 3 ]] || exit 2
    [[ ( "$2" == inspect && -z "$3" ) || ( ( "$2" == apply || "$2" == rollback ) && "$3" =~ ^[a-f0-9]{64}$ ) ]] || exit 2
    ca_required=true
    code_file="set-api-runtime-timeouts.mjs"
    code_in_definition="true"
    secret_name="TARGET_DATABASE_ADMIN_URL"
    secret_parameter="/vayada/prod/db-marketplace-url"
    family="vayada-next-api-db-runtime-preflight"
    runtime_timeouts_phase="$2"
    runtime_timeouts_frozen="$3"
    ;;
  *) echo "Unknown mode: ${mode}" >&2; exit 2 ;;
esac
if [[ "${ca_required}" == true ]]; then
  for command_name in curl shasum; do
    command -v "${command_name}" >/dev/null || { echo "Required command not found: ${command_name}" >&2; exit 1; }
  done
  ca_bundle="$(curl -fsSL --connect-timeout 5 --max-time 15 \
    https://truststore.pki.rds.amazonaws.com/eu-west-1/eu-west-1-bundle.pem)"
  ca_hash="$(printf '%s' "${ca_bundle}" | shasum -a 256 | cut -d ' ' -f 1)"
  [[ "${ca_hash}" == 0fdc44d91c5a69ef4efc3f9ede636ccc22b11a890c5a656a134275da26afa812 ]] || {
    echo "Amazon RDS CA bundle checksum mismatch." >&2; exit 1;
  }
  if [[ "$code_in_definition" == true || "${mode}" == "--audit-financials-readiness" || "${mode}" == "--preflight-vay2017-historical-bindings" || "${mode}" == "--import-vay2017-source-snapshot" || "${mode}" == "--grant-identity-runtime" || "${mode}" == "--harden-cluster-database-acl" || "${mode}" == *finance-expense-worker || "${mode}" == *finance-export-worker || "${mode}" == "--preflight-finance-export-ongoing" || "${mode}" == *channex-management-worker || "${mode}" == *channex-connection-worker || "${mode}" == *channex-claimed-worker || "${mode}" == *channex-delivery-worker || "${mode}" == *channex-batch-worker || "${mode}" == *channex-self-serve-worker ]]; then
    command -v node >/dev/null || { echo "Required command not found: node" >&2; exit 1; }
    # This one-time grant targets the RDS instance's pinned RSA2048 G1 CA.
    # Pass only that root: the complete regional bundle exceeds ECS's 8192-byte override limit.
    ca_bundle="${ca_bundle%%-----END CERTIFICATE-----*}-----END CERTIFICATE-----"
    ca_fingerprint="$(printf '%s' "${ca_bundle}" | node -e '
      const { X509Certificate } = require("node:crypto");
      let input = "";
      process.stdin.on("data", (part) => input += part);
      process.stdin.on("end", () => console.log(new X509Certificate(input).fingerprint256));
    ')"
    [[ "${ca_fingerprint}" == "6F:7E:01:B6:2A:F2:40:58:41:71:30:B2:1E:5F:B9:AD:9F:29:B2:9C:77:5C:51:07:B6:57:41:90:10:97:58:86" ]] || {
      echo "Pinned grant CA fingerprint mismatch." >&2; exit 1;
    }
  fi
  ca_payload="$(printf '%s' "${ca_bundle}" | gzip -9 -c | base64 | tr -d '\n')"
  if [[ ( "${mode}" == "--audit-financials-readiness" || "${mode}" == "--preflight-vay2017-historical-bindings" || "${mode}" == "--import-vay2017-source-snapshot" || "${mode}" == "--grant-identity-runtime" || "${mode}" == "--harden-cluster-database-acl" ) && "${#ca_payload}" -gt 2100 ]]; then
    echo "Pinned grant CA payload exceeds the reviewed ECS override budget." >&2; exit 1
  fi
fi
cluster="vayada-target-database-runtime-preflight"
service_cluster="vayada-backend-cluster"
service="vayada-next-api-service"
container="vayada-next-api"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
payload=""
if [[ -n "${code_file}" ]]; then payload="$(gzip -n -9 -c "${script_dir}/${code_file}" | base64 | tr -d '\n')"; fi
helper_payload=""
if [[ -n "${helper_file}" ]]; then helper_payload="$(gzip -n -9 -c "${script_dir}/${helper_file}" | base64 | tr -d '\n')"; fi
if [[ -n "${vay2017_phase}" ]]; then
  bootstrap="const{spawnSync}=require('node:child_process'),z=require('node:zlib');process.env.VAYADA_DB_RDS_CA_BUNDLE=z.gunzipSync(Buffer.from(process.env.VAYADA_DB_RDS_CA_BUNDLE_GZIP,'base64')).toString();const r=spawnSync(process.execPath,['/app/packages/backend-migration/dist/cli/legacyHistoricalBindingProductionPreflight.js',process.env.VAY2017_PREFLIGHT_PHASE],{stdio:'inherit',env:process.env});process.exit(r.status??1)"
else
  bootstrap="const fs=require('node:fs'),z=require('node:zlib'),p='/app/.vayada-db-runtime-preflight.mjs';if(process.env.VAYADA_DB_RDS_CA_BUNDLE_GZIP)process.env.VAYADA_DB_RDS_CA_BUNDLE=z.gunzipSync(Buffer.from(process.env.VAYADA_DB_RDS_CA_BUNDLE_GZIP,'base64')).toString();if(process.env.VAYADA_DB_RUNTIME_PREFLIGHT_HELPER)fs.writeFileSync('/app/channex-policy-consumer-roles.mjs',z.gunzipSync(Buffer.from(process.env.VAYADA_DB_RUNTIME_PREFLIGHT_HELPER,'base64')));fs.writeFileSync(p,z.gunzipSync(Buffer.from(process.env.VAYADA_DB_RUNTIME_PREFLIGHT_CODE,'base64')));import(p).catch(()=>{console.error(JSON.stringify({status:'FAIL',code:'runtime_preflight_bootstrap_failed'}));process.exit(1)})"
fi
overrides="$(jq -cn --arg bootstrap "${bootstrap}" --arg code "${payload}" --arg name "${container}" \
  --arg helper "${helper_payload}" --arg ca "${ca_payload}" --arg scope "${grant_scope}" --arg provision_scope "${provision_scope}" --arg finance_property "${finance_property}" --arg export_property "${export_property}" --arg export_id "${export_id}" --arg export_ongoing "${export_ongoing}" --arg channex_property "${channex_property}" --arg channex_scope "${channex_scope}" --arg financials_readiness_property "${financials_readiness_property}" \
  --arg vay2017_phase "${vay2017_phase}" --arg vay2017_source_sha "${vay2017_source_sha}" --arg vay2017_execution_id "${vay2017_execution_id}" \
  --arg vay2017_source_import_phase "${vay2017_source_import_phase}" \
  --arg role_retirement_step "${role_retirement_step}" --arg role_retirement_phase "${role_retirement_phase}" --arg role_retirement_frozen "${role_retirement_frozen}" \
  --arg capture_login_phase "${capture_login_phase}" --arg capture_login_frozen "${capture_login_frozen}" \
  --arg runtime_timeouts_phase "${runtime_timeouts_phase}" --arg runtime_timeouts_frozen "${runtime_timeouts_frozen}" \
  --arg github_actions "${GITHUB_ACTIONS:-}" --arg github_ref "${GITHUB_REF:-}" \
  --arg vay2017_signing_key_id "${VAY2017_PREFLIGHT_SIGNING_KEY_ID:-}" --arg vay2017_input "${VAY2017_PREFLIGHT_INPUT_GZIP_BASE64:-}" --arg vay2017_signature "${VAY2017_PREFLIGHT_SIGNATURE:-}" --arg vay2017_public_key "${VAY2017_PREFLIGHT_PUBLIC_KEY_BASE64:-}" --arg vay2017_principal "${CHANNEX_ADOPTION_EXECUTION_PRINCIPAL:-}" \
  '{containerOverrides:[{name:$name,command:["node","--eval",$bootstrap],
    environment:([{name:"VAYADA_DB_RUNTIME_PREFLIGHT_CODE",value:$code}] +
      (if $helper == "" then [] else [{name:"VAYADA_DB_RUNTIME_PREFLIGHT_HELPER",value:$helper}] end) +
      (if $ca == "" then [] else [{name:"VAYADA_DB_RDS_CA_BUNDLE_GZIP",value:$ca}] end) +
      (if $scope == "" then [] else [{name:"VAYADA_DB_GRANT_SCOPE",value:$scope}] end) +
      (if $provision_scope == "" then [] else [{name:"VAYADA_DB_PROVISION_SCOPE",value:$provision_scope}] end) +
      (if $finance_property == "" then [] else [{name:"FINANCE_EXPENSE_WORKER_PROPERTY_ID",value:$finance_property}] end) +
      (if $export_property == "" then [] else [{name:"FINANCE_EXPORT_WORKER_PROPERTY_ID",value:$export_property}] end) +
      (if $export_id == "" then [] else [{name:"FINANCE_EXPORT_WORKER_EXPORT_ID",value:$export_id}] end) +
      (if $export_ongoing == "true" then [{name:"FINANCE_EXPORT_WORKER_ONGOING",value:"true"}] else [] end) +
      (if $financials_readiness_property == "" then [] else [{name:"FINANCIALS_READINESS_PROPERTY_ID",value:$financials_readiness_property}] end) +
      (if $channex_property == "" then [] else [{name:"PMS_CHANNEX_STAGING_RESTRICTIONS_PROPERTY_ID",value:$channex_property}] end) +
      (if $channex_scope == "" then [] else [{name:"VAYADA_DB_CHANNEX_SCOPE",value:$channex_scope}] end) +
      (if $vay2017_phase == "" then [] else [{name:"VAY2017_PREFLIGHT_PHASE",value:$vay2017_phase}] end) +
      (if $vay2017_source_import_phase == "" then [] else [{name:"VAY2017_SOURCE_IMPORT_PHASE",value:$vay2017_source_import_phase}] end) +
      (if $role_retirement_step == "" then [] else [{name:"VAYADA_HOTEL_SETUP_ROLES_STEP",value:$role_retirement_step},
        {name:"VAYADA_HOTEL_SETUP_ROLES_PHASE",value:$role_retirement_phase},
        {name:"VAYADA_HOTEL_SETUP_ROLES_FROZEN",value:$role_retirement_frozen},
        {name:"GITHUB_ACTIONS",value:$github_actions},{name:"GITHUB_REF",value:$github_ref}] end) +
      (if $capture_login_phase == "" then [] else [{name:"VAYADA_AFFILIATE_CAPTURE_LOGIN_PHASE",value:$capture_login_phase},
        {name:"VAYADA_AFFILIATE_CAPTURE_LOGIN_FROZEN",value:$capture_login_frozen},
        {name:"GITHUB_ACTIONS",value:$github_actions},{name:"GITHUB_REF",value:$github_ref}] end) +
      (if $runtime_timeouts_phase == "" then [] else [{name:"VAYADA_API_RUNTIME_TIMEOUTS_PHASE",value:$runtime_timeouts_phase},
        {name:"VAYADA_API_RUNTIME_TIMEOUTS_FROZEN",value:$runtime_timeouts_frozen},
        {name:"GITHUB_ACTIONS",value:$github_actions},{name:"GITHUB_REF",value:$github_ref}] end) +
      (if $vay2017_source_import_phase == "extract" then [{name:"SOURCE_ATTESTATION_OWNER",value:"vay2017_source_attestor_20260929"}] else [] end) +
      (if $vay2017_source_sha == "" then [] else [{name:"VAY2017_PREFLIGHT_SOURCE_SHA",value:$vay2017_source_sha}] end) +
      (if $vay2017_execution_id == "" then [] else [{name:"VAY2017_PREFLIGHT_EXECUTION_ID",value:$vay2017_execution_id}] end) +
      (if $vay2017_signing_key_id == "" then [] else [{name:"VAY2017_PREFLIGHT_SIGNING_KEY_ID",value:$vay2017_signing_key_id}] end) +
      (if $vay2017_input == "" then [] else [{name:"VAY2017_PREFLIGHT_INPUT_GZIP_BASE64",value:$vay2017_input}] end) +
      (if $vay2017_signature == "" then [] else [{name:"VAY2017_PREFLIGHT_SIGNATURE",value:$vay2017_signature}] end) +
      (if $vay2017_public_key == "" then [] else [{name:"VAY2017_PREFLIGHT_PUBLIC_KEY_BASE64",value:$vay2017_public_key}] end) +
      (if $vay2017_principal == "" then [] else [{name:"CHANNEX_ADOPTION_EXECUTION_PRINCIPAL",value:$vay2017_principal}] end))}]}')"
definition_environment='[]'
if [[ "$code_in_definition" == true ]]; then
  # Nonsecret reviewed code and public CA live only in the disposable definition.
  # Keep runtime arguments under ECS's override limit; credentials stay secret-injected.
  definition_environment="$(jq -c '[.containerOverrides[0].environment[] | select(.name=="VAYADA_DB_RUNTIME_PREFLIGHT_CODE" or .name=="VAYADA_DB_RDS_CA_BUNDLE_GZIP")]' <<<"$overrides")"
  overrides="$(jq -c '.containerOverrides[0].environment |= map(select(.name!="VAYADA_DB_RUNTIME_PREFLIGHT_CODE" and .name!="VAYADA_DB_RDS_CA_BUNDLE_GZIP"))' <<<"$overrides")"
fi
[[ "${#overrides}" -le 8192 ]] || { echo "ECS command override exceeds the 8192-byte limit." >&2; exit 1; }

if [[ "${mode}" == "--audit-financials-readiness" ]]; then
  service_state="$(aws ecs describe-services --cluster "${service_cluster}" --services "${service}" --region "${region}" \
    --query 'services[0].{taskDefinition:taskDefinition,desiredCount:desiredCount,runningCount:runningCount,pendingCount:pendingCount,deployments:deployments}' --output json)"
  jq -e '.desiredCount == 1 and .runningCount == 1 and .pendingCount == 0 and
    (.deployments | length) == 1 and .deployments[0].status == "PRIMARY" and
    .deployments[0].rolloutState == "COMPLETED"' <<<"${service_state}" >/dev/null || {
    echo "Financials readiness requires one stable serving API task." >&2; exit 1;
  }
  current_task="$(jq -r '.taskDefinition' <<<"${service_state}")"
  running_tasks="$(aws ecs list-tasks --cluster "${service_cluster}" --service-name "${service}" \
    --desired-status RUNNING --region "${region}" --query 'taskArns' --output json)"
  [[ "$(jq 'length' <<<"${running_tasks}")" == "1" ]] || {
    echo "Financials readiness requires one observed running API task." >&2; exit 1;
  }
  observed_task="$(aws ecs describe-tasks --cluster "${service_cluster}" --tasks "$(jq -r '.[0]' <<<"${running_tasks}")" \
    --region "${region}" --query 'tasks[0].{taskDefinitionArn:taskDefinitionArn,lastStatus:lastStatus,containers:containers[].{name:name,image:image,imageDigest:imageDigest}}' --output json)"
  financials_readiness_image_digest="$(jq -r '.containers[] | select(.name == "vayada-next-api") | .imageDigest' <<<"${observed_task}")"
  [[ "$(jq -r '.taskDefinitionArn' <<<"${observed_task}")" == "${current_task}" &&
     "$(jq -r '.lastStatus' <<<"${observed_task}")" == "RUNNING" &&
     "${financials_readiness_image_digest}" =~ ^sha256:[a-f0-9]{64}$ ]] || {
    echo "Financials readiness serving image changed during inspection." >&2; exit 1;
  }
else
  current_task="$(aws ecs describe-services --cluster "${service_cluster}" --services "${service}" --region "${region}" \
    --query 'services[0].taskDefinition' --output text)"
fi
source_definition="$(aws ecs describe-task-definition --task-definition "${current_task}" --region "${region}" \
  --query taskDefinition --output json)"
if [[ "${mode}" == "--audit-financials-readiness" ]]; then
  source_image="$(jq -r '.containerDefinitions[] | select(.name == "vayada-next-api") | .image' <<<"${source_definition}")"
  [[ "${source_image}" == *@"${financials_readiness_image_digest}" ]] || {
    echo "Financials readiness task definition is not pinned to the observed image." >&2; exit 1;
  }
fi
if [[ -n "${role_retirement_step}" ]]; then
  # Only after the decommission: the serving API carries no hotel-setup caller wiring (#462 applied)
  # and neither private hotel-setup service runs a task.
  jq -e '[.containerDefinitions[] | select(.name == "vayada-next-api") | ((.environment // []) + (.secrets // []))[] | .name
    | select(test("^HOTEL_SETUP_(CREATION_|LOGO_|PROFILE_)?COMMAND_"))] | length == 0' <<<"${source_definition}" >/dev/null || {
    echo "Role retirement requires the retired hotel-setup caller wiring." >&2; exit 1;
  }
  private_services="$(aws ecs describe-services --cluster "${service_cluster}" \
    --services vayada-hotel-setup-service vayada-hotel-setup-property-service --region "${region}" --output json)"
  jq -e '[.services[] | select(.status == "ACTIVE" and (.desiredCount > 0 or .runningCount > 0 or .pendingCount > 0))]
    | length == 0' <<<"${private_services}" >/dev/null || {
    echo "Role retirement requires both private hotel-setup services stopped." >&2; exit 1;
  }
fi
temporary_definition="$(jq -c --arg family "${family}" --arg container "${container}" --argjson definition_environment "$definition_environment" \
  --arg secret_name "${secret_name}" --arg secret_parameter "${secret_parameter}" --arg log_group "${log_group}" \
  --arg extra_secret_name "${extra_secret_name}" --arg extra_secret_parameter "${extra_secret_parameter}" --arg channex_image "${channex_image}" --arg task_image "${task_image}" '
  del(.taskDefinitionArn,.revision,.status,.requiresAttributes,.compatibilities,.registeredAt,.registeredBy,.deregisteredAt)
  | del(.taskRoleArn)
  | .family=$family
  | .containerDefinitions=[.containerDefinitions[]|select(.name==$container)
      | .logConfiguration.options["awslogs-group"]=$log_group
      | .secrets=[{name:$secret_name,valueFrom:$secret_parameter}]
      | if $extra_secret_name == "" then . else .secrets += [{name:$extra_secret_name,valueFrom:$extra_secret_parameter}] end
      | if $task_image != "" then .image=$task_image elif $channex_image != "" then .image=$channex_image else . end
      | .environment=$definition_environment
      | .portMappings=[]]
' <<<"${source_definition}")"
registered_task=""
task_arn=""
cleanup() {
  if [[ -n "${task_arn}" ]]; then
    aws ecs stop-task --cluster "${cluster}" --task "${task_arn}" --region "${region}" \
      --reason "VAY-2017 runtime preflight cleanup" >/dev/null 2>&1 || true
  fi
  if [[ -n "${registered_task}" ]]; then
    aws ecs deregister-task-definition --task-definition "${registered_task}" --region "${region}" >/dev/null || true
  fi
}
trap cleanup EXIT
registered_task="$(aws ecs register-task-definition --cli-input-json "${temporary_definition}" --region "${region}" \
  --query 'taskDefinition.taskDefinitionArn' --output text)"

network="$(aws ecs describe-services --cluster "${service_cluster}" --services "${service}" --region "${region}" \
  --query 'services[0].networkConfiguration' --output json)"
task_arn="$(aws ecs run-task --cluster "${cluster}" --task-definition "${registered_task}" --launch-type FARGATE \
  --network-configuration "${network}" --overrides "${overrides}" \
  --tags key=VayadaPurpose,value=target-db-runtime-preflight --region "${region}" \
  --query 'tasks[0].taskArn' --output text)"
[[ "${task_arn}" == arn:aws:ecs:*:task/* ]] || { echo "ECS did not return a runtime preflight task ARN." >&2; exit 1; }

stopped=false
max_polls=60
[[ "${mode}" == "--import-vay2017-source-snapshot" ]] && max_polls=180
for ((poll = 0; poll < max_polls; poll += 1)); do
  status="$(aws ecs describe-tasks --cluster "${cluster}" --tasks "${task_arn}" --region "${region}" \
    --query 'tasks[0].lastStatus' --output text)"
  if [[ "${status}" == "STOPPED" ]]; then
    stopped=true
    break
  fi
  sleep 5
done
if [[ "${stopped}" != true ]]; then
  [[ "${mode}" == "--import-vay2017-source-snapshot" ]] && message="Source snapshot import exceeded fifteen minutes." || message="Runtime preflight task exceeded five minutes."
  echo "${message}" >&2
  exit 1
fi
task_id="${task_arn##*/}"
log_stream="ecs/${container}/${task_id}"
messages="[]"
vay2017_expected_status=""
if [[ "${vay2017_phase}" == "prepare" ]]; then vay2017_expected_status="prepared";
elif [[ "${vay2017_phase}" == "execute" ]]; then vay2017_expected_status="complete";
elif [[ "${vay2017_phase}" == "cleanup" ]]; then vay2017_expected_status="clean";
elif [[ "${vay2017_source_import_phase}" == "prepare" ]]; then vay2017_expected_status="prepared";
elif [[ "${vay2017_source_import_phase}" == "extract" ]]; then vay2017_expected_status="complete";
elif [[ "${vay2017_source_import_phase}" == "cleanup" ]]; then vay2017_expected_status="clean";
elif [[ "${role_retirement_phase}" == "inspect" ]]; then vay2017_expected_status="PLAN";
elif [[ "${role_retirement_phase}" == "apply" ]]; then vay2017_expected_status="PASS";
elif [[ "${capture_login_phase}" == "inspect" ]]; then vay2017_expected_status="PLAN";
elif [[ "${capture_login_phase}" == "apply" ]]; then vay2017_expected_status="PASS";
elif [[ "${runtime_timeouts_phase}" == "inspect" ]]; then vay2017_expected_status="PLAN";
elif [[ "${runtime_timeouts_phase}" == "apply" || "${runtime_timeouts_phase}" == "rollback" ]]; then vay2017_expected_status="PASS";
fi
task="$(aws ecs describe-tasks --cluster "${cluster}" --tasks "${task_arn}" --region "${region}" \
  --query 'tasks[0].{exitCode:containers[0].exitCode,reason:stoppedReason}' --output json)"
for _ in {1..10}; do
  messages="$(aws logs get-log-events --log-group-name "${log_group}" --log-stream-name "${log_stream}" \
    --start-from-head --region "${region}" --query 'events[].message' --output json 2>/dev/null || echo '[]')"
  jq -e --arg expected "${vay2017_expected_status}" \
    'if type != "array" then false
      else any(.[]; fromjson? | select(type == "object") | .status == "PASS" or .status == "BLOCKED" or
        ($expected != "" and .status == $expected)) end' <<<"${messages}" >/dev/null 2>&1 && break
  sleep 2
done

if [[ "${mode}" == "--audit-financials-readiness" && "$(jq -r '.exitCode' <<<"${task}")" == "2" ]]; then
  blocked="$(jq -c '.[] | fromjson? | select(.status == "BLOCKED" and .readiness.status == "blocked")' <<<"${messages}")"
  [[ -n "${blocked}" ]] || { echo "Financials readiness task exited without a blocked report." >&2; exit 1; }
  jq -c --arg task_definition "${current_task}" --arg image_digest "${financials_readiness_image_digest}" \
    '. + {sourceTaskDefinition:$task_definition,sourceImageDigest:$image_digest}' <<<"${blocked}"
  exit 2
fi
[[ "$(jq -r '.exitCode' <<<"${task}")" == "0" ]] || {
  echo "Runtime preflight task failed: $(jq -r '.reason' <<<"${task}")" >&2
  jq -r '.[] | fromjson? | select(.status == "FAIL" or .status == "failed" or .status == "COMMITTED_UNVERIFIED" or .status == "UNCERTAIN")
    | if .status == "FAIL" or .status == "failed" then .code else "\(.status) \(.code)" end' <<<"${messages}" >&2
  exit 1
}
if [[ -n "${vay2017_expected_status}" ]]; then
  result="$(jq -c --arg expected "${vay2017_expected_status}" '.[] | fromjson? | select(.status == $expected)' <<<"${messages}")"
else
  result="$(jq -c '.[] | fromjson? | select(.status == "PASS")' <<<"${messages}")"
fi
[[ -n "${result}" ]] || { echo "Runtime preflight exited without its completion report." >&2; exit 1; }
if [[ "${mode}" == "--audit-financials-readiness" ]]; then
  result="$(jq -c --arg task_definition "${current_task}" --arg image_digest "${financials_readiness_image_digest}" \
    '. + {sourceTaskDefinition:$task_definition,sourceImageDigest:$image_digest}' <<<"${result}")"
fi
printf '%s\n' "${result}"
