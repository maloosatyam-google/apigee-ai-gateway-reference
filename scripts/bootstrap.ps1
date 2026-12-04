#Requires -Version 5.1
<#
.SYNOPSIS
  End-to-end Windows PowerShell bootstrap for the Apigee AI & MCP Tools Gateway Reference.
  Provisions Apigee X automatically (via Terraform if installed, or pure gcloud + REST
  fallback) ONLY when no Apigee organization exists in the project.

.EXAMPLE
  Copy-Item .env.example .env
  .\scripts\bootstrap.ps1 -Check
  .\scripts\bootstrap.ps1
  .\scripts\bootstrap.ps1 -Steps proxies,products
  .\scripts\bootstrap.ps1 -Gcloud
#>
[CmdletBinding()]
param(
  [switch]$Check,
  [switch]$Gcloud,
  [string[]]$Steps = @()
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$EnvFile = Join-Path $RootDir '.env'
$AllSteps = @('apis', 'apigee', 'iam', 'modelarmor', 'vectorsearch', 'datacollectors', 'backends', 'kvms', 'proxies', 'products', 'ui')

if (-not $Steps -or $Steps.Count -eq 0) {
  $Steps = $AllSteps
}

function Import-DotEnv([string]$Path, [switch]$ForceReload) {
  if (-not (Test-Path -LiteralPath $Path)) { return }
  foreach ($raw in Get-Content -LiteralPath $Path -Encoding UTF8) {
    $line = $raw.Trim()
    if (-not $line -or $line.StartsWith('#') -or -not $line.Contains('=')) { continue }
    $idx = $line.IndexOf('=')
    $key = ($line.Substring(0, $idx) -replace '^export\s+', '').Trim()
    if ($key -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { continue }
    $existing = [Environment]::GetEnvironmentVariable($key)
    if ($ForceReload -or [string]::IsNullOrEmpty($existing)) {
      $val = $line.Substring($idx + 1).Trim()
      if ($val.Length -ge 2 -and (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'")))) {
        $val = $val.Substring(1, $val.Length - 2)
      }
      [Environment]::SetEnvironmentVariable($key, $val, 'Process')
    }
  }
}

function Get-Cfg([string]$Name, [string]$Default = '') {
  $v = [Environment]::GetEnvironmentVariable($Name)
  if ([string]::IsNullOrEmpty($v)) { return $Default }
  return $v
}

function Set-DotEnvValue([string]$Key, [string]$Val) {
  if (-not (Test-Path -LiteralPath $EnvFile)) {
    New-Item -ItemType File -Path $EnvFile -Force | Out-Null
  }
  $content = Get-Content -LiteralPath $EnvFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
  if ($null -eq $content) { $content = '' }
  $escaped = "${Key}=`"$Val`""
  if ($content -match "(?m)^$([Regex]::Escape($Key))=.*$") {
    $content = [Regex]::Replace($content, "(?m)^$([Regex]::Escape($Key))=.*$", $escaped)
  } else {
    if ($content.Length -gt 0 -and -not $content.EndsWith("`n")) { $content += "`r`n" }
    $content += "$escaped`r`n"
  }
  [System.IO.File]::WriteAllText($EnvFile, $content, (New-Object System.Text.UTF8Encoding($false)))
  [Environment]::SetEnvironmentVariable($Key, $Val, 'Process')
}

$script:Missing = 0
function Write-Section([string]$Title) { Write-Host "`n== $Title" -ForegroundColor White }
function Write-ItemOk([string]$Msg)    { Write-Host "  [OK] $Msg" -ForegroundColor Green }
function Write-ItemMiss([string]$Msg)  { Write-Host "  [..] $Msg" -ForegroundColor Yellow; $script:Missing++ }
function Stop-Fail([string]$Msg)       { Write-Error $Msg; exit 1 }

function Test-PlaceholderHost([string]$HostVal) {
  return ([string]::IsNullOrWhiteSpace($HostVal) -or $HostVal -eq 'example.com' -or $HostVal.EndsWith('.example.com'))
}

function Find-Python {
  foreach ($cand in @('python3', 'python', 'py')) {
    if (Get-Command $cand -ErrorAction SilentlyContinue) { return $cand }
  }
  Stop-Fail "Python 3.10+ not found in PATH (tried python3, python, py)."
}

Import-DotEnv $EnvFile
$PyCmd = Find-Python
if (-not (Get-Command gcloud -ErrorAction SilentlyContinue)) {
  Stop-Fail "gcloud CLI not found in PATH. Install Google Cloud SDK first."
}

$ProjectId = Get-Cfg 'GCP_PROJECT_ID' (Get-Cfg 'GCP_PROJECT' (Get-Cfg 'APIGEE_ORG'))
$Region    = Get-Cfg 'GCP_REGION' 'asia-southeast1'
$ApigeeOrg = Get-Cfg 'APIGEE_ORG' $ProjectId
$AdminMail = Get-Cfg 'DEMO_ADMIN_EMAIL' (Get-Cfg 'SSO_USER_EMAIL')
$EnvDev    = Get-Cfg 'APIGEE_ENV_DEV' 'dev'
$EnvProd   = Get-Cfg 'APIGEE_ENV_PROD' 'prod'

if ([string]::IsNullOrWhiteSpace($ProjectId) -or [string]::IsNullOrWhiteSpace($AdminMail) -or $ProjectId -eq 'your-gcp-project' -or $AdminMail -eq 'you@example.com') {
  Stop-Fail "Set GCP_PROJECT_ID and DEMO_ADMIN_EMAIL in $EnvFile (copy .env.example to .env) before running bootstrap.ps1."
}

$ProjectNumber = Get-Cfg 'GCP_PROJECT_NUMBER'
if ([string]::IsNullOrWhiteSpace($ProjectNumber)) {
  $ProjectNumber = (& gcloud projects describe $ProjectId --format='value(projectNumber)' 2>$null)
  if ($ProjectNumber) {
    $ProjectNumber = $ProjectNumber.Trim()
    [Environment]::SetEnvironmentVariable('GCP_PROJECT_NUMBER', $ProjectNumber, 'Process')
  }
}

$UiMgmtSa = Get-Cfg 'UI_MGMT_SA' "apigee-ui-mgmt-sa@$ProjectId.iam.gserviceaccount.com"
$ProxySa  = Get-Cfg 'PROXY_SA' "ai-client@$ProjectId.iam.gserviceaccount.com"
$UiSvc    = Get-Cfg 'UI_SERVICE' 'apigee-ai-gateway-ui'
$CsApiUrl = Get-Cfg 'CUSTOMER_SERVICE_API_URL' "https://customer-service-api-$ProjectNumber.$Region.run.app"
$BiApiUrl = Get-Cfg 'BUSINESS_INSIGHTS_API_URL' "https://business-insights-api-$ProjectNumber.$Region.run.app"
[Environment]::SetEnvironmentVariable('GCP_PROJECT_ID', $ProjectId, 'Process')
[Environment]::SetEnvironmentVariable('GCP_REGION', $Region, 'Process')
[Environment]::SetEnvironmentVariable('APIGEE_ORG', $ApigeeOrg, 'Process')
[Environment]::SetEnvironmentVariable('UI_MGMT_SA', $UiMgmtSa, 'Process')
[Environment]::SetEnvironmentVariable('PROXY_SA', $ProxySa, 'Process')
[Environment]::SetEnvironmentVariable('CUSTOMER_SERVICE_API_URL', $CsApiUrl, 'Process')
[Environment]::SetEnvironmentVariable('BUSINESS_INSIGHTS_API_URL', $BiApiUrl, 'Process')

$ApigeeBase = "https://apigee.googleapis.com/v1/organizations/$ApigeeOrg"

function Get-UserToken {
  $t = (& gcloud auth print-access-token 2>$null)
  if (-not $t) { $t = (& gcloud auth application-default print-access-token 2>$null) }
  if (-not $t) { Stop-Fail "Not authenticated with gcloud. Run 'gcloud auth login'." }
  return $t.Trim()
}

function Get-ApigeeToken {
  $t = (& gcloud auth print-access-token "--impersonate-service-account=$UiMgmtSa" 2>$null)
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($t)) {
    $t = (& gcloud auth application-default print-access-token 2>$null)
  }
  if ([string]::IsNullOrWhiteSpace($t)) { $t = Get-UserToken }
  return $t.Trim()
}

function Invoke-GoogleApi {
  param([string]$Method, [string]$Uri, [object]$Body = $null, [switch]$AllowError)
  $tok = if ($Uri -like '*apigee.googleapis.com*') { Get-ApigeeToken } else { Get-UserToken }
  $headers = @{ 'Authorization' = "Bearer $tok"; 'x-goog-user-project' = $ProjectId }
  try {
    if ($null -ne $Body) {
      $json = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 12 -Compress }
      return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($json))
    }
    return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers
  } catch {
    if ($AllowError) { return $null }
    throw
  }
}

function Sync-ExistingApigeeHosts {
  $hp = Get-Cfg 'APIGEE_HOST_PROD'
  if (-not (Test-PlaceholderHost $hp)) { return }
  $grps = Invoke-GoogleApi -Method 'GET' -Uri "$ApigeeBase/envgroups" -AllowError
  if (-not $grps -or -not $grps.envgroups) { return }
  $envToHost = @{}
  foreach ($g in $grps.envgroups) {
    if (-not $g.hostnames -or $g.hostnames.Count -eq 0) { continue }
    $atts = Invoke-GoogleApi -Method 'GET' -Uri "$ApigeeBase/envgroups/$($g.name)/attachments" -AllowError
    if ($atts -and $atts.envgroupAttachments) {
      foreach ($a in $atts.envgroupAttachments) {
        if ($a.environment -and -not $envToHost.ContainsKey($a.environment)) {
          $envToHost[$a.environment] = $g.hostnames[0]
        }
      }
    }
  }
  if ($envToHost[$EnvProd] -and (Test-PlaceholderHost (Get-Cfg 'APIGEE_HOST_PROD'))) {
    Set-DotEnvValue 'APIGEE_HOST_PROD' $envToHost[$EnvProd]
    Write-ItemOk "discovered APIGEE_HOST_PROD=$($envToHost[$EnvProd])"
  }
  if ($envToHost[$EnvDev] -and (Test-PlaceholderHost (Get-Cfg 'APIGEE_HOST_DEV'))) {
    Set-DotEnvValue 'APIGEE_HOST_DEV' $envToHost[$EnvDev]
    Write-ItemOk "discovered APIGEE_HOST_DEV=$($envToHost[$EnvDev])"
  }
}

function Assert-ApigeeHosts {
  Sync-ExistingApigeeHosts
  $hp = Get-Cfg 'APIGEE_HOST_PROD'
  if (Test-PlaceholderHost $hp) {
    Stop-Fail "APIGEE_HOST_PROD is unset or placeholder ('$hp'). Set it in .env or run '.\scripts\bootstrap.ps1 -Steps apigee'."
  }
  if (Test-PlaceholderHost (Get-Cfg 'APIGEE_HOST_DEV')) {
    [Environment]::SetEnvironmentVariable('APIGEE_HOST_DEV', $hp, 'Process')
  }
}

function Step-Apis {
  Write-Section "APIs"
  $apis = @(
    'apigee.googleapis.com', 'apihub.googleapis.com', 'compute.googleapis.com', 'aiplatform.googleapis.com',
    'generativelanguage.googleapis.com', 'modelarmor.googleapis.com', 'run.googleapis.com', 'cloudbuild.googleapis.com',
    'artifactregistry.googleapis.com', 'iam.googleapis.com', 'iamcredentials.googleapis.com', 'logging.googleapis.com',
    'cloudresourcemanager.googleapis.com', 'serviceusage.googleapis.com'
  )
  $enabled = @(& gcloud --project $ProjectId --quiet services list --enabled --format='value(config.name)' 2>$null)
  $todo = @()
  foreach ($a in $apis) {
    if ($enabled -contains $a) { Write-ItemOk $a } else { Write-ItemMiss $a; $todo += $a }
  }
  if (-not $Check -and $todo.Count -gt 0) {
    & gcloud --project $ProjectId --quiet services enable @todo
    Write-ItemOk "enabled $($todo.Count) APIs"
  }
}

function Step-Apigee {
  Write-Section "Apigee X organization ($ApigeeOrg)"
  $provScript = Join-Path $PSScriptRoot 'provision_apigee.ps1'
  & $provScript -Check *> $null
  if ($LASTEXITCODE -eq 0) {
    Write-ItemOk "Apigee X organization '$ApigeeOrg' already installed — skipping provisioning"
    if (-not $Check) { Sync-ExistingApigeeHosts }
    return
  }
  Write-ItemMiss "Apigee X organization '$ApigeeOrg' (PSC external HTTPS LB, PAYG Intermediate, Analytics)"
  if ($Check) { return }
  if ($Gcloud) { & $provScript -Gcloud } else { & $provScript }
  if ($LASTEXITCODE -ne 0) { Stop-Fail "provision_apigee.ps1 failed." }
  Import-DotEnv $EnvFile -ForceReload
  if (-not $script:ProjectNumber) {
    $script:ProjectNumber = (& gcloud projects describe $ProjectId --format='value(projectNumber)' 2>$null).Trim()
    [Environment]::SetEnvironmentVariable('GCP_PROJECT_NUMBER', $script:ProjectNumber, 'Process')
  }
}

function Step-Iam {
  Write-Section "Service accounts and IAM"
  foreach ($pair in @(
    @{ Id = ($UiMgmtSa -split '@')[0]; Email = $UiMgmtSa; Display = 'Apigee demo UI (management API)' },
    @{ Id = ($ProxySa -split '@')[0];  Email = $ProxySa;  Display = 'Apigee proxy runtime' }
  )) {
    & gcloud --project $ProjectId --quiet iam service-accounts describe $pair.Email *> $null
    if ($LASTEXITCODE -eq 0) { Write-ItemOk "SA $($pair.Email)" }
    else {
      Write-ItemMiss "SA $($pair.Email)"
      if (-not $Check) { & gcloud --project $ProjectId --quiet iam service-accounts create $pair.Id --display-name $pair.Display | Out-Null }
    }
  }
  if ($Check) { return }
  foreach ($r in @('roles/apigee.admin', 'roles/apigee.monetizationAdmin', 'roles/logging.viewer', 'roles/aiplatform.user')) {
    & gcloud --project $ProjectId --quiet projects add-iam-policy-binding $ProjectId --member "serviceAccount:$UiMgmtSa" --role $r --condition=None | Out-Null
    Write-ItemOk "$r -> $UiMgmtSa"
  }
  foreach ($r in @('roles/aiplatform.user', 'roles/modelarmor.user', 'roles/logging.logWriter', 'roles/iam.serviceAccountTokenCreator')) {
    & gcloud --project $ProjectId --quiet projects add-iam-policy-binding $ProjectId --member "serviceAccount:$ProxySa" --role $r --condition=None | Out-Null
    Write-ItemOk "$r -> $ProxySa"
  }
  & gcloud --project $ProjectId --quiet iam service-accounts add-iam-policy-binding $UiMgmtSa --member "user:$AdminMail" --role roles/iam.serviceAccountTokenCreator | Out-Null
  $agent = "service-$ProjectNumber@gcp-sa-apigee.iam.gserviceaccount.com"
  & gcloud --project $ProjectId --quiet iam service-accounts add-iam-policy-binding $ProxySa --member "serviceAccount:$agent" --role roles/iam.serviceAccountTokenCreator | Out-Null
  Write-ItemOk "Apigee service agent may act as $ProxySa"
}

function Step-ModelArmor {
  Write-Section "Model Armor templates ($Region)"
  $base = "https://modelarmor.$Region.rep.googleapis.com/v1/projects/$ProjectId/locations/$Region/templates"
  $rai = @(
    @{ filterType = 'HATE_SPEECH'; confidenceLevel = 'HIGH' },
    @{ filterType = 'DANGEROUS'; confidenceLevel = 'HIGH' },
    @{ filterType = 'SEXUALLY_EXPLICIT'; confidenceLevel = 'HIGH' },
    @{ filterType = 'HARASSMENT'; confidenceLevel = 'HIGH' }
  )
  $promptCfg = @{ filterConfig = @{ raiSettings = @{ raiFilters = $rai }; piAndJailbreakFilterSettings = @{ filterEnforcement = 'ENABLED'; confidenceLevel = 'HIGH' }; maliciousUriFilterSettings = @{ filterEnforcement = 'ENABLED' } } }
  $respCfg   = @{ filterConfig = @{ raiSettings = @{ raiFilters = $rai }; sdpSettings = @{ basicConfig = @{ filterEnforcement = 'ENABLED' } } } }
  foreach ($t in @('apigee-sanitize-user-prompt', 'apigee-sanitize-model-response')) {
    $existing = Invoke-GoogleApi -Method 'GET' -Uri "$base/$t" -AllowError
    if ($existing -and $existing.name) { Write-ItemOk $t }
    else {
      Write-ItemMiss $t
      if (-not $Check) {
        $body = if ($t -eq 'apigee-sanitize-model-response') { $respCfg } else { $promptCfg }
        Invoke-GoogleApi -Method 'POST' -Uri "$base`?templateId=$t" -Body $body | Out-Null
        Write-ItemOk "created $t"
      }
    }
  }
}

function Step-VectorSearch {
  Write-Section "Vector Search (semantic cache)"
  $vsIdx = Get-Cfg 'VECTOR_SEARCH_INDEX_ID'
  $vsEp  = Get-Cfg 'VECTOR_SEARCH_INDEX_ENDPOINT_ID'
  $vsHost = Get-Cfg 'VECTOR_SEARCH_ENDPOINT_HOST'
  if ($vsIdx -and $vsEp -and $vsHost) {
    Write-ItemOk "configured in .env (index $vsIdx, endpoint $vsEp)"
    return
  }
  Write-ItemMiss "VECTOR_SEARCH_* not set"
  if ($Check) { return }
  $idx = (& gcloud --project $ProjectId --quiet ai indexes list --region $Region --filter='displayName=semantic-cache-index' --format='value(name.basename())' 2>$null | Select-Object -First 1)
  if (-not $idx) {
    $metaFile = [System.IO.Path]::GetTempFileName()
    $metaJson = '{"config":{"dimensions":768,"approximateNeighborsCount":150,"distanceMeasureType":"DOT_PRODUCT_DISTANCE","featureNormType":"NONE","shardSize":"SHARD_SIZE_SMALL","algorithmConfig":{"treeAhConfig":{"leafNodeEmbeddingCount":"10000","fractionLeafNodesToSearch":0.05}}}}'
    [System.IO.File]::WriteAllText($metaFile, $metaJson, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "  creating index (several minutes)..."
    & gcloud --project $ProjectId --quiet ai indexes create --region $Region --display-name semantic-cache-index --metadata-file $metaFile --index-update-method stream-update | Out-Null
    Remove-Item -LiteralPath $metaFile -Force -ErrorAction SilentlyContinue
    $idx = (& gcloud --project $ProjectId --quiet ai indexes list --region $Region --filter='displayName=semantic-cache-index' --format='value(name.basename())' | Select-Object -First 1)
  }
  $idx = $idx.Trim()
  Write-ItemOk "index $idx"
  $ep = (& gcloud --project $ProjectId --quiet ai index-endpoints list --region $Region --filter='displayName=semantic-cache-endpoint' --format='value(name.basename())' 2>$null | Select-Object -First 1)
  if (-not $ep) {
    & gcloud --project $ProjectId --quiet ai index-endpoints create --region $Region --display-name semantic-cache-endpoint --public-endpoint-enabled | Out-Null
    $ep = (& gcloud --project $ProjectId --quiet ai index-endpoints list --region $Region --filter='displayName=semantic-cache-endpoint' --format='value(name.basename())' | Select-Object -First 1)
  }
  $ep = $ep.Trim()
  Write-ItemOk "endpoint $ep"
  $deployed = (& gcloud --project $ProjectId --quiet ai index-endpoints describe $ep --region $Region --format='value(deployedIndexes.id)' 2>$null)
  if (-not ($deployed -match 'semantic_cache')) {
    Write-Host "  deploying index to endpoint (can take 30-60 min)..."
    & gcloud --project $ProjectId --quiet ai index-endpoints deploy-index $ep --region $Region --index $idx --deployed-index-id semantic_cache --display-name semantic-cache --machine-type e2-standard-2 --min-replica-count 1 --max-replica-count 1 | Out-Null
  }
  $epHost = (& gcloud --project $ProjectId --quiet ai index-endpoints describe $ep --region $Region --format='value(publicEndpointDomainName)').Trim()
  Set-DotEnvValue 'VECTOR_SEARCH_INDEX_ID' $idx
  Set-DotEnvValue 'VECTOR_SEARCH_INDEX_ENDPOINT_ID' $ep
  Set-DotEnvValue 'VECTOR_SEARCH_ENDPOINT_HOST' $epHost
  Write-ItemOk "wrote VECTOR_SEARCH_* to .env"
}

function Step-DataCollectors {
  Write-Section "Apigee data collectors"
  $resp = Invoke-GoogleApi -Method 'GET' -Uri "$ApigeeBase/datacollectors" -AllowError
  $have = @()
  if ($resp -and $resp.dataCollectors) { $have = @($resp.dataCollectors | ForEach-Object { $_.name }) }
  $dcs = @(
    'dc_model_name:STRING', 'dc_user_email:STRING', 'dc_cache_status:STRING', 'dc_prompt_token_count:INTEGER',
    'dc_candidates_token_count:INTEGER', 'dc_total_token_count:INTEGER', 'dc_llm_input_token:INTEGER', 'dc_llm_output_token:INTEGER'
  )
  foreach ($dc in $dcs) {
    $parts = $dc -split ':'
    if ($have -contains $parts[0]) { Write-ItemOk $parts[0] }
    else {
      Write-ItemMiss $parts[0]
      if (-not $Check) {
        Invoke-GoogleApi -Method 'POST' -Uri "$ApigeeBase/datacollectors" -Body @{ name = $parts[0]; type = $parts[1] } | Out-Null
        Write-ItemOk "created $($parts[0])"
      }
    }
  }
}

function Step-Backends {
  Write-Section "Cloud Run backends"
  $svcDir = Join-Path $RootDir 'services'
  foreach ($svc in @(
    @{ Name = 'customer-service-api';  Env = 'SERVICE=customer-service' },
    @{ Name = 'business-insights-api'; Env = 'SERVICE=business-insights' }
  )) {
    & gcloud --project $ProjectId --quiet run services describe $svc.Name --region $Region *> $null
    if ($LASTEXITCODE -eq 0) { Write-ItemOk "Cloud Run $($svc.Name)" } else { Write-ItemMiss "Cloud Run $($svc.Name)" }
    if ($Check) { continue }
    & gcloud --project $ProjectId --quiet run deploy $svc.Name --source $svcDir --region $Region --no-allow-unauthenticated --set-env-vars $svc.Env --min-instances 0 --max-instances 5 --memory 512Mi | Out-Null
    foreach ($inv in @($ProxySa, $UiMgmtSa)) {
      & gcloud --project $ProjectId --quiet run services add-iam-policy-binding $svc.Name --region $Region --member "serviceAccount:$inv" --role roles/run.invoker | Out-Null
    }
    $url = (& gcloud --project $ProjectId --quiet run services describe $svc.Name --region $Region --format='value(status.url)').Trim()
    Write-ItemOk "deployed $($svc.Name): $url"
  }
}

function Set-KvmEntry([string]$EnvName, [string]$MapName, [string]$EntryKey, [string]$EntryVal) {
  $base = "$ApigeeBase/environments/$EnvName/keyvaluemaps/$MapName/entries"
  $body = @{ name = $EntryKey; value = $EntryVal }
  try {
    Invoke-GoogleApi -Method 'PUT' -Uri "$base/$EntryKey" -Body $body | Out-Null
  } catch {
    Invoke-GoogleApi -Method 'POST' -Uri $base -Body $body | Out-Null
  }
}

function Step-Kvms {
  Write-Section "Apigee KVMs"
  $cardPath = Join-Path $RootDir 'apigee\config\model_rate_card.json'
  $minifiedCard = (& $PyCmd -c "import json,sys; c=json.load(open(sys.argv[1],encoding='utf-8')); c.pop('_comment',None); print(json.dumps(c,separators=(',',':')))" $cardPath).Trim()

  foreach ($envName in (@($EnvDev, $EnvProd) | Select-Object -Unique)) {
    $maps = @(Invoke-GoogleApi -Method 'GET' -Uri "$ApigeeBase/environments/$envName/keyvaluemaps" -AllowError)
    foreach ($kvm in @('ai-model-rates', 'customer-tools-config')) {
      if ($maps -contains $kvm) { Write-ItemOk "$envName/$kvm" } else { Write-ItemMiss "$envName/$kvm" }
    }
    if ($Check) { continue }
    if ($maps -notcontains 'ai-model-rates') {
      Invoke-GoogleApi -Method 'POST' -Uri "$ApigeeBase/environments/$envName/keyvaluemaps" -Body @{ name = 'ai-model-rates'; encrypted = $true } -AllowError | Out-Null
    }
    Set-KvmEntry $envName 'ai-model-rates' 'rate_card' $minifiedCard
    Write-ItemOk "synced rate_card -> $envName/ai-model-rates"
  }
}

function Deploy-ProxyBundle([string]$ProxyName, [string]$EnvName) {
  $srcDir = Join-Path $RootDir "apigee\proxies\$ProxyName"
  $distDir = Join-Path $RootDir 'apigee\dist'
  New-Item -ItemType Directory -Path $distDir -Force | Out-Null
  $zipPath = Join-Path $distDir "$ProxyName.zip"
  $tmpRender = Join-Path ([System.IO.Path]::GetTempPath()) ("apigee-render-" + [Guid]::NewGuid().ToString('N'))
  try {
    & $PyCmd (Join-Path $RootDir 'apigee\scripts\render_tokens.py') $srcDir $tmpRender
    if ($LASTEXITCODE -ne 0) { Stop-Fail "render_tokens.py failed for $ProxyName" }
    # Build ZIP with POSIX forward-slash paths ('apiproxy/...') required by Apigee X.
    & $PyCmd -c @"
import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
apiproxy = os.path.join(src, 'apiproxy')
with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as zf:
    for root, _, files in os.walk(apiproxy):
        for f in sorted(files):
            if f == '.DS_Store': continue
            full = os.path.join(root, f)
            rel = os.path.relpath(full, src).replace(os.sep, '/')
            zf.write(full, rel)
"@ $tmpRender $zipPath
    if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed packaging $ProxyName.zip" }
  } finally {
    Remove-Item -LiteralPath $tmpRender -Recurse -Force -ErrorAction SilentlyContinue
  }

  $headers = @{ 'Authorization' = "Bearer $(Get-ApigeeToken)"; 'x-goog-user-project' = $ProjectId }
  $bytes = [System.IO.File]::ReadAllBytes($zipPath)
  $imp = Invoke-RestMethod -Method 'POST' -Uri "$ApigeeBase/apis?name=$ProxyName&action=import" -Headers $headers -ContentType 'application/octet-stream' -Body $bytes
  $rev = $imp.revision
  if (-not $rev) { Stop-Fail "Import failed for $ProxyName" }
  $depUrl = "$ApigeeBase/environments/$EnvName/apis/$ProxyName/revisions/$rev/deployments?override=true&serviceAccount=$([Uri]::EscapeDataString($ProxySa))"
  Invoke-RestMethod -Method 'POST' -Uri $depUrl -Headers $headers | Out-Null
  Write-ItemOk "deployed $ProxyName rev $rev -> $EnvName"
}

function Step-Proxies {
  Write-Section "Apigee proxies -> $EnvDev, $EnvProd"
  if ($Check) {
    foreach ($p in @('ai-gateway-v1', 'customer-service-v1', 'business-insights-v1')) {
      $d = Invoke-GoogleApi -Method 'GET' -Uri "$ApigeeBase/environments/$EnvProd/apis/$p/deployments" -AllowError
      if ($d -and $d.deployments -and $d.deployments.Count -gt 0) { Write-ItemOk $p } else { Write-ItemMiss $p }
    }
    return
  }
  Assert-ApigeeHosts

  $instResp = Invoke-GoogleApi -Method 'GET' -Uri "$ApigeeBase/instances" -AllowError
  $natIps = @()
  if ($instResp -and $instResp.instances) {
    foreach ($inst in $instResp.instances) {
      $natResp = Invoke-GoogleApi -Method 'GET' -Uri "$ApigeeBase/instances/$($inst.name)/natAddresses" -AllowError
      if ($natResp -and $natResp.natAddresses) {
        $natIps += @($natResp.natAddresses | Where-Object { $_.state -eq 'ACTIVE' } | ForEach-Object { $_.ipAddress })
      }
    }
  }
  $natCsv = ($natIps -join ',')

  foreach ($envName in (@($EnvDev, $EnvProd) | Select-Object -Unique)) {
    Invoke-GoogleApi -Method 'POST' -Uri "$ApigeeBase/environments/$envName/keyvaluemaps" -Body @{ name = 'customer-tools-config'; encrypted = $true } -AllowError | Out-Null
    Set-KvmEntry $envName 'customer-tools-config' 'refund.maxAmount' '50'
    Set-KvmEntry $envName 'customer-tools-config' 'refund.limitedProducts' 'Customer Service Tools MCP'
    Set-KvmEntry $envName 'customer-tools-config' 'internal.allowedIps' $natCsv
    Set-KvmEntry $envName 'customer-tools-config' 'internal.enforce' 'true'
    foreach ($p in @('ai-gateway-v1', 'customer-service-v1', 'business-insights-v1')) {
      Deploy-ProxyBundle $p $envName
    }
  }
  Write-Host "  NOTE: the /mcp tools-gateway proxy is created in the Apigee UI (MCP proxy), not from this repo."
}

function Step-Products {
  Write-Section "API products, developers and apps"
  if ($Check) {
    $resp = Invoke-GoogleApi -Method 'GET' -Uri "$ApigeeBase/apiproducts" -AllowError
    $n = if ($resp -and $resp.apiProduct) { @($resp.apiProduct).Count } else { 0 }
    if ($n -gt 0) { Write-ItemOk "$n API products" } else { Write-ItemMiss "API products" }
    return
  }
  & $PyCmd (Join-Path $RootDir 'apigee\scripts\provision_unified_credentials.py') --org $ApigeeOrg --dev $AdminMail
  if ($LASTEXITCODE -ne 0) { Stop-Fail "provision_unified_credentials.py failed." }
  & $PyCmd (Join-Path $RootDir 'apigee\scripts\provision_business_products.py')
  if ($LASTEXITCODE -ne 0) { Stop-Fail "provision_business_products.py failed." }
}

function Step-Ui {
  Write-Section "UI (Cloud Run)"
  & gcloud --project $ProjectId --quiet run services describe $UiSvc --region $Region *> $null
  if ($LASTEXITCODE -eq 0) { Write-ItemOk "Cloud Run $UiSvc" } else { Write-ItemMiss "Cloud Run $UiSvc" }
  if ($Check) { return }
  Assert-ApigeeHosts
  $uiDir = Join-Path $RootDir 'ui'
  Push-Location $uiDir
  try {
    & npm install --no-audit --no-fund
    if ($LASTEXITCODE -ne 0) { Stop-Fail "npm install failed." }
    & npm run build
    if ($LASTEXITCODE -ne 0) { Stop-Fail "npm run build failed." }
    & npm test
    if ($LASTEXITCODE -ne 0) { Stop-Fail "npm test failed." }
    $sha = 'bootstrap'
    if (Get-Command git -ErrorAction SilentlyContinue) {
      $gitSha = (& git rev-parse --short=7 HEAD 2>$null)
      if ($gitSha) { $sha = $gitSha.Trim() }
    }
    $artifactRepo = Get-Cfg 'ARTIFACT_REPO' "$Region-docker.pkg.dev/$ProjectId/cloud-run-source-deploy"
    $img = "$artifactRepo/${UiSvc}:$sha"
    & gcloud builds submit --tag $img --project $ProjectId .
    if ($LASTEXITCODE -ne 0) { Stop-Fail "gcloud builds submit failed." }
    & gcloud artifacts docker tags add $img "$artifactRepo/${UiSvc}:latest" --quiet 2>$null
    $envVars = "GCP_PROJECT_ID=$ProjectId,APIGEE_ORG=$ApigeeOrg,GCP_REGION=$Region,APIGEE_HOST_PROD=$(Get-Cfg 'APIGEE_HOST_PROD'),APIGEE_HOST_DEV=$(Get-Cfg 'APIGEE_HOST_DEV'),DEMO_ADMIN_EMAIL=$AdminMail,SSO_USER_EMAIL=$(Get-Cfg 'SSO_USER_EMAIL' $AdminMail)"
    & gcloud run deploy $UiSvc --image $img --region $Region --platform managed --no-allow-unauthenticated --ingress internal-and-cloud-load-balancing --service-account $UiMgmtSa --set-env-vars $envVars --update-labels "git-sha=$sha" --project $ProjectId
    if ($LASTEXITCODE -ne 0) { Stop-Fail "gcloud run deploy failed." }
    Write-ItemOk "deployed $UiSvc"
  } finally {
    Pop-Location
  }
}

foreach ($s in $Steps) {
  switch ($s) {
    'apis'           { Step-Apis }
    'apigee'         { Step-Apigee }
    'iam'            { Step-Iam }
    'modelarmor'     { Step-ModelArmor }
    'vectorsearch'   { Step-VectorSearch }
    'datacollectors' { Step-DataCollectors }
    'backends'       { Step-Backends }
    'kvms'           { Step-Kvms }
    'proxies'        { Step-Proxies }
    'products'       { Step-Products }
    'ui'             { Step-Ui }
    default          { Stop-Fail "Unknown step: $s (valid: $($AllSteps -join ', '))" }
  }
}

if ($Check) {
  Write-Host ""
  if ($script:Missing -eq 0) {
    Write-Host "Everything is in place." -ForegroundColor Green
  } else {
    Write-Host "$($script:Missing) item(s) missing. Run .\scripts\bootstrap.ps1 to create them." -ForegroundColor Yellow
  }
}
