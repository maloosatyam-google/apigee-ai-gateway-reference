#!/usr/bin/env bash
# Provision Apigee X (non-peered PSC + Global External HTTPS Load Balancer, PAYG
# INTERMEDIATE environments, and API Analytics) ONLY when Apigee is not already
# installed in the configured GCP project.
#
# Supports two provisioning engines (selected via --mode or APIGEE_PROVISIONER in .env):
#   auto      (default) Uses Terraform if installed; falls back to gcloud + REST API automatically
#   terraform Uses ./terraform
#   gcloud    Uses pure gcloud + curl against Apigee REST API v1 (no Terraform needed)
#
# Usage:
#   scripts/provision_apigee.sh                  # no-op if Apigee org exists; provisions otherwise
#   scripts/provision_apigee.sh --gcloud         # force pure gcloud + REST (no Terraform)
#   scripts/provision_apigee.sh --terraform      # force Terraform
#   scripts/provision_apigee.sh --check          # exit 0 if Apigee org exists, exit 1 if missing
#   scripts/provision_apigee.sh --force          # run provisioner even if Apigee org exists
#   scripts/provision_apigee.sh --wait-ssl       # wait for Google-managed SSL cert to become ACTIVE
#   scripts/provision_apigee.sh --destroy        # tear down Apigee + PSC LB resources
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="${ROOT_DIR}/terraform"
# shellcheck source=lib/config.sh
source "${ROOT_DIR}/scripts/lib/config.sh"

export APIGEE_ENV_DEV="${APIGEE_ENV_DEV:-dev}"
export APIGEE_ENV_PROD="${APIGEE_ENV_PROD:-prod}"
PROVISIONER="${APIGEE_PROVISIONER:-auto}"
BILLING_TYPE="${APIGEE_BILLING_TYPE:-PAYG}"
ROUTING="${APIGEE_ROUTING:-external}"
LB_PREFIX="${APIGEE_LB_PREFIX:-apigee}"
PSC_CIDR="${APIGEE_PSC_CIDR:-10.0.0.0/28}"

ACTION="apply"
FORCE=false
WAIT_SSL=false
while [ $# -gt 0 ]; do
  case "$1" in
    --check) ACTION="check" ;;
    --force) FORCE=true ;;
    --wait-ssl) WAIT_SSL=true ;;
    --destroy) ACTION="destroy" ;;
    --gcloud|--no-terraform) PROVISIONER="gcloud" ;;
    --terraform) PROVISIONER="terraform" ;;
    --mode) PROVISIONER="${2:-}"; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "Unknown flag: $1" >&2; exit 2 ;;
  esac
  shift
done

case "$PROVISIONER" in
  auto|terraform|gcloud) ;;
  *) echo "Invalid --mode / APIGEE_PROVISIONER '${PROVISIONER}' (expected: auto, terraform, gcloud)" >&2; exit 2 ;;
esac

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

get_token() {
  gcloud auth print-access-token 2>/dev/null \
    || gcloud auth application-default print-access-token 2>/dev/null \
    || true
}

align_terraform_auth() {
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

# Returns 0 if an active Apigee org exists (and environments exist if resuming local state), 1 otherwise.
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

  if [ "$state" != "ACTIVE" ]; then
    return 1
  fi

  envs_json="$(curl -sS -H "Authorization: Bearer ${token}" -H "x-goog-user-project: ${GCP_PROJECT_ID}" \
    "https://apigee.googleapis.com/v1/organizations/${APIGEE_ORG}/environments" 2>/dev/null || echo "[]")"
  if [ -f "${TF_DIR}/terraform.tfstate" ]; then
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
  else
    # Pre-existing orgs have >= 1 environment; an empty list means an earlier --gcloud run stopped mid-way.
    if ! python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if isinstance(d,list) and len(d)>0 else 1)' "$envs_json" 2>/dev/null; then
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

resolve_engine() {
  if [ "$PROVISIONER" = "terraform" ]; then
    command -v terraform >/dev/null 2>&1 || fail "Terraform not found in PATH. Install Terraform >= 1.5 or re-run with --gcloud."
    echo "terraform"
  elif [ "$PROVISIONER" = "gcloud" ]; then
    echo "gcloud"
  else
    if command -v terraform >/dev/null 2>&1; then
      echo "terraform"
    else
      warn "Terraform not found in PATH — falling back to pure gcloud + Apigee REST API provisioning." >&2
      echo "gcloud"
    fi
  fi
}

# ---------------------------------------------------------------------------
# Engine 1: Terraform (./terraform)
# ---------------------------------------------------------------------------
provision_via_terraform() {
  for cmd in gcloud terraform curl python3; do
    command -v "$cmd" >/dev/null 2>&1 || fail "Missing required command: $cmd"
  done

  if [ ! -f "${TF_DIR}/terraform.tfvars" ]; then
    log "Generating terraform/terraform.tfvars (PSC external HTTPS LB, ${BILLING_TYPE} Intermediate, Analytics)"
    python3 - "${TF_DIR}/terraform.tfvars" "$GCP_PROJECT_ID" "$GCP_REGION" \
      "$BILLING_TYPE" "$ROUTING" \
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

  log "Applying Terraform (Apigee X ${BILLING_TYPE}, Instance, PSC + Global HTTPS LB, Intermediate Envs & Analytics — first run takes ~30-45 min)"
  terraform -chdir="${TF_DIR}" apply -parallelism=1 -auto-approve

  sync_hosts_from_tf_outputs

  log "Apigee X Provisioning Summary (Terraform)"
  echo "  Apigee Org:   $(terraform -chdir="${TF_DIR}" output -raw apigee_org)"
  echo "  Instance:     $(terraform -chdir="${TF_DIR}" output -raw apigee_instance)"
  echo "  Ingress IP:   $(terraform -chdir="${TF_DIR}" output -raw ingress_ip 2>/dev/null || echo 'n/a')"
  echo "  Host (prod):  ${APIGEE_HOST_PROD:-n/a}"
  echo "  Host (dev):   ${APIGEE_HOST_DEV:-n/a}"
}

destroy_via_terraform() {
  for cmd in gcloud terraform curl python3; do
    command -v "$cmd" >/dev/null 2>&1 || fail "Missing required command: $cmd"
  done
  align_terraform_auth
  log "Destroying Terraform-managed Apigee X resources in ${GCP_PROJECT_ID}"
  terraform -chdir="${TF_DIR}" destroy -parallelism=1 -auto-approve
}

# ---------------------------------------------------------------------------
# Engine 2: Pure gcloud + Apigee REST API v1 (no Terraform required)
# ---------------------------------------------------------------------------
apigee_rest() { # method path [json-body]
  local method="$1" url="$2" body="${3:-}" token
  token="$(get_token)"
  if [ -n "$body" ]; then
    curl -sS -X "$method" "$url" \
      -H "Authorization: Bearer ${token}" \
      -H "x-goog-user-project: ${GCP_PROJECT_ID}" \
      -H "Content-Type: application/json" \
      -d "$body"
  else
    curl -sS -X "$method" "$url" \
      -H "Authorization: Bearer ${token}" \
      -H "x-goog-user-project: ${GCP_PROJECT_ID}"
  fi
}

apigee_status() { # url
  local token
  token="$(get_token)"
  curl -sS -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer ${token}" \
    -H "x-goog-user-project: ${GCP_PROJECT_ID}" \
    "$1"
}

wait_apigee_op() { # label op_json
  local label="$1" op_json="$2" op_name elapsed=0
  op_name="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
if "error" in d:
    sys.stderr.write("Apigee API error: " + json.dumps(d["error"]) + "\n")
    sys.exit(2)
print(d.get("name", ""))
' "$op_json")"
  if [ -z "$op_name" ]; then
    ok "$label completed"
    return 0
  fi
  echo "  waiting on ${op_name} (${label})..."
  while true; do
    local cur state
    cur="$(apigee_rest GET "https://apigee.googleapis.com/v1/${op_name}")"
    state="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
if "error" in d:
    print("ERROR:" + json.dumps(d["error"]))
elif d.get("done"):
    print("DONE")
else:
    print("PENDING")
' "$cur")"
    case "$state" in
      DONE) ok "$label ready (${elapsed}s)"; return 0 ;;
      ERROR:*) fail "$label failed: ${state#ERROR:}" ;;
    esac
    sleep 15
    elapsed=$((elapsed + 15))
    if (( elapsed % 60 == 0 )); then
      echo "    still provisioning ${label} (${elapsed}s elapsed)..."
    fi
  done
}

provision_via_gcloud() {
  for cmd in gcloud curl python3; do
    command -v "$cmd" >/dev/null 2>&1 || fail "Missing required command: $cmd"
  done
  local gc_base=(gcloud --project "${GCP_PROJECT_ID}" --quiet)
  local api_base="https://apigee.googleapis.com/v1/organizations/${APIGEE_ORG}"

  log "1/7 Enabling Google Cloud APIs on ${GCP_PROJECT_ID}"
  "${gc_base[@]}" services enable \
    serviceusage.googleapis.com \
    cloudresourcemanager.googleapis.com \
    apigee.googleapis.com \
    apihub.googleapis.com \
    compute.googleapis.com
  ok "Core APIs enabled"

  log "2/7 Apigee X Organization (${APIGEE_ORG}, ${BILLING_TYPE}, PSC non-peered)"
  if [ "$(apigee_status "${api_base}")" = "200" ]; then
    ok "Organization ${APIGEE_ORG} already exists"
  else
    local org_body op
    org_body="$(python3 -c '
import json, sys
proj, region, billing = sys.argv[1:]
print(json.dumps({
    "name": proj,
    "displayName": proj,
    "description": f"Apigee X ({billing}) AI & MCP Tools Gateway",
    "runtimeType": "CLOUD",
    "billingType": billing,
    "disableVpcPeering": True,
    "analyticsRegion": region,
}))
' "$GCP_PROJECT_ID" "$GCP_REGION" "$BILLING_TYPE")"
    op="$(apigee_rest POST "https://apigee.googleapis.com/v1/organizations?parent=projects/${GCP_PROJECT_ID}" "$org_body")"
    wait_apigee_op "Apigee organization ${APIGEE_ORG}" "$op"
  fi

  log "3/7 PSC Consumer Network & Ingress IP"
  local net_name="${LB_PREFIX}-psc-network"
  local sub_name="${LB_PREFIX}-psc-subnet"
  local lb_ip=""
  if [ "$ROUTING" = "external" ] || [ "$ROUTING" = "internal" ]; then
    if "${gc_base[@]}" compute networks describe "$net_name" >/dev/null 2>&1; then
      ok "VPC network ${net_name} exists"
    else
      "${gc_base[@]}" compute networks create "$net_name" --subnet-mode=custom >/dev/null
      ok "Created VPC network ${net_name}"
    fi
    if "${gc_base[@]}" compute networks subnets describe "$sub_name" --region="${GCP_REGION}" >/dev/null 2>&1; then
      ok "Subnet ${sub_name} exists"
    else
      "${gc_base[@]}" compute networks subnets create "$sub_name" \
        --network="$net_name" --region="${GCP_REGION}" --range="${PSC_CIDR}" >/dev/null
      ok "Created subnet ${sub_name} (${PSC_CIDR})"
    fi
  fi
  if [ "$ROUTING" = "external" ]; then
    local ip_name="${LB_PREFIX}-ip"
    if ! "${gc_base[@]}" compute addresses describe "$ip_name" --global >/dev/null 2>&1; then
      "${gc_base[@]}" compute addresses create "$ip_name" --ip-version=IPV4 --global >/dev/null
    fi
    lb_ip="$("${gc_base[@]}" compute addresses describe "$ip_name" --global --format='value(address)')"
    ok "Global External IP ${ip_name}: ${lb_ip}"
  elif [ "$ROUTING" = "internal" ]; then
    local ip_name="${LB_PREFIX}-psc-ip"
    if ! "${gc_base[@]}" compute addresses describe "$ip_name" --region="${GCP_REGION}" >/dev/null 2>&1; then
      "${gc_base[@]}" compute addresses create "$ip_name" --region="${GCP_REGION}" --subnet="$sub_name" >/dev/null
    fi
    lb_ip="$("${gc_base[@]}" compute addresses describe "$ip_name" --region="${GCP_REGION}" --format='value(address)')"
    ok "Internal PSC IP ${ip_name}: ${lb_ip}"
  fi

  log "4/7 Apigee X Runtime Instance (${GCP_REGION} — first run takes ~25-35 min)"
  if [ "$(apigee_status "${api_base}/instances/${GCP_REGION}")" = "200" ]; then
    ok "Instance ${GCP_REGION} already exists"
  else
    local inst_body op
    inst_body="$(python3 -c '
import json, sys
proj, region = sys.argv[1:]
print(json.dumps({"name": region, "location": region, "consumerAcceptList": [proj]}))
' "$GCP_PROJECT_ID" "$GCP_REGION")"
    op="$(apigee_rest POST "${api_base}/instances" "$inst_body")"
    wait_apigee_op "Apigee instance ${GCP_REGION}" "$op"
  fi
  local inst_json service_attachment
  inst_json="$(apigee_rest GET "${api_base}/instances/${GCP_REGION}")"
  service_attachment="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("serviceAttachment",""))' "$inst_json")"
  [ -n "$service_attachment" ] || fail "Could not resolve serviceAttachment on instance ${GCP_REGION}"
  ok "PSC Service Attachment: ${service_attachment}"

  log "5/7 Apigee Environments (${APIGEE_ENV_DEV}, ${APIGEE_ENV_PROD}), Instance Attachments & Analytics"
  local envs=("$APIGEE_ENV_DEV")
  [ "$APIGEE_ENV_PROD" != "$APIGEE_ENV_DEV" ] && envs+=("$APIGEE_ENV_PROD")
  local attached_envs
  attached_envs="$(apigee_rest GET "${api_base}/instances/${GCP_REGION}/attachments" \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print("\n".join(a.get("environment","") for a in d.get("attachments",[]) if isinstance(d,dict)))' 2>/dev/null || true)"

  local env
  for env in "${envs[@]}"; do
    [ -n "$env" ] || continue
    if [ "$(apigee_status "${api_base}/environments/${env}")" = "200" ]; then
      ok "Environment ${env} exists"
    else
      local env_body op
      env_body="$(python3 -c '
import json, sys
env, billing = sys.argv[1:]
body = {"name": env, "displayName": env, "description": "INTERMEDIATE environment" if billing == "PAYG" else "Environment"}
if billing == "PAYG":
    body["type"] = "INTERMEDIATE"
print(json.dumps(body))
' "$env" "$BILLING_TYPE")"
      op="$(apigee_rest POST "${api_base}/environments" "$env_body")"
      wait_apigee_op "Environment ${env}" "$op"
    fi

    if grep -qx "$env" <<<"$attached_envs"; then
      ok "Instance attachment ${env} exists"
    else
      local op
      op="$(apigee_rest POST "${api_base}/instances/${GCP_REGION}/attachments" "{\"environment\":\"${env}\"}")"
      wait_apigee_op "Attach ${env} -> ${GCP_REGION}" "$op"
    fi

    if [ "$BILLING_TYPE" = "PAYG" ]; then
      local analytics_on
      analytics_on="$(apigee_rest GET "${api_base}/environments/${env}/addonsConfig" \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print("true" if isinstance(d,dict) and d.get("analyticsConfig",{}).get("enabled") else "false")' 2>/dev/null || echo "false")"
      if [ "$analytics_on" = "true" ]; then
        ok "API Analytics enabled on ${env}"
      else
        local op
        op="$(apigee_rest POST "${api_base}/environments/${env}/addonsConfig:setAddonEnablement" '{"analyticsEnabled":true}')"
        wait_apigee_op "Enable API Analytics on ${env}" "$op"
      fi
    fi
  done

  log "6/7 Apigee Environment Groups & Hostnames"
  local ip_dash="${lb_ip//./-}"
  local all_domains=()
  for env in "${envs[@]}"; do
    [ -n "$env" ] || continue
    local grp="${env}-group" host=""
    if [ "$env" = "$APIGEE_ENV_PROD" ] && ! is_placeholder_host "${APIGEE_HOST_PROD:-}"; then
      host="$APIGEE_HOST_PROD"
    elif [ "$env" = "$APIGEE_ENV_DEV" ] && ! is_placeholder_host "${APIGEE_HOST_DEV:-}"; then
      host="$APIGEE_HOST_DEV"
    elif [ "$ROUTING" = "external" ] && [ -n "$ip_dash" ]; then
      host="${grp}.${ip_dash}.nip.io"
    else
      host="${grp}.${GCP_PROJECT_ID}.internal"
    fi
    all_domains+=("$host")

    if [ "$(apigee_status "${api_base}/envgroups/${grp}")" = "200" ]; then
      ok "EnvGroup ${grp} exists (${host})"
    else
      local grp_body op
      grp_body="$(python3 -c 'import json,sys; print(json.dumps({"name":sys.argv[1],"hostnames":[sys.argv[2]]}))' "$grp" "$host")"
      op="$(apigee_rest POST "${api_base}/envgroups" "$grp_body")"
      wait_apigee_op "EnvGroup ${grp}" "$op"
    fi

    local grp_atts
    grp_atts="$(apigee_rest GET "${api_base}/envgroups/${grp}/attachments" \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); print("\n".join(a.get("environment","") for a in d.get("envgroupAttachments",[]) if isinstance(d,dict)))' 2>/dev/null || true)"
    if grep -qx "$env" <<<"$grp_atts"; then
      ok "EnvGroup attachment ${grp} -> ${env} exists"
    else
      local op
      op="$(apigee_rest POST "${api_base}/envgroups/${grp}/attachments" "{\"environment\":\"${env}\"}")"
      wait_apigee_op "Attach ${env} -> ${grp}" "$op"
    fi

    if [ "$env" = "$APIGEE_ENV_PROD" ] && is_placeholder_host "${APIGEE_HOST_PROD:-}"; then
      set_env APIGEE_HOST_PROD "$host"
      ok "Wrote APIGEE_HOST_PROD=${host} to .env"
    fi
    if [ "$env" = "$APIGEE_ENV_DEV" ] && is_placeholder_host "${APIGEE_HOST_DEV:-}"; then
      set_env APIGEE_HOST_DEV "$host"
      ok "Wrote APIGEE_HOST_DEV=${host} to .env"
    fi
  done
  if [ "$APIGEE_ENV_PROD" = "$APIGEE_ENV_DEV" ] && is_placeholder_host "${APIGEE_HOST_PROD:-}" && ! is_placeholder_host "${APIGEE_HOST_DEV:-}"; then
    set_env APIGEE_HOST_PROD "$APIGEE_HOST_DEV"
  fi

  log "7/7 Northbound Routing (${ROUTING})"
  if [ "$ROUTING" = "external" ]; then
    local neg="${LB_PREFIX}-neg"
    local backend="${LB_PREFIX}-backend"
    local urlmap="${LB_PREFIX}-urlmap"
    local proxy="${LB_PREFIX}-https-proxy"
    local fwd="${LB_PREFIX}-fwd-rule"
    local domains_csv cert_hash cert_name
    domains_csv="$(IFS=,; echo "${all_domains[*]}")"
    cert_hash="$(python3 -c 'import hashlib,sys; print(hashlib.md5(sys.argv[1].encode()).hexdigest()[:6])' "$domains_csv")"
    cert_name="${LB_PREFIX}-cert-${cert_hash}"

    if "${gc_base[@]}" compute network-endpoint-groups describe "$neg" --region="${GCP_REGION}" >/dev/null 2>&1; then
      ok "PSC NEG ${neg} exists"
    else
      "${gc_base[@]}" compute network-endpoint-groups create "$neg" \
        --network-endpoint-type=private-service-connect \
        --psc-target-service="${service_attachment}" \
        --region="${GCP_REGION}" \
        --network="$net_name" \
        --subnet="$sub_name" >/dev/null
      ok "Created PSC NEG ${neg}"
    fi

    if "${gc_base[@]}" compute backend-services describe "$backend" --global >/dev/null 2>&1; then
      ok "Backend service ${backend} exists"
    else
      "${gc_base[@]}" compute backend-services create "$backend" \
        --load-balancing-scheme=EXTERNAL_MANAGED \
        --protocol=HTTPS \
        --timeout=300 \
        --global >/dev/null
      "${gc_base[@]}" compute backend-services add-backend "$backend" \
        --network-endpoint-group="$neg" \
        --network-endpoint-group-region="${GCP_REGION}" \
        --global >/dev/null
      ok "Created backend service ${backend} -> ${neg}"
    fi

    if "${gc_base[@]}" compute url-maps describe "$urlmap" >/dev/null 2>&1; then
      ok "URL map ${urlmap} exists"
    else
      "${gc_base[@]}" compute url-maps create "$urlmap" --default-service="$backend" >/dev/null
      ok "Created URL map ${urlmap}"
    fi

    if "${gc_base[@]}" compute ssl-certificates describe "$cert_name" --global >/dev/null 2>&1; then
      ok "Managed SSL certificate ${cert_name} exists (${domains_csv})"
    else
      "${gc_base[@]}" compute ssl-certificates create "$cert_name" --domains="$domains_csv" --global >/dev/null
      ok "Created managed SSL certificate ${cert_name} (${domains_csv})"
    fi

    if "${gc_base[@]}" compute target-https-proxies describe "$proxy" >/dev/null 2>&1; then
      ok "Target HTTPS proxy ${proxy} exists"
    else
      "${gc_base[@]}" compute target-https-proxies create "$proxy" \
        --url-map="$urlmap" --ssl-certificates="$cert_name" >/dev/null
      ok "Created target HTTPS proxy ${proxy}"
    fi

    if "${gc_base[@]}" compute forwarding-rules describe "$fwd" --global >/dev/null 2>&1; then
      ok "Global forwarding rule ${fwd} exists"
    else
      "${gc_base[@]}" compute forwarding-rules create "$fwd" \
        --load-balancing-scheme=EXTERNAL_MANAGED \
        --network-tier=PREMIUM \
        --address="${LB_PREFIX}-ip" \
        --global \
        --target-https-proxy="$proxy" \
        --ports=443 >/dev/null
      ok "Created global HTTPS forwarding rule ${fwd} (${lb_ip}:443)"
    fi
  elif [ "$ROUTING" = "internal" ]; then
    local ep="${LB_PREFIX}-psc-endpoint"
    if "${gc_base[@]}" compute forwarding-rules describe "$ep" --region="${GCP_REGION}" >/dev/null 2>&1; then
      ok "Internal PSC endpoint ${ep} exists"
    else
      "${gc_base[@]}" compute forwarding-rules create "$ep" \
        --region="${GCP_REGION}" \
        --network="$net_name" \
        --address="${LB_PREFIX}-psc-ip" \
        --target-service-attachment="${service_attachment}" >/dev/null
      ok "Created internal PSC endpoint ${ep} (${lb_ip})"
    fi
  fi

  log "Apigee X Provisioning Summary (gcloud + REST)"
  echo "  Apigee Org:   ${APIGEE_ORG}"
  echo "  Instance:     ${GCP_REGION}"
  echo "  Ingress IP:   ${lb_ip:-n/a}"
  echo "  Host (prod):  ${APIGEE_HOST_PROD:-n/a}"
  echo "  Host (dev):   ${APIGEE_HOST_DEV:-n/a}"
}

destroy_via_gcloud() {
  local gc_base=(gcloud --project "${GCP_PROJECT_ID}" --quiet)
  log "Destroying gcloud-managed PSC Load Balancer & Apigee X resources in ${GCP_PROJECT_ID}"
  "${gc_base[@]}" compute forwarding-rules delete "${LB_PREFIX}-fwd-rule" --global 2>/dev/null || true
  "${gc_base[@]}" compute forwarding-rules delete "${LB_PREFIX}-psc-endpoint" --region="${GCP_REGION}" 2>/dev/null || true
  "${gc_base[@]}" compute target-https-proxies delete "${LB_PREFIX}-https-proxy" 2>/dev/null || true
  "${gc_base[@]}" compute url-maps delete "${LB_PREFIX}-urlmap" 2>/dev/null || true
  local c
  for c in $("${gc_base[@]}" compute ssl-certificates list --filter="name~^${LB_PREFIX}-cert-" --format="value(name)" 2>/dev/null || true); do
    "${gc_base[@]}" compute ssl-certificates delete "$c" --global 2>/dev/null || true
  done
  "${gc_base[@]}" compute backend-services delete "${LB_PREFIX}-backend" --global 2>/dev/null || true
  "${gc_base[@]}" compute network-endpoint-groups delete "${LB_PREFIX}-neg" --region="${GCP_REGION}" 2>/dev/null || true
  "${gc_base[@]}" compute addresses delete "${LB_PREFIX}-ip" --global 2>/dev/null || true
  "${gc_base[@]}" compute addresses delete "${LB_PREFIX}-psc-ip" --region="${GCP_REGION}" 2>/dev/null || true
  "${gc_base[@]}" compute networks subnets delete "${LB_PREFIX}-psc-subnet" --region="${GCP_REGION}" 2>/dev/null || true
  "${gc_base[@]}" compute networks delete "${LB_PREFIX}-psc-network" 2>/dev/null || true
  apigee_rest DELETE "https://apigee.googleapis.com/v1/organizations/${APIGEE_ORG}" >/dev/null 2>&1 || true
  ok "Destroy commands completed"
}

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------
if [ "$ACTION" = "destroy" ]; then
  if [ "$PROVISIONER" = "gcloud" ] || { [ "$PROVISIONER" = "auto" ] && [ ! -f "${TF_DIR}/terraform.tfstate" ]; }; then
    destroy_via_gcloud
  else
    destroy_via_terraform
  fi
  exit 0
fi

APIGEE_ORG_STATE=""
if check_apigee_installed; then
  if [ "$ACTION" = "check" ]; then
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
  if [ "$ACTION" = "check" ]; then
    warn "No complete Apigee X installation found for '${APIGEE_ORG}'"
    exit 1
  fi
fi

ENGINE="$(resolve_engine)"
if [ "$ENGINE" = "terraform" ]; then
  provision_via_terraform
else
  provision_via_gcloud
fi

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
