#!/usr/bin/env bash
# Provision Apigee X (non-peered PSC + Global External HTTPS Load Balancer, PAYG
# INTERMEDIATE environments, and API Analytics) ONLY when Apigee is not already
# installed in the configured GCP project.
#
#   scripts/provision_apigee.sh            # no-op if Apigee org exists; provisions via Terraform otherwise
#   scripts/provision_apigee.sh --check    # exit 0 if Apigee org exists, exit 1 if missing
#   scripts/provision_apigee.sh --force    # run Terraform apply even if Apigee org exists
#   scripts/provision_apigee.sh --wait-ssl # wait for Google-managed SSL cert to become ACTIVE
#   scripts/provision_apigee.sh --destroy  # tear down Terraform-managed Apigee resources
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="${ROOT_DIR}/terraform"
# shellcheck source=lib/config.sh
source "${ROOT_DIR}/scripts/lib/config.sh"

export APIGEE_ENV_DEV="${APIGEE_ENV_DEV:-dev}"
export APIGEE_ENV_PROD="${APIGEE_ENV_PROD:-prod}"

MODE="apply"
FORCE=false
WAIT_SSL=false
for arg in "$@"; do
  case "$arg" in
    --check) MODE="check" ;;
    --force) FORCE=true ;;
    --wait-ssl) WAIT_SSL=true ;;
    --destroy) MODE="destroy" ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "Unknown flag: $arg" >&2; exit 2 ;;
  esac
done

log()  { printf "\n\033[1;34m==>\033[0m %s\n" "$*"; }
ok()   { printf "  \033[1;32m[OK]\033[0m %s\n" "$*"; }
warn() { printf "  \033[1;33m[WARN]\033[0m %s\n" "$*"; }
fail() { printf "  \033[1;31m[FAIL]\033[0m %s\n" "$*" >&2; exit 1; }

require_config GCP_PROJECT_ID GCP_REGION APIGEE_ORG
if [ "$GCP_PROJECT_ID" = "your-gcp-project" ]; then
  fail "GCP_PROJECT_ID is still set to the placeholder 'your-gcp-project'. Update .env first."
fi

is_placeholder_host() {
  local h="${1:-}"
  [ -z "$h" ] || [[ "$h" == *.example.com ]] || [ "$h" = "example.com" ]
}

set_env() {
  local key="$1" val="$2" f="${ROOT_DIR}/.env"
  touch "$f"
  if grep -q "^${key}=" "$f"; then
    python3 - "$f" "$key" "$val" <<'PY'
import re, sys
f, k, v = sys.argv[1:]
s = open(f).read()
s = re.sub(rf'^{k}=.*$', f'{k}="{v}"', s, flags=re.M)
open(f, 'w').write(s)
PY
  else
    echo "${key}=\"${val}\"" >> "$f"
  fi
  export "${key}=${val}"
}

align_terraform_auth() {
  # Align Terraform credentials with the active gcloud CLI account when ADC is unset or logged into a different user.
  if [ -z "${GOOGLE_OAUTH_ACCESS_TOKEN:-}" ] && [ -z "${GOOGLE_APPLICATION_CREDENTIALS:-}" ]; then
    local cli_acct adc_token adc_acct=""
    cli_acct="$(gcloud config get-value account 2>/dev/null || true)"
    adc_token="$(gcloud auth application-default print-access-token 2>/dev/null || true)"
    if [ -n "$adc_token" ]; then
      adc_acct="$(curl -s "https://oauth2.googleapis.com/tokeninfo?access_token=${adc_token}" \
        | python3 -c "import json,sys; print(json.load(sys.stdin).get('email',''))" 2>/dev/null || true)"
    fi
    if [ -n "$cli_acct" ] && [ "$cli_acct" != "$adc_acct" ]; then
      warn "ADC account (${adc_acct:-none}) differs from active gcloud account (${cli_acct}); using gcloud CLI access token for Terraform."
      GOOGLE_OAUTH_ACCESS_TOKEN="$(gcloud auth print-access-token)"
      export GOOGLE_OAUTH_ACCESS_TOKEN
    fi
  fi
}

get_token() {
  gcloud auth print-access-token 2>/dev/null \
    || gcloud auth application-default print-access-token 2>/dev/null \
    || true
}

# Returns 0 if an active Apigee org (with required envs when Terraform state is present) exists, 1 otherwise.
check_apigee_installed() {
  local token code tmp state envs_json
  token="$(get_token)"
  [ -n "$token" ] || fail "Not authenticated with gcloud. Run 'gcloud auth login' first."
  tmp="$(mktemp)"
  code="$(curl -sS -o "$tmp" -w "%{http_code}" \
    -H "Authorization: Bearer ${token}" \
    -H "x-goog-user-project: ${GCP_PROJECT_ID}" \
    "https://apigee.googleapis.com/v1/organizations/${APIGEE_ORG}" 2>/dev/null || echo "000")"
  if [ "$code" != "200" ]; then
    rm -f "$tmp"
    return 1
  fi
  state="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("state","UNKNOWN"))' "$tmp" 2>/dev/null || echo "UNKNOWN")"
  rm -f "$tmp"

  # If local Terraform state exists from an earlier run, ensure environments finished provisioning too.
  if [ -f "${TF_DIR}/terraform.tfstate" ]; then
    envs_json="$(curl -sS -H "Authorization: Bearer ${token}" -H "x-goog-user-project: ${GCP_PROJECT_ID}" \
      "https://apigee.googleapis.com/v1/organizations/${APIGEE_ORG}/environments" 2>/dev/null || echo "[]")"
    if ! python3 - "$envs_json" "$APIGEE_ENV_DEV" "$APIGEE_ENV_PROD" <<'PY'; then
import json, sys
try:
    have = set(json.loads(sys.argv[1]))
except Exception:
    sys.exit(1)
need = {e for e in sys.argv[2:] if e}
sys.exit(0 if need.issubset(have) else 1)
PY
      return 1
    fi
  fi

  APIGEE_ORG_STATE="$state"
  return 0
}

sync_hosts_from_tf_outputs() {
  command -v terraform >/dev/null 2>&1 || return 0
  [ -f "${TF_DIR}/terraform.tfstate" ] || return 0
  local hosts_json prod_host dev_host
  hosts_json="$(terraform -chdir="${TF_DIR}" output -json environment_hosts 2>/dev/null || echo "{}")"
  prod_host="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get(sys.argv[2],""))' "$hosts_json" "$APIGEE_ENV_PROD" 2>/dev/null || true)"
  dev_host="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get(sys.argv[2],""))' "$hosts_json" "$APIGEE_ENV_DEV" 2>/dev/null || true)"
  if [ -n "$prod_host" ] && is_placeholder_host "${APIGEE_HOST_PROD:-}"; then
    set_env APIGEE_HOST_PROD "$prod_host"
    ok "Wrote APIGEE_HOST_PROD=${prod_host} to .env"
  fi
  if [ -n "$dev_host" ] && is_placeholder_host "${APIGEE_HOST_DEV:-}"; then
    set_env APIGEE_HOST_DEV "$dev_host"
    ok "Wrote APIGEE_HOST_DEV=${dev_host} to .env"
  fi
}

if [ "$MODE" = "destroy" ]; then
  for cmd in gcloud terraform curl python3; do
    command -v "$cmd" >/dev/null 2>&1 || fail "Missing required command: $cmd"
  done
  align_terraform_auth
  log "Destroying Terraform-managed Apigee X resources in ${GCP_PROJECT_ID}"
  terraform -chdir="${TF_DIR}" destroy -parallelism=1 -auto-approve
  exit 0
fi

APIGEE_ORG_STATE=""
if check_apigee_installed; then
  if [ "$MODE" = "check" ]; then
    ok "Apigee X organization '${APIGEE_ORG}' is installed (state: ${APIGEE_ORG_STATE})"
    exit 0
  fi
  if ! $FORCE; then
    ok "Apigee X organization '${APIGEE_ORG}' is already installed (state: ${APIGEE_ORG_STATE}) — skipping Apigee provisioning."
    sync_hosts_from_tf_outputs
    exit 0
  fi
  warn "Apigee X organization '${APIGEE_ORG}' exists, proceeding anyway because --force was set."
else
  if [ "$MODE" = "check" ]; then
    warn "No complete Apigee X installation found for '${APIGEE_ORG}'"
    exit 1
  fi
fi

log "Checking prerequisites for Apigee X Terraform provisioning"
for cmd in gcloud terraform curl python3; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing required command: $cmd (required to provision Apigee X when none is installed)"
  ok "$cmd found"
done

if [ ! -f "${TF_DIR}/terraform.tfvars" ]; then
  log "Generating terraform/terraform.tfvars (PSC external HTTPS LB, PAYG Intermediate, Analytics)"
  python3 - "${TF_DIR}/terraform.tfvars" "$GCP_PROJECT_ID" "$GCP_REGION" \
    "${APIGEE_BILLING_TYPE:-PAYG}" "${APIGEE_ROUTING:-external}" \
    "$APIGEE_ENV_DEV" "$APIGEE_ENV_PROD" "${APIGEE_HOST_DEV:-}" "${APIGEE_HOST_PROD:-}" <<'PY'
import json, sys

out, proj, region, billing, routing, env_dev, env_prod, host_dev, host_prod = sys.argv[1:]

def real_host(h):
    return bool(h) and h != "example.com" and not h.endswith(".example.com")

envs = []
for e in (env_dev, env_prod):
    if e and e not in envs:
        envs.append(e)

lines = [
    f'project_id   = {json.dumps(proj)}',
    f'region       = {json.dumps(region)}',
    f'billing_type = {json.dumps(billing)}',
    f'routing      = {json.dumps(routing)}',
    '',
    'environments = {',
]
for e in envs:
    lines.append(f'  {json.dumps(e)} = {{ type = "INTERMEDIATE", analytics = true }}')
lines.append('}')

custom_hosts = {}
if env_dev and real_host(host_dev):
    custom_hosts[f"{env_dev}-group"] = [host_dev]
if env_prod and real_host(host_prod):
    grp = f"{env_prod}-group"
    if grp not in custom_hosts:
        custom_hosts[grp] = [host_prod]
    elif host_prod not in custom_hosts[grp]:
        custom_hosts[grp].append(host_prod)

if custom_hosts:
    lines.append('')
    lines.append('envgroup_hostnames = {')
    for g, hs in custom_hosts.items():
        lines.append(f'  {json.dumps(g)} = {json.dumps(hs)}')
    lines.append('}')

with open(out, "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines) + "\n")
PY
  ok "Created terraform/terraform.tfvars for project ${GCP_PROJECT_ID} (${GCP_REGION})"
fi

align_terraform_auth

log "Bootstrapping Service Usage & Cloud Resource Manager APIs on ${GCP_PROJECT_ID}"
gcloud services enable serviceusage.googleapis.com cloudresourcemanager.googleapis.com --project="${GCP_PROJECT_ID}" --quiet
ok "Bootstrap APIs enabled"

log "Initializing Terraform"
terraform -chdir="${TF_DIR}" init -upgrade=false

log "Applying Terraform (Apigee X PAYG, Instance, PSC + Global HTTPS LB, Intermediate Envs & Analytics — first run takes ~30-45 min)"
terraform -chdir="${TF_DIR}" apply -parallelism=1 -auto-approve

sync_hosts_from_tf_outputs

log "Apigee X Provisioning Summary"
echo "  Apigee Org:   $(terraform -chdir="${TF_DIR}" output -raw apigee_org)"
echo "  Instance:     $(terraform -chdir="${TF_DIR}" output -raw apigee_instance)"
echo "  Ingress IP:   $(terraform -chdir="${TF_DIR}" output -raw ingress_ip 2>/dev/null || echo 'n/a')"
echo "  Host (prod):  ${APIGEE_HOST_PROD:-n/a}"
echo "  Host (dev):   ${APIGEE_HOST_DEV:-n/a}"

if $WAIT_SSL && [ -n "${APIGEE_HOST_PROD:-}" ] && ! is_placeholder_host "${APIGEE_HOST_PROD}"; then
  MAX_WAIT="${SSL_WAIT_SECONDS:-1200}"
  ELAPSED=0
  log "Waiting for HTTPS Load Balancer & Google-managed SSL Certificate (${APIGEE_HOST_PROD})"
  while true; do
    PROBE_CODE="$(curl -4 -s -o /dev/null -w "%{http_code}" --connect-timeout 5 --max-time 10 \
      "https://${APIGEE_HOST_PROD}/" 2>/dev/null || true)"
    if [ -n "$PROBE_CODE" ] && [ "$PROBE_CODE" != "000" ]; then
      ok "HTTPS endpoint is live on ${APIGEE_HOST_PROD} (HTTP ${PROBE_CODE})"
      break
    fi
    if [ "$ELAPSED" -ge "$MAX_WAIT" ]; then
      warn "SSL certificate is still provisioning after ${MAX_WAIT}s; continuing (Google-managed certs finish asynchronously)."
      break
    fi
    CERT_STATUS="$(gcloud compute ssl-certificates list --project="${GCP_PROJECT_ID}" \
      --filter="managed.domains:${APIGEE_HOST_PROD}" --format="value(name,managed.status)" 2>/dev/null | head -n 1 || true)"
    echo "  waiting (${ELAPSED}s/${MAX_WAIT}s) — cert: ${CERT_STATUS:-pending}"
    sleep 30
    ELAPSED=$((ELAPSED + 30))
  done
fi
