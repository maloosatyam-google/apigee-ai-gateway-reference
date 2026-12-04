#!/usr/bin/env bash
# Modular deployment orchestrator for the Apigee AI & MCP Tools Gateway Reference.
# Provisions Apigee X automatically (Terraform or gcloud+REST fallback) ONLY if no
# Apigee organization is installed yet, and lets you pick exactly which modules to deploy.
#
# Quick start:
#   cp .env.example .env && $EDITOR .env
#   scripts/bootstrap.sh --list                       # list profiles & modules
#   scripts/bootstrap.sh --select                     # interactive component checklist
#   scripts/bootstrap.sh --check                      # read-only: check selected modules
#   scripts/bootstrap.sh --dry-run                    # preview resolved execution plan
#   scripts/bootstrap.sh                              # deploy full stack (or DEPLOY_PROFILE in .env)
#
# Profiles (--profile <name> or DEPLOY_PROFILE in .env):
#   full          Everything (AI Gateway + Model Armor + Semantic Cache + MCP Tools + UI)
#   fast          Everything EXCEPT Vertex AI Vector Search (skips ~30-60m index deploy; alias: ai-no-cache)
#   minimal       Core AI Gateway + rate card + AI products only (no Vector Search, Model Armor, MCP, or UI)
#   ai-only       Full AI Gateway (Model Armor + Semantic Cache + AI products), no MCP backends/proxies or UI
#   mcp-only      Cloud Run REST backends + REST proxies + MCP tool products only
#   headless      Full AI Gateway + MCP Tools backends/proxies/products, without the Cloud Run UI
#
# Granular module selection (combine with any profile):
#   scripts/bootstrap.sh --skip vectorsearch,ui       # deploy everything except Semantic Cache & UI
#   scripts/bootstrap.sh --only ai-gateway,ai-products
#   scripts/bootstrap.sh proxies products             # positional module/alias names also supported
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/config.sh
source "${ROOT}/scripts/lib/config.sh"
export APIGEE_ENV_DEV="${APIGEE_ENV_DEV:-dev}"
export APIGEE_ENV_PROD="${APIGEE_ENV_PROD:-prod}"

ALL_MODULES=(
  apis
  apigee
  iam
  modelarmor
  vectorsearch
  datacollectors
  backends
  kvms
  ai-gateway
  mcp-proxies
  ai-products
  mcp-products
  ui
)

module_desc() {
  case "$1" in
    apis)           echo "Enable required Google Cloud APIs" ;;
    apigee)         echo "Apigee X org, PAYG Intermediate envs & PSC LB (runs only if absent)" ;;
    iam)            echo "Service accounts (UI + proxy runtime) & IAM roles" ;;
    modelarmor)     echo "Model Armor prompt & response sanitization templates" ;;
    vectorsearch)   echo "Vertex AI Vector Search semantic cache (~30-60m first run)" ;;
    datacollectors) echo "Apigee LLM token & model analytics data collectors (dc_*)" ;;
    backends)       echo "Cloud Run REST backends (customer-service-api, business-insights-api)" ;;
    kvms)           echo "Apigee KVMs (ai-model-rates, customer-tools-config)" ;;
    ai-gateway)     echo "Deploy ai-gateway-v1 proxy bundle (dev & prod)" ;;
    mcp-proxies)    echo "Deploy customer-service-v1 & business-insights-v1 REST proxies" ;;
    ai-products)    echo "AI persona products, developer apps & optional monetization" ;;
    mcp-products)   echo "MCP tool products & persona app bindings" ;;
    ui)             echo "Cloud Run interactive Demo UI playground" ;;
  esac
}

print_catalog() {
  cat <<'EOF'
Profiles (--profile <name> or DEPLOY_PROFILE=<name> in .env):
  full          All modules (AI Gateway, Model Armor, Semantic Cache, MCP Tools, UI)
  fast          All modules except vectorsearch (skips ~30-60m Vector Search deploy; alias: ai-no-cache)
  minimal       Core AI Gateway + rate card + AI products only (fastest; no Vector Search, Model Armor, MCP, or UI)
  ai-only       Full AI Gateway (Model Armor + Semantic Cache + AI products), no MCP tools or UI
  mcp-only      Cloud Run REST backends + REST proxies + MCP tool products only
  headless      Full AI Gateway + MCP Tools without the Cloud Run Demo UI

Modules (use with --only <csv>, --skip <csv>, --select, or positional args):
EOF
  local m
  for m in "${ALL_MODULES[@]}"; do
    printf "  %-16s %s\n" "$m" "$(module_desc "$m")"
  done
  cat <<'EOF'

Composite aliases:
  proxies          ai-gateway + mcp-proxies
  products         ai-products + mcp-products
  mcp-tools        backends + mcp-proxies + mcp-products
  semantic-cache   vectorsearch (alias: cache)

Environment toggles (.env):
  DEPLOY_PROFILE=full|fast|minimal|ai-only|mcp-only|headless
  DEPLOY_APIGEE=auto|false          DEPLOY_AI_GATEWAY=true|false
  DEPLOY_MODEL_ARMOR=true|false     DEPLOY_SEMANTIC_CACHE=true|false
  DEPLOY_MCP_TOOLS=true|false       DEPLOY_MONETIZATION=true|false
  DEPLOY_UI=true|false
EOF
}

is_false() {
  local v="${1:-}"
  v="$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')"
  case "$v" in 0|false|no|off|skip) return 0 ;; *) return 1 ;; esac
}

CHECK=false
DRY_RUN=false
INTERACTIVE=false
PROFILE="${DEPLOY_PROFILE:-full}"
ONLY_RAW=()
SKIP_RAW=()

while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK=true ;;
    --dry-run) DRY_RUN=true ;;
    --select|-i|--interactive) INTERACTIVE=true ;;
    --list|--list-modules) print_catalog; exit 0 ;;
    --profile|-p) PROFILE="${2:-}"; shift ;;
    --profile=*) PROFILE="${1#*=}" ;;
    --only) IFS=',' read -r -a _items <<<"${2:-}"; ONLY_RAW+=("${_items[@]}"); shift ;;
    --only=*) IFS=',' read -r -a _items <<<"${1#*=}"; ONLY_RAW+=("${_items[@]}") ;;
    --skip|--exclude) IFS=',' read -r -a _items <<<"${2:-}"; SKIP_RAW+=("${_items[@]}"); shift ;;
    --skip=*|--exclude=*) IFS=',' read -r -a _items <<<"${1#*=}"; SKIP_RAW+=("${_items[@]}") ;;
    --gcloud|--no-terraform) export APIGEE_PROVISIONER="gcloud" ;;
    --terraform) export APIGEE_PROVISIONER="terraform" ;;
    --no-monetization) export DEPLOY_MONETIZATION="false" ;;
    -h|--help) sed -n '2,25p' "$0"; echo; print_catalog; exit 0 ;;
    -*) echo "Unknown flag: $1 (try --help or --list)" >&2; exit 2 ;;
    *) IFS=',' read -r -a _items <<<"$1"; ONLY_RAW+=("${_items[@]}") ;;
  esac
  shift
done

expand_token() {
  case "$1" in
    proxies) echo "ai-gateway mcp-proxies" ;;
    products) echo "ai-products mcp-products" ;;
    mcp-tools|mcp) echo "backends mcp-proxies mcp-products" ;;
    semantic-cache|cache) echo "vectorsearch" ;;
    armor|model-armor) echo "modelarmor" ;;
    apis|apigee|iam|modelarmor|vectorsearch|datacollectors|backends|kvms|ai-gateway|mcp-proxies|ai-products|mcp-products|ui)
      echo "$1" ;;
    *) echo "Unknown module or alias: '$1' (run '$0 --list' to see valid modules)" >&2; return 1 ;;
  esac
}

profile_modules() {
  case "$1" in
    full)
      echo "apis apigee iam modelarmor vectorsearch datacollectors backends kvms ai-gateway mcp-proxies ai-products mcp-products ui" ;;
    fast|ai-no-cache|no-cache)
      echo "apis apigee iam modelarmor datacollectors backends kvms ai-gateway mcp-proxies ai-products mcp-products ui" ;;
    minimal|core)
      echo "apis apigee iam datacollectors kvms ai-gateway ai-products" ;;
    ai-only|ai)
      echo "apis apigee iam modelarmor vectorsearch datacollectors kvms ai-gateway ai-products" ;;
    mcp-only)
      echo "apis apigee iam backends kvms mcp-proxies mcp-products" ;;
    headless|no-ui)
      echo "apis apigee iam modelarmor vectorsearch datacollectors backends kvms ai-gateway mcp-proxies ai-products mcp-products" ;;
    *)
      echo "Unknown profile: '$1' (valid: full, fast, minimal, ai-only, mcp-only, headless)" >&2
      return 1 ;;
  esac
}

# Selected state stored as space-padded string for bash 3.2 compatibility (macOS default /bin/bash).
SELECTED_SET=" "
has_mod() { [[ "$SELECTED_SET" == *" $1 "* ]]; }
add_mod() { has_mod "$1" || SELECTED_SET="${SELECTED_SET}$1 "; }
del_mod() { SELECTED_SET="${SELECTED_SET// $1 / }"; }

apply_profile() {
  local p="$1" m
  SELECTED_SET=" "
  for m in $(profile_modules "$p"); do add_mod "$m"; done
}

apply_profile "$PROFILE"

# Apply declarative .env DEPLOY_* toggles when --only was not explicitly passed.
if [ "${#ONLY_RAW[@]}" -eq 0 ]; then
  is_false "${DEPLOY_APIGEE:-auto}"         && del_mod apigee
  if is_false "${DEPLOY_AI_GATEWAY:-true}"; then
    del_mod modelarmor; del_mod vectorsearch; del_mod datacollectors; del_mod ai-gateway; del_mod ai-products
  fi
  is_false "${DEPLOY_MODEL_ARMOR:-true}"    && del_mod modelarmor
  is_false "${DEPLOY_SEMANTIC_CACHE:-true}" && del_mod vectorsearch
  if is_false "${DEPLOY_MCP_TOOLS:-true}"; then
    del_mod backends; del_mod mcp-proxies; del_mod mcp-products
  fi
  is_false "${DEPLOY_UI:-true}"             && del_mod ui
  if ! has_mod ai-gateway && ! has_mod mcp-proxies; then del_mod kvms; fi
else
  SELECTED_SET=" "
  for raw in "${ONLY_RAW[@]}"; do
    [ -n "$raw" ] || continue
    for m in $(expand_token "$raw"); do add_mod "$m"; done
  done
  # Respect DEPLOY_* filters when generic composite aliases ('proxies' / 'products') were used.
  for raw in "${ONLY_RAW[@]}"; do
    if [ "$raw" = "proxies" ]; then
      is_false "${DEPLOY_AI_GATEWAY:-true}" && del_mod ai-gateway
      is_false "${DEPLOY_MCP_TOOLS:-true}"  && del_mod mcp-proxies
    elif [ "$raw" = "products" ]; then
      is_false "${DEPLOY_AI_GATEWAY:-true}" && del_mod ai-products
      is_false "${DEPLOY_MCP_TOOLS:-true}"  && del_mod mcp-products
    fi
  done
fi

SKIPPED_EXPLICIT=" "
for raw in ${SKIP_RAW[@]+"${SKIP_RAW[@]}"}; do
  [ -n "$raw" ] || continue
  for m in $(expand_token "$raw"); do
    del_mod "$m"
    SKIPPED_EXPLICIT="${SKIPPED_EXPLICIT}${m} "
  done
done

run_interactive_picker() {
  local choice tok idx m
  while true; do
    printf '\n\033[1m== Select Components to Deploy (profile: %s) ==\033[0m\n' "$PROFILE"
    idx=1
    for m in "${ALL_MODULES[@]}"; do
      local mark=" "
      has_mod "$m" && mark="x"
      printf "  [%2d] [%s] %-15s %s\n" "$idx" "$mark" "$m" "$(module_desc "$m")"
      idx=$((idx + 1))
    done
    echo
    echo "  Shortcuts: f=full | q=fast (no cache) | m=minimal | a=ai-only | t=mcp-only | h=headless | n=none"
    printf "  Toggle numbers (e.g. '5 13'), pick shortcut, or press Enter to continue [q! to quit]: "
    IFS= read -r choice || exit 1
    choice="${choice#"${choice%%[![:space:]]*}"}"
    choice="${choice%"${choice##*[![:space:]]}"}"
    [ -z "$choice" ] && break
    case "$choice" in
      q!|quit|exit) echo "Aborted."; exit 0 ;;
      f|full)     PROFILE="full";     apply_profile full;     continue ;;
      q|fast)     PROFILE="fast";     apply_profile fast;     continue ;;
      m|minimal)  PROFILE="minimal";  apply_profile minimal;  continue ;;
      a|ai-only)  PROFILE="ai-only";  apply_profile ai-only;  continue ;;
      t|mcp-only) PROFILE="mcp-only"; apply_profile mcp-only; continue ;;
      h|headless) PROFILE="headless"; apply_profile headless; continue ;;
      n|none)     SELECTED_SET=" ";   continue ;;
    esac
    for tok in ${choice//,/ }; do
      if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#ALL_MODULES[@]}" ]; then
        m="${ALL_MODULES[$((tok - 1))]}"
        if has_mod "$m"; then
          del_mod "$m"
          SKIPPED_EXPLICIT="${SKIPPED_EXPLICIT}${m} "
        else
          add_mod "$m"
          SKIPPED_EXPLICIT="${SKIPPED_EXPLICIT// ${m} / }"
        fi
      else
        echo "  Invalid selection: '$tok'"
      fi
    done
  done
}

if $INTERACTIVE; then
  run_interactive_picker
fi

STEPS=()
for m in "${ALL_MODULES[@]}"; do
  has_mod "$m" && STEPS+=("$m")
done

if [ "${#STEPS[@]}" -eq 0 ]; then
  echo "No modules selected to deploy." >&2
  exit 0
fi

# Synchronize bundle policy flags (DEPLOY_MODEL_ARMOR / DEPLOY_SEMANTIC_CACHE) with selected modules:
# - If a full/profile run omitted vectorsearch or --skip vectorsearch was passed (and VECTOR_SEARCH_*
#   isn't already configured), disable SCL/SCP policies in the rendered ai-gateway-v1 bundle.
# - If --only ai-gateway was used for a quick redeploy, preserve existing VECTOR_SEARCH_* if configured.
if [ -z "${DEPLOY_SEMANTIC_CACHE:-}" ]; then
  if [[ "$SKIPPED_EXPLICIT" == *" vectorsearch "* ]]; then
    export DEPLOY_SEMANTIC_CACHE="false"
  elif ! has_mod vectorsearch && [ "${#ONLY_RAW[@]}" -eq 0 ] && [ -z "${VECTOR_SEARCH_INDEX_ID:-}" ]; then
    export DEPLOY_SEMANTIC_CACHE="false"
  elif ! has_mod vectorsearch && [ -z "${VECTOR_SEARCH_INDEX_ID:-}" ]; then
    export DEPLOY_SEMANTIC_CACHE="false"
  else
    export DEPLOY_SEMANTIC_CACHE="true"
  fi
fi

if [ -z "${DEPLOY_MODEL_ARMOR:-}" ]; then
  if [[ "$SKIPPED_EXPLICIT" == *" modelarmor "* ]]; then
    export DEPLOY_MODEL_ARMOR="false"
  elif ! has_mod modelarmor && [ "${#ONLY_RAW[@]}" -eq 0 ]; then
    export DEPLOY_MODEL_ARMOR="false"
  else
    export DEPLOY_MODEL_ARMOR="true"
  fi
fi

export DEPLOY_MONETIZATION="${DEPLOY_MONETIZATION:-true}"

print_plan() {
  printf '\n\033[1m== Deployment Plan ==\033[0m\n'
  echo "  Project:         ${GCP_PROJECT_ID} (${GCP_REGION})"
  echo "  Apigee Org:      ${APIGEE_ORG} (envs: ${APIGEE_ENV_DEV}, ${APIGEE_ENV_PROD})"
  echo "  Modules (${#STEPS[@]}):     ${STEPS[*]}"
  if has_mod ai-gateway; then
    echo "  AI Gateway cfg:  ModelArmor=${DEPLOY_MODEL_ARMOR}, SemanticCache=${DEPLOY_SEMANTIC_CACHE}, Monetization=${DEPLOY_MONETIZATION}"
  fi
}

if $DRY_RUN; then
  print_plan
  echo
  echo "(dry-run — no changes made)"
  exit 0
fi

# Only require DEMO_ADMIN_EMAIL when IAM, products, or UI are in scope.
NEED_VARS=(GCP_PROJECT_ID GCP_REGION APIGEE_ORG)
if has_mod iam || has_mod ai-products || has_mod mcp-products || has_mod ui; then
  NEED_VARS+=(DEMO_ADMIN_EMAIL)
fi
require_config "${NEED_VARS[@]}"
if [ "$GCP_PROJECT_ID" = "your-gcp-project" ] || { [[ " ${NEED_VARS[*]} " == *" DEMO_ADMIN_EMAIL "* ]] && [ "${DEMO_ADMIN_EMAIL:-}" = "you@example.com" ]; }; then
  echo "Update GCP_PROJECT_ID and DEMO_ADMIN_EMAIL in ${ROOT}/.env before running bootstrap.sh." >&2
  exit 1
fi

$CHECK || print_plan

P="$GCP_PROJECT_ID"
R="$GCP_REGION"
gc() { gcloud --project "$P" --quiet "$@"; }
TOKEN="$(gcloud auth print-access-token)"
refresh_apigee_token() {
  APIGEE_TOKEN="$(gcloud auth print-access-token --impersonate-service-account="${UI_MGMT_SA}" 2>/dev/null \
    || gcloud auth application-default print-access-token 2>/dev/null || echo "$TOKEN")"
}
refresh_apigee_token
api() {
  local t="$TOKEN"
  case "$*" in *apigee.googleapis.com*) t="$APIGEE_TOKEN" ;; esac
  curl -sS -H "Authorization: Bearer ${t}" -H "x-goog-user-project: ${P}" -H 'Content-Type: application/json' "$@"
}
APIGEE="https://apigee.googleapis.com/v1/organizations/${APIGEE_ORG}"

ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
miss() { printf '  \033[33m•\033[0m %s\n' "$*"; MISSING=$((MISSING + 1)); }
step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
MISSING=0

set_env() {
  local key="$1" val="$2" f="${ROOT}/.env"
  touch "$f"
  if grep -q "^${key}=" "$f"; then
    python3 - "$f" "$key" "$val" <<'PY'
import sys, re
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

# ------------------------------------------------------------------------------------------
do_apis() {
  step "APIs"
  local apis=(apigee.googleapis.com apihub.googleapis.com compute.googleapis.com iam.googleapis.com
    iamcredentials.googleapis.com logging.googleapis.com cloudresourcemanager.googleapis.com serviceusage.googleapis.com)
  if has_mod ai-gateway || has_mod vectorsearch || has_mod ai-products; then
    apis+=(aiplatform.googleapis.com generativelanguage.googleapis.com)
  fi
  if has_mod modelarmor || ! is_false "${DEPLOY_MODEL_ARMOR:-true}"; then
    apis+=(modelarmor.googleapis.com)
  fi
  if has_mod backends || has_mod ui; then
    apis+=(run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com)
  fi
  local enabled; enabled="$(gc services list --enabled --format='value(config.name)')"
  local todo=()
  for a in "${apis[@]}"; do
    if grep -qx "$a" <<<"$enabled"; then ok "$a"; else miss "$a"; todo+=("$a"); fi
  done
  if ! $CHECK && [ "${#todo[@]}" -gt 0 ]; then gc services enable "${todo[@]}"; ok "enabled ${#todo[@]} APIs"; fi
}

is_placeholder_host() {
  local h="${1:-}"
  [ -z "$h" ] || [[ "$h" == *.example.com ]] || [ "$h" = "example.com" ]
}

discover_existing_apigee_hosts() {
  is_placeholder_host "${APIGEE_HOST_PROD:-}" || return 0
  local groups_json resolved
  groups_json="$(api "${APIGEE}/envgroups" || echo "{}")"
  resolved="$(python3 - "$groups_json" "$APIGEE" "$APIGEE_TOKEN" "$P" "$APIGEE_ENV_PROD" "$APIGEE_ENV_DEV" <<'PY'
import json, sys, urllib.request

groups_raw, base_url, token, proj, env_prod, env_dev = sys.argv[1:]
try:
    groups = json.loads(groups_raw).get("envgroups", [])
except Exception:
    sys.exit(0)

env_to_host = {}
for g in groups:
    hosts = g.get("hostnames") or []
    name = g.get("name")
    if not hosts or not name:
        continue
    req = urllib.request.Request(
        f"{base_url}/envgroups/{name}/attachments",
        headers={"Authorization": f"Bearer {token}", "x-goog-user-project": proj},
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            atts = json.loads(r.read().decode()).get("envgroupAttachments", [])
        for a in atts:
            env = a.get("environment")
            if env and env not in env_to_host:
                env_to_host[env] = hosts[0]
    except Exception:
        continue

print(env_to_host.get(env_prod, ""))
print(env_to_host.get(env_dev, ""))
PY
)"
  local prod_h dev_h
  prod_h="$(sed -n '1p' <<<"$resolved")"
  dev_h="$(sed -n '2p' <<<"$resolved")"
  if [ -n "$prod_h" ] && is_placeholder_host "${APIGEE_HOST_PROD:-}"; then
    set_env APIGEE_HOST_PROD "$prod_h"
    ok "discovered APIGEE_HOST_PROD=${prod_h}"
  fi
  if [ -n "$dev_h" ] && is_placeholder_host "${APIGEE_HOST_DEV:-}"; then
    set_env APIGEE_HOST_DEV "$dev_h"
    ok "discovered APIGEE_HOST_DEV=${dev_h}"
  elif [ -n "${APIGEE_HOST_PROD:-}" ] && ! is_placeholder_host "${APIGEE_HOST_PROD:-}" && is_placeholder_host "${APIGEE_HOST_DEV:-}"; then
    export APIGEE_HOST_DEV="$APIGEE_HOST_PROD"
  fi
}

require_apigee_hosts() {
  discover_existing_apigee_hosts
  if is_placeholder_host "${APIGEE_HOST_PROD:-}"; then
    echo "APIGEE_HOST_PROD is unset or still '${APIGEE_HOST_PROD:-}'." >&2
    echo "Set APIGEE_HOST_PROD (and APIGEE_HOST_DEV) in ${ROOT}/.env, or include the 'apigee' module." >&2
    exit 1
  fi
  if is_placeholder_host "${APIGEE_HOST_DEV:-}"; then
    export APIGEE_HOST_DEV="$APIGEE_HOST_PROD"
  fi
}

APIGEE_INSTALLED=false
do_apigee() {
  step "Apigee X organization (${APIGEE_ORG})"
  if bash "${ROOT}/scripts/provision_apigee.sh" --check >/dev/null 2>&1; then
    APIGEE_INSTALLED=true
    ok "Apigee X organization '${APIGEE_ORG}' already installed — skipping provisioning"
    $CHECK || discover_existing_apigee_hosts
    return
  fi
  miss "Apigee X organization '${APIGEE_ORG}' (PSC external HTTPS LB, PAYG Intermediate, Analytics)"
  $CHECK && return
  bash "${ROOT}/scripts/provision_apigee.sh"
  APIGEE_INSTALLED=true
  unset APIGEE_HOST_PROD APIGEE_HOST_DEV
  # shellcheck source=lib/config.sh
  source "${ROOT}/scripts/lib/config.sh"
  refresh_apigee_token
}

ensure_sa() {
  local email="$1@${P}.iam.gserviceaccount.com"
  if gc iam service-accounts describe "$email" >/dev/null 2>&1; then ok "SA $email"
  else miss "SA $email"; $CHECK || gc iam service-accounts create "$1" --display-name "$2" >/dev/null; fi
}
grant() {
  if $CHECK; then return; fi
  gc projects add-iam-policy-binding "$P" --member "$1" --role "$2" --condition=None >/dev/null && ok "$2 -> ${1#*:}"
}

do_iam() {
  step "Service accounts and IAM"
  ensure_sa "${UI_MGMT_SA%%@*}" "Apigee demo UI (management API)"
  ensure_sa "${PROXY_SA%%@*}" "Apigee proxy runtime"
  for r in roles/apigee.admin roles/apigee.monetizationAdmin roles/logging.viewer roles/aiplatform.user; do
    grant "serviceAccount:${UI_MGMT_SA}" "$r"
  done
  for r in roles/aiplatform.user roles/modelarmor.user roles/logging.logWriter \
           roles/iam.serviceAccountTokenCreator; do
    grant "serviceAccount:${PROXY_SA}" "$r"
  done
  $CHECK || gc iam service-accounts add-iam-policy-binding "$UI_MGMT_SA" \
    --member "user:${DEMO_ADMIN_EMAIL}" --role roles/iam.serviceAccountTokenCreator >/dev/null \
    && ok "user:${DEMO_ADMIN_EMAIL} may impersonate ${UI_MGMT_SA}"
  local agent="service-${GCP_PROJECT_NUMBER}@gcp-sa-apigee.iam.gserviceaccount.com"
  $CHECK || gc iam service-accounts add-iam-policy-binding "$PROXY_SA" \
    --member "serviceAccount:${agent}" --role roles/iam.serviceAccountTokenCreator >/dev/null \
    && ok "Apigee service agent may act as ${PROXY_SA}"
  $CHECK || refresh_apigee_token
}

do_modelarmor() {
  step "Model Armor templates (${R})"
  local base="https://modelarmor.${R}.rep.googleapis.com/v1/projects/${P}/locations/${R}/templates"
  local rai='{"raiFilters":[{"filterType":"HATE_SPEECH","confidenceLevel":"HIGH"},{"filterType":"DANGEROUS","confidenceLevel":"HIGH"},{"filterType":"SEXUALLY_EXPLICIT","confidenceLevel":"HIGH"},{"filterType":"HARASSMENT","confidenceLevel":"HIGH"}]}'
  local prompt_cfg="{\"filterConfig\":{\"raiSettings\":${rai},\"piAndJailbreakFilterSettings\":{\"filterEnforcement\":\"ENABLED\",\"confidenceLevel\":\"HIGH\"},\"maliciousUriFilterSettings\":{\"filterEnforcement\":\"ENABLED\"}}}"
  local resp_cfg="{\"filterConfig\":{\"raiSettings\":${rai},\"sdpSettings\":{\"basicConfig\":{\"filterEnforcement\":\"ENABLED\"}}}}"
  for t in apigee-sanitize-user-prompt apigee-sanitize-model-response; do
    if api "${base}/${t}" | grep -q '"name"'; then ok "$t"
    else
      miss "$t"
      if ! $CHECK; then
        local body="$prompt_cfg"; [ "$t" = apigee-sanitize-model-response ] && body="$resp_cfg"
        api -X POST "${base}?templateId=${t}" -d "$body" | grep -q '"name"' && ok "created $t"
      fi
    fi
  done
}

do_vectorsearch() {
  step "Vector Search (semantic cache)"
  if [ -n "${VECTOR_SEARCH_INDEX_ID}" ] && [ -n "${VECTOR_SEARCH_INDEX_ENDPOINT_ID}" ] && [ -n "${VECTOR_SEARCH_ENDPOINT_HOST}" ]; then
    ok "configured in .env (index ${VECTOR_SEARCH_INDEX_ID}, endpoint ${VECTOR_SEARCH_INDEX_ENDPOINT_ID})"
    export DEPLOY_SEMANTIC_CACHE="true"
    return
  fi
  miss "VECTOR_SEARCH_* not set"
  $CHECK && return
  local idx ep
  idx="$(gc ai indexes list --region "$R" --filter='displayName=semantic-cache-index' --format='value(name.basename())' 2>/dev/null | head -1)"
  if [ -z "$idx" ]; then
    local meta; meta="$(mktemp)"
    cat > "$meta" <<'JSON'
{"config": {"dimensions": 768, "approximateNeighborsCount": 150, "distanceMeasureType": "DOT_PRODUCT_DISTANCE",
  "featureNormType": "NONE", "shardSize": "SHARD_SIZE_SMALL",
  "algorithmConfig": {"treeAhConfig": {"leafNodeEmbeddingCount": "10000", "fractionLeafNodesToSearch": 0.05}}}}
JSON
    echo "  creating index (several minutes)..."
    gc ai indexes create --region "$R" --display-name semantic-cache-index --metadata-file "$meta" \
      --index-update-method stream-update >/dev/null
    rm -f "$meta"
    idx="$(gc ai indexes list --region "$R" --filter='displayName=semantic-cache-index' --format='value(name.basename())' | head -1)"
  fi
  ok "index $idx"
  ep="$(gc ai index-endpoints list --region "$R" --filter='displayName=semantic-cache-endpoint' --format='value(name.basename())' 2>/dev/null | head -1)"
  if [ -z "$ep" ]; then
    gc ai index-endpoints create --region "$R" --display-name semantic-cache-endpoint --public-endpoint-enabled >/dev/null
    ep="$(gc ai index-endpoints list --region "$R" --filter='displayName=semantic-cache-endpoint' --format='value(name.basename())' | head -1)"
  fi
  ok "endpoint $ep"
  if ! gc ai index-endpoints describe "$ep" --region "$R" --format='value(deployedIndexes.id)' | grep -q semantic_cache; then
    echo "  deploying index to endpoint (can take 30-60 min)..."
    gc ai index-endpoints deploy-index "$ep" --region "$R" --index "$idx" --deployed-index-id semantic_cache \
      --display-name semantic-cache --machine-type e2-standard-2 --min-replica-count 1 --max-replica-count 1 >/dev/null
  fi
  local host; host="$(gc ai index-endpoints describe "$ep" --region "$R" --format='value(publicEndpointDomainName)')"
  set_env VECTOR_SEARCH_INDEX_ID "$idx"
  set_env VECTOR_SEARCH_INDEX_ENDPOINT_ID "$ep"
  set_env VECTOR_SEARCH_ENDPOINT_HOST "$host"
  export DEPLOY_SEMANTIC_CACHE="true"
  ok "wrote VECTOR_SEARCH_* to .env"
}

do_datacollectors() {
  step "Apigee data collectors"
  local have=""
  if ! $CHECK || $APIGEE_INSTALLED || bash "${ROOT}/scripts/provision_apigee.sh" --check >/dev/null 2>&1; then
    have="$(api "${APIGEE}/datacollectors" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
print("\n".join(x["name"] for x in (d.get("dataCollectors",[]) if isinstance(d,dict) else [])))')"
  fi
  local dc
  for dc in dc_model_name:STRING dc_user_email:STRING dc_cache_status:STRING dc_prompt_token_count:INTEGER \
            dc_candidates_token_count:INTEGER dc_total_token_count:INTEGER dc_llm_input_token:INTEGER \
            dc_llm_output_token:INTEGER; do
    local n="${dc%%:*}" t="${dc##*:}"
    if grep -qx "$n" <<<"$have"; then ok "$n"
    else miss "$n"; $CHECK || { api -X POST "${APIGEE}/datacollectors" -d "{\"name\":\"$n\",\"type\":\"$t\"}" >/dev/null && ok "created $n"; }; fi
  done
}

deploy_source_service() {
  local name="$1" src="$2" envs="$3"; shift 3
  if gc run services describe "$name" --region "$R" >/dev/null 2>&1; then ok "Cloud Run $name"; $CHECK && return
  else miss "Cloud Run $name"; $CHECK && return; fi
  gc run deploy "$name" --source "$src" --region "$R" --no-allow-unauthenticated \
    ${envs:+--set-env-vars "$envs"} --min-instances 0 --max-instances 5 --memory 512Mi >/dev/null
  for inv in "$@"; do
    gc run services add-iam-policy-binding "$name" --region "$R" --member "serviceAccount:${inv}" \
      --role roles/run.invoker >/dev/null
  done
  ok "deployed $name: $(gc run services describe "$name" --region "$R" --format='value(status.url)')"
}

do_backends() {
  step "Cloud Run backends"
  deploy_source_service customer-service-api "${ROOT}/services" "SERVICE=customer-service" "$PROXY_SA" "$UI_MGMT_SA"
  deploy_source_service business-insights-api "${ROOT}/services" "SERVICE=business-insights" "$PROXY_SA" "$UI_MGMT_SA"
}

do_kvms() {
  step "Apigee KVMs"
  local wanted=()
  if has_mod ai-gateway || has_mod ai-products || ! has_mod mcp-proxies; then
    wanted+=(ai-model-rates)
  fi
  if has_mod mcp-proxies || has_mod backends; then
    wanted+=(customer-tools-config)
  fi
  local env kvm
  for env in "$APIGEE_ENV_DEV" "$APIGEE_ENV_PROD"; do
    local have; have="$(api "${APIGEE}/environments/${env}/keyvaluemaps" | tr -d '[]" \n')"
    for kvm in "${wanted[@]}"; do
      if tr ',' '\n' <<<"$have" | grep -qx "$kvm"; then ok "$env/$kvm"
      else
        miss "$env/$kvm"
        if ! $CHECK && [ "$kvm" = "ai-model-rates" ]; then
          api -X POST "${APIGEE}/environments/${env}/keyvaluemaps" -d '{"name":"ai-model-rates","encrypted":true}' >/dev/null || true
        fi
      fi
    done
    if ! $CHECK && [[ " ${wanted[*]} " == *" ai-model-rates "* ]]; then
      APIGEE_TOKEN="$APIGEE_TOKEN" bash "${ROOT}/apigee/scripts/sync_rate_card.sh" --org "$APIGEE_ORG" --env "$env"
    fi
  done
}

do_ai_gateway() {
  step "AI Gateway proxy (ai-gateway-v1 -> ${APIGEE_ENV_DEV}, ${APIGEE_ENV_PROD})"
  if $CHECK; then
    if api "${APIGEE}/environments/${APIGEE_ENV_PROD}/apis/ai-gateway-v1/deployments" | grep -q '"revision"'; then ok "ai-gateway-v1"; else miss "ai-gateway-v1"; fi
    return
  fi
  require_apigee_hosts
  local env
  for env in "$APIGEE_ENV_DEV" "$APIGEE_ENV_PROD"; do
    APIGEE_TOKEN="$APIGEE_TOKEN" bash "${ROOT}/apigee/scripts/deploy_proxy.sh" --org "$APIGEE_ORG" --env "$env" --proxy ai-gateway-v1 --no-wait
  done
}

do_mcp_proxies() {
  step "MCP REST proxies (customer-service-v1, business-insights-v1 -> ${APIGEE_ENV_DEV}, ${APIGEE_ENV_PROD})"
  if $CHECK; then
    local p
    for p in customer-service-v1 business-insights-v1; do
      if api "${APIGEE}/environments/${APIGEE_ENV_PROD}/apis/${p}/deployments" | grep -q '"revision"'; then ok "$p"; else miss "$p"; fi
    done
    return
  fi
  require_apigee_hosts
  local env
  for env in "$APIGEE_ENV_DEV" "$APIGEE_ENV_PROD"; do
    bash "${ROOT}/apigee/scripts/deploy_business_proxies.sh" "$env"
  done
  echo "  NOTE: the /mcp tools-gateway proxy is created in the Apigee UI (MCP proxy), not from this repo."
}

PRODUCTS_COMBINED_DONE=false
do_ai_products() {
  if has_mod mcp-products; then
    step "API products, developers and apps (AI + MCP)"
    PRODUCTS_COMBINED_DONE=true
    if $CHECK; then
      check_products_count
      return
    fi
    python3 "${ROOT}/apigee/scripts/provision_unified_credentials.py" --org "$APIGEE_ORG" --dev "$DEMO_ADMIN_EMAIL" --scope all
    python3 "${ROOT}/apigee/scripts/provision_business_products.py"
    return
  fi
  step "AI Gateway products, developers and apps"
  if $CHECK; then
    check_products_count
    return
  fi
  python3 "${ROOT}/apigee/scripts/provision_unified_credentials.py" --org "$APIGEE_ORG" --dev "$DEMO_ADMIN_EMAIL" --scope ai
}

do_mcp_products() {
  $PRODUCTS_COMBINED_DONE && return 0
  step "MCP tool products and app bindings"
  if $CHECK; then
    check_products_count
    return
  fi
  python3 "${ROOT}/apigee/scripts/provision_unified_credentials.py" --org "$APIGEE_ORG" --dev "$DEMO_ADMIN_EMAIL" --scope mcp
  python3 "${ROOT}/apigee/scripts/provision_business_products.py"
}

check_products_count() {
  local n=0
  if $APIGEE_INSTALLED || bash "${ROOT}/scripts/provision_apigee.sh" --check >/dev/null 2>&1; then
    n="$(api "${APIGEE}/apiproducts" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
print(len(d.get("apiProduct",[])) if isinstance(d,dict) else 0)')"
  fi
  if [ "$n" -gt 0 ]; then ok "$n API products"; else miss "API products"; fi
}

do_ui() {
  step "UI (Cloud Run)"
  if gc run services describe "$UI_SERVICE" --region "$R" >/dev/null 2>&1; then ok "Cloud Run $UI_SERVICE"; else miss "Cloud Run $UI_SERVICE"; fi
  $CHECK && return
  require_apigee_hosts
  (cd "${ROOT}/ui" && npm install --no-audit --no-fund)
  SKIP_LIVE="${SKIP_LIVE:-1}" bash "${ROOT}/ui/scripts/deploy_prod.sh" bootstrap
  echo "  Put the service behind IAP + an HTTPS load balancer: docs/cloud_run_iap_deployment_guide.md"
}

for s in "${STEPS[@]}"; do
  case "$s" in
    apis)           do_apis ;;
    apigee)         do_apigee ;;
    iam)            do_iam ;;
    modelarmor)     do_modelarmor ;;
    vectorsearch)   do_vectorsearch ;;
    datacollectors) do_datacollectors ;;
    backends)       do_backends ;;
    kvms)           do_kvms ;;
    ai-gateway)     do_ai_gateway ;;
    mcp-proxies)    do_mcp_proxies ;;
    ai-products)    do_ai_products ;;
    mcp-products)   do_mcp_products ;;
    ui)             do_ui ;;
    *) echo "Unknown module: $s (run '$0 --list')" >&2; exit 2 ;;
  esac
done

if $CHECK; then
  echo
  if [ "$MISSING" -eq 0 ]; then echo "Everything selected is in place."; else echo "${MISSING} item(s) missing across selected modules. Run scripts/bootstrap.sh to create them."; fi
fi
