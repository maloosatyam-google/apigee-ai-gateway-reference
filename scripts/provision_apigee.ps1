#Requires -Version 5.1
<#
.SYNOPSIS
  Provisions Apigee X (non-peered PSC + Global External HTTPS Load Balancer, PAYG
  INTERMEDIATE environments, and API Analytics) on Windows PowerShell ONLY when
  Apigee is not already installed in the configured GCP project.

.DESCRIPTION
  Supports two provisioning engines (via -Mode or APIGEE_PROVISIONER in .env):
    - auto      (default) Uses Terraform if installed; automatically falls back to gcloud + REST API
    - terraform Uses .\terraform
    - gcloud    Uses pure gcloud + PowerShell Invoke-RestMethod (no Terraform, bash, curl, or jq needed)

.EXAMPLE
  .\scripts\provision_apigee.ps1
  .\scripts\provision_apigee.ps1 -Gcloud
  .\scripts\provision_apigee.ps1 -Check
  .\scripts\provision_apigee.ps1 -WaitSsl
  .\scripts\provision_apigee.ps1 -Destroy
#>
[CmdletBinding()]
param(
  [ValidateSet('auto', 'terraform', 'gcloud')]
  [string]$Mode = '',
  [switch]$Gcloud,
  [switch]$Terraform,
  [switch]$Check,
  [switch]$Force,
  [switch]$WaitSsl,
  [switch]$Destroy
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$TfDir   = Join-Path $RootDir 'terraform'
$EnvFile = Join-Path $RootDir '.env'

function Import-DotEnv([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return }
  foreach ($raw in Get-Content -LiteralPath $Path -Encoding UTF8) {
    $line = $raw.Trim()
    if (-not $line -or $line.StartsWith('#') -or -not $line.Contains('=')) { continue }
    $idx = $line.IndexOf('=')
    $key = ($line.Substring(0, $idx) -replace '^export\s+', '').Trim()
    if ($key -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { continue }
    $existing = [Environment]::GetEnvironmentVariable($key)
    if ([string]::IsNullOrEmpty($existing)) {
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

function Write-Step([string]$Msg) { Write-Host "`n==> $Msg" -ForegroundColor Cyan }
function Write-Ok([string]$Msg)   { Write-Host "  [OK] $Msg" -ForegroundColor Green }
function Write-Warn([string]$Msg) { Write-Host "  [WARN] $Msg" -ForegroundColor Yellow }
function Stop-Fail([string]$Msg)  { Write-Error "  [FAIL] $Msg"; exit 1 }

function Test-PlaceholderHost([string]$HostVal) {
  return ([string]::IsNullOrWhiteSpace($HostVal) -or $HostVal -eq 'example.com' -or $HostVal.EndsWith('.example.com'))
}

Import-DotEnv $EnvFile

$ProjectId = Get-Cfg 'GCP_PROJECT_ID' (Get-Cfg 'GCP_PROJECT' (Get-Cfg 'APIGEE_ORG'))
$Region    = Get-Cfg 'GCP_REGION' 'asia-southeast1'
$ApigeeOrg = Get-Cfg 'APIGEE_ORG' $ProjectId
$EnvDev    = Get-Cfg 'APIGEE_ENV_DEV' 'dev'
$EnvProd   = Get-Cfg 'APIGEE_ENV_PROD' 'prod'
$HostProd  = Get-Cfg 'APIGEE_HOST_PROD' ''
$HostDev   = Get-Cfg 'APIGEE_HOST_DEV' $HostProd
$Billing   = Get-Cfg 'APIGEE_BILLING_TYPE' 'PAYG'
$Routing   = Get-Cfg 'APIGEE_ROUTING' 'external'
$LbPrefix  = Get-Cfg 'APIGEE_LB_PREFIX' 'apigee'
$PscCidr   = Get-Cfg 'APIGEE_PSC_CIDR' '10.0.0.0/28'

if ($Gcloud)    { $Provisioner = 'gcloud' }
elseif ($Terraform) { $Provisioner = 'terraform' }
elseif ($Mode)  { $Provisioner = $Mode }
else            { $Provisioner = Get-Cfg 'APIGEE_PROVISIONER' 'auto' }

if ([string]::IsNullOrWhiteSpace($ProjectId) -or $ProjectId -eq 'your-gcp-project') {
  Stop-Fail "Set GCP_PROJECT_ID in $EnvFile (copy .env.example to .env) before running provision_apigee.ps1."
}

if (-not (Get-Command gcloud -ErrorAction SilentlyContinue)) {
  Stop-Fail "Missing required command: gcloud (install Google Cloud SDK and run 'gcloud auth login')."
}

function Get-GcpToken {
  $tok = (& gcloud auth print-access-token 2>$null)
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($tok)) {
    $tok = (& gcloud auth application-default print-access-token 2>$null)
  }
  if ([string]::IsNullOrWhiteSpace($tok)) {
    Stop-Fail "Not authenticated with gcloud. Run 'gcloud auth login' first."
  }
  return $tok.Trim()
}

function Invoke-ApigeeRest {
  param(
    [string]$Method,
    [string]$Uri,
    [object]$Body = $null,
    [switch]$AllowNotFound
  )
  $headers = @{
    'Authorization'       = "Bearer $(Get-GcpToken)"
    'x-goog-user-project' = $ProjectId
  }
  try {
    if ($null -ne $Body) {
      $json = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 10 -Compress }
      return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($json))
    } else {
      return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers
    }
  } catch {
    $code = 0
    if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
    if ($AllowNotFound -and ($code -eq 404 -or $code -eq 403)) { return $null }
    throw
  }
}

function Wait-ApigeeOperation([string]$Label, [object]$Op) {
  if ($null -eq $Op -or [string]::IsNullOrWhiteSpace($Op.name)) {
    Write-Ok "$Label completed"
    return
  }
  $opName = $Op.name
  Write-Host "  waiting on $opName ($Label)..."
  $elapsed = 0
  while ($true) {
    $cur = Invoke-ApigeeRest -Method 'GET' -Uri "https://apigee.googleapis.com/v1/$opName"
    if ($cur.error) {
      Stop-Fail "$Label failed: $($cur.error | ConvertTo-Json -Compress)"
    }
    if ($cur.done -eq $true) {
      Write-Ok "$Label ready (${elapsed}s)"
      return
    }
    Start-Sleep -Seconds 15
    $elapsed += 15
    if (($elapsed % 60) -eq 0) {
      Write-Host "    still provisioning $Label (${elapsed}s elapsed)..."
    }
  }
}

function Test-ApigeeInstalled {
  $orgObj = Invoke-ApigeeRest -Method 'GET' -Uri "https://apigee.googleapis.com/v1/organizations/$ApigeeOrg" -AllowNotFound
  if ($null -eq $orgObj -or $orgObj.state -ne 'ACTIVE') { return $false }

  $envs = Invoke-ApigeeRest -Method 'GET' -Uri "https://apigee.googleapis.com/v1/organizations/$ApigeeOrg/environments" -AllowNotFound
  $envList = @($envs)
  $tfState = Join-Path $TfDir 'terraform.tfstate'
  if (Test-Path -LiteralPath $tfState) {
    foreach ($need in @($EnvDev, $EnvProd)) {
      if ($need -and ($envList -notcontains $need)) { return $false }
    }
  } else {
    if ($envList.Count -eq 0) { return $false }
  }
  return $true
}

function Sync-HostsFromTerraform {
  $tfState = Join-Path $TfDir 'terraform.tfstate'
  if (-not (Get-Command terraform -ErrorAction SilentlyContinue) -or -not (Test-Path -LiteralPath $tfState)) { return }
  $raw = (& terraform "-chdir=$TfDir" output -json environment_hosts 2>$null)
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) { return }
  $map = $raw | ConvertFrom-Json
  $pHost = $map.$EnvProd
  $dHost = $map.$EnvDev
  if ($pHost -and (Test-PlaceholderHost $script:HostProd)) {
    Set-DotEnvValue 'APIGEE_HOST_PROD' $pHost
    $script:HostProd = $pHost
    Write-Ok "Wrote APIGEE_HOST_PROD=$pHost to .env"
  }
  if ($dHost -and (Test-PlaceholderHost $script:HostDev)) {
    Set-DotEnvValue 'APIGEE_HOST_DEV' $dHost
    $script:HostDev = $dHost
    Write-Ok "Wrote APIGEE_HOST_DEV=$dHost to .env"
  }
}

function Invoke-GcloudCompute([string[]]$ArgsList) {
  & gcloud --project $ProjectId --quiet @ArgsList | Out-Null
  return ($LASTEXITCODE -eq 0)
}

function Install-ViaTerraform {
  if (-not (Get-Command terraform -ErrorAction SilentlyContinue)) {
    Stop-Fail "Terraform not found in PATH. Install Terraform >= 1.5 or re-run with -Gcloud."
  }
  $tfvars = Join-Path $TfDir 'terraform.tfvars'
  if (-not (Test-Path -LiteralPath $tfvars)) {
    Write-Step "Generating terraform\terraform.tfvars (PSC external HTTPS LB, $Billing Intermediate, Analytics)"
    $envs = @($EnvDev, $EnvProd) | Where-Object { $_ } | Select-Object -Unique
    $lines = @(
      "project_id   = `"$ProjectId`"",
      "region       = `"$Region`"",
      "billing_type = `"$Billing`"",
      "routing      = `"$Routing`"",
      "",
      "environments = {"
    )
    foreach ($e in $envs) {
      $lines += "  `"$e`" = { type = `"INTERMEDIATE`", analytics = true }"
    }
    $lines += "}"

    $custom = @{}
    if ($EnvDev -and -not (Test-PlaceholderHost $HostDev)) { $custom["$EnvDev-group"] = @($HostDev) }
    if ($EnvProd -and -not (Test-PlaceholderHost $HostProd)) {
      $g = "$EnvProd-group"
      if (-not $custom.ContainsKey($g)) { $custom[$g] = @($HostProd) }
      elseif ($custom[$g] -notcontains $HostProd) { $custom[$g] += $HostProd }
    }
    if ($custom.Count -gt 0) {
      $lines += ""
      $lines += "envgroup_hostnames = {"
      foreach ($k in $custom.Keys) {
        $arr = ($custom[$k] | ForEach-Object { "`"$_`"" }) -join ', '
        $lines += "  `"$k`" = [$arr]"
      }
      $lines += "}"
    }
    [System.IO.File]::WriteAllLines($tfvars, $lines, (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok "Created terraform\terraform.tfvars"
  }

  if ([string]::IsNullOrEmpty($env:GOOGLE_OAUTH_ACCESS_TOKEN) -and [string]::IsNullOrEmpty($env:GOOGLE_APPLICATION_CREDENTIALS)) {
    $env:GOOGLE_OAUTH_ACCESS_TOKEN = Get-GcpToken
  }

  Write-Step "Enabling bootstrap APIs on $ProjectId"
  & gcloud services enable serviceusage.googleapis.com cloudresourcemanager.googleapis.com --project $ProjectId --quiet
  if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed to enable bootstrap APIs." }

  Write-Step "Initializing Terraform"
  & terraform "-chdir=$TfDir" init -upgrade=false
  if ($LASTEXITCODE -ne 0) { Stop-Fail "terraform init failed." }

  Write-Step "Applying Terraform (Apigee X $Billing, PSC + Global HTTPS LB, Intermediate Envs & Analytics — ~30-45 min)"
  & terraform "-chdir=$TfDir" apply -parallelism=1 -auto-approve
  if ($LASTEXITCODE -ne 0) { Stop-Fail "terraform apply failed." }

  Sync-HostsFromTerraform
}

function Install-ViaGcloud {
  $apiBase = "https://apigee.googleapis.com/v1/organizations/$ApigeeOrg"

  Write-Step "1/7 Enabling Google Cloud APIs on $ProjectId"
  & gcloud --project $ProjectId --quiet services enable `
    serviceusage.googleapis.com `
    cloudresourcemanager.googleapis.com `
    apigee.googleapis.com `
    apihub.googleapis.com `
    compute.googleapis.com
  if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed to enable Google Cloud APIs." }
  Write-Ok "Core APIs enabled"

  Write-Step "2/7 Apigee X Organization ($ApigeeOrg, $Billing, PSC non-peered)"
  $existingOrg = Invoke-ApigeeRest -Method 'GET' -Uri $apiBase -AllowNotFound
  if ($null -ne $existingOrg) {
    Write-Ok "Organization $ApigeeOrg already exists"
  } else {
    $orgBody = @{
      name              = $ProjectId
      displayName       = $ProjectId
      description       = "Apigee X ($Billing) AI & MCP Tools Gateway"
      runtimeType       = 'CLOUD'
      billingType       = $Billing
      disableVpcPeering = $true
      analyticsRegion   = $Region
    }
    $op = Invoke-ApigeeRest -Method 'POST' -Uri "https://apigee.googleapis.com/v1/organizations?parent=projects/$ProjectId" -Body $orgBody
    Wait-ApigeeOperation "Apigee organization $ApigeeOrg" $op
  }

  Write-Step "3/7 PSC Consumer Network & Ingress IP"
  $netName = "$LbPrefix-psc-network"
  $subName = "$LbPrefix-psc-subnet"
  $lbIp = ''
  if ($Routing -in @('external', 'internal')) {
    if (Invoke-GcloudCompute @('compute', 'networks', 'describe', $netName)) {
      Write-Ok "VPC network $netName exists"
    } else {
      & gcloud --project $ProjectId --quiet compute networks create $netName --subnet-mode=custom | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating VPC $netName" }
      Write-Ok "Created VPC network $netName"
    }
    if (Invoke-GcloudCompute @('compute', 'networks', 'subnets', 'describe', $subName, "--region=$Region")) {
      Write-Ok "Subnet $subName exists"
    } else {
      & gcloud --project $ProjectId --quiet compute networks subnets create $subName --network=$netName "--region=$Region" "--range=$PscCidr" | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating subnet $subName" }
      Write-Ok "Created subnet $subName ($PscCidr)"
    }
  }
  if ($Routing -eq 'external') {
    $ipName = "$LbPrefix-ip"
    if (-not (Invoke-GcloudCompute @('compute', 'addresses', 'describe', $ipName, '--global'))) {
      & gcloud --project $ProjectId --quiet compute addresses create $ipName --ip-version=IPV4 --global | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating global IP $ipName" }
    }
    $lbIp = (& gcloud --project $ProjectId --quiet compute addresses describe $ipName --global --format='value(address)').Trim()
    Write-Ok "Global External IP ${ipName}: $lbIp"
  } elseif ($Routing -eq 'internal') {
    $ipName = "$LbPrefix-psc-ip"
    if (-not (Invoke-GcloudCompute @('compute', 'addresses', 'describe', $ipName, "--region=$Region"))) {
      & gcloud --project $ProjectId --quiet compute addresses create $ipName "--region=$Region" --subnet=$subName | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating internal IP $ipName" }
    }
    $lbIp = (& gcloud --project $ProjectId --quiet compute addresses describe $ipName "--region=$Region" --format='value(address)').Trim()
    Write-Ok "Internal PSC IP ${ipName}: $lbIp"
  }

  Write-Step "4/7 Apigee X Runtime Instance ($Region — first run takes ~25-35 min)"
  $inst = Invoke-ApigeeRest -Method 'GET' -Uri "$apiBase/instances/$Region" -AllowNotFound
  if ($null -ne $inst) {
    Write-Ok "Instance $Region already exists"
  } else {
    $op = Invoke-ApigeeRest -Method 'POST' -Uri "$apiBase/instances" -Body @{
      name               = $Region
      location           = $Region
      consumerAcceptList = @($ProjectId)
    }
    Wait-ApigeeOperation "Apigee instance $Region" $op
    $inst = Invoke-ApigeeRest -Method 'GET' -Uri "$apiBase/instances/$Region"
  }
  $serviceAttachment = $inst.serviceAttachment
  if ([string]::IsNullOrWhiteSpace($serviceAttachment)) {
    Stop-Fail "Could not resolve serviceAttachment on instance $Region"
  }
  Write-Ok "PSC Service Attachment: $serviceAttachment"

  Write-Step "5/7 Apigee Environments ($EnvDev, $EnvProd), Instance Attachments & Analytics"
  $envs = @($EnvDev, $EnvProd) | Where-Object { $_ } | Select-Object -Unique
  $attsResp = Invoke-ApigeeRest -Method 'GET' -Uri "$apiBase/instances/$Region/attachments" -AllowNotFound
  $attachedEnvs = @()
  if ($attsResp -and $attsResp.attachments) {
    $attachedEnvs = @($attsResp.attachments | ForEach-Object { $_.environment })
  }

  foreach ($e in $envs) {
    $existingEnv = Invoke-ApigeeRest -Method 'GET' -Uri "$apiBase/environments/$e" -AllowNotFound
    if ($null -ne $existingEnv) {
      Write-Ok "Environment $e exists"
    } else {
      $envBody = @{
        name        = $e
        displayName = $e
        description = if ($Billing -eq 'PAYG') { 'INTERMEDIATE environment' } else { 'Environment' }
      }
      if ($Billing -eq 'PAYG') { $envBody['type'] = 'INTERMEDIATE' }
      $op = Invoke-ApigeeRest -Method 'POST' -Uri "$apiBase/environments" -Body $envBody
      Wait-ApigeeOperation "Environment $e" $op
    }

    if ($attachedEnvs -contains $e) {
      Write-Ok "Instance attachment $e exists"
    } else {
      $op = Invoke-ApigeeRest -Method 'POST' -Uri "$apiBase/instances/$Region/attachments" -Body @{ environment = $e }
      Wait-ApigeeOperation "Attach $e -> $Region" $op
    }

    if ($Billing -eq 'PAYG') {
      $addons = Invoke-ApigeeRest -Method 'GET' -Uri "$apiBase/environments/$e/addonsConfig" -AllowNotFound
      if ($addons -and $addons.analyticsConfig -and $addons.analyticsConfig.enabled -eq $true) {
        Write-Ok "API Analytics enabled on $e"
      } else {
        $op = Invoke-ApigeeRest -Method 'POST' -Uri "$apiBase/environments/$e/addonsConfig:setAddonEnablement" -Body @{ analyticsEnabled = $true }
        Wait-ApigeeOperation "Enable API Analytics on $e" $op
      }
    }
  }

  Write-Step "6/7 Apigee Environment Groups & Hostnames"
  $ipDash = $lbIp -replace '\.', '-'
  $allDomains = New-Object System.Collections.Generic.List[string]
  foreach ($e in $envs) {
    $grp = "$e-group"
    if ($e -eq $EnvProd -and -not (Test-PlaceholderHost $script:HostProd)) {
      $h = $script:HostProd
    } elseif ($e -eq $EnvDev -and -not (Test-PlaceholderHost $script:HostDev)) {
      $h = $script:HostDev
    } elseif ($Routing -eq 'external' -and $ipDash) {
      $h = "$grp.$ipDash.nip.io"
    } else {
      $h = "$grp.$ProjectId.internal"
    }
    if (-not $allDomains.Contains($h)) { $allDomains.Add($h) }

    $existingGrp = Invoke-ApigeeRest -Method 'GET' -Uri "$apiBase/envgroups/$grp" -AllowNotFound
    if ($null -ne $existingGrp) {
      Write-Ok "EnvGroup $grp exists ($h)"
    } else {
      $op = Invoke-ApigeeRest -Method 'POST' -Uri "$apiBase/envgroups" -Body @{ name = $grp; hostnames = @($h) }
      Wait-ApigeeOperation "EnvGroup $grp" $op
    }

    $gAttsResp = Invoke-ApigeeRest -Method 'GET' -Uri "$apiBase/envgroups/$grp/attachments" -AllowNotFound
    $gAtts = @()
    if ($gAttsResp -and $gAttsResp.envgroupAttachments) {
      $gAtts = @($gAttsResp.envgroupAttachments | ForEach-Object { $_.environment })
    }
    if ($gAtts -contains $e) {
      Write-Ok "EnvGroup attachment $grp -> $e exists"
    } else {
      $op = Invoke-ApigeeRest -Method 'POST' -Uri "$apiBase/envgroups/$grp/attachments" -Body @{ environment = $e }
      Wait-ApigeeOperation "Attach $e -> $grp" $op
    }

    if ($e -eq $EnvProd -and (Test-PlaceholderHost $script:HostProd)) {
      Set-DotEnvValue 'APIGEE_HOST_PROD' $h
      $script:HostProd = $h
      Write-Ok "Wrote APIGEE_HOST_PROD=$h to .env"
    }
    if ($e -eq $EnvDev -and (Test-PlaceholderHost $script:HostDev)) {
      Set-DotEnvValue 'APIGEE_HOST_DEV' $h
      $script:HostDev = $h
      Write-Ok "Wrote APIGEE_HOST_DEV=$h to .env"
    }
  }
  if ($EnvProd -eq $EnvDev -and (Test-PlaceholderHost $script:HostProd) -and -not (Test-PlaceholderHost $script:HostDev)) {
    Set-DotEnvValue 'APIGEE_HOST_PROD' $script:HostDev
    $script:HostProd = $script:HostDev
  }

  Write-Step "7/7 Northbound Routing ($Routing)"
  if ($Routing -eq 'external') {
    $neg     = "$LbPrefix-neg"
    $backend = "$LbPrefix-backend"
    $urlmap  = "$LbPrefix-urlmap"
    $proxy   = "$LbPrefix-https-proxy"
    $fwd     = "$LbPrefix-fwd-rule"
    $domainsCsv = ($allDomains -join ',')
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $hashBytes = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($domainsCsv))
    $certHash = ([BitConverter]::ToString($hashBytes) -replace '-', '').Substring(0, 6).ToLowerInvariant()
    $certName = "$LbPrefix-cert-$certHash"

    if (Invoke-GcloudCompute @('compute', 'network-endpoint-groups', 'describe', $neg, "--region=$Region")) {
      Write-Ok "PSC NEG $neg exists"
    } else {
      & gcloud --project $ProjectId --quiet compute network-endpoint-groups create $neg `
        --network-endpoint-type=private-service-connect `
        "--psc-target-service=$serviceAttachment" `
        "--region=$Region" `
        "--network=$netName" `
        "--subnet=$subName" | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating PSC NEG $neg" }
      Write-Ok "Created PSC NEG $neg"
    }

    if (Invoke-GcloudCompute @('compute', 'backend-services', 'describe', $backend, '--global')) {
      Write-Ok "Backend service $backend exists"
    } else {
      & gcloud --project $ProjectId --quiet compute backend-services create $backend `
        --load-balancing-scheme=EXTERNAL_MANAGED --protocol=HTTPS --timeout=300 --global | Out-Null
      & gcloud --project $ProjectId --quiet compute backend-services add-backend $backend `
        "--network-endpoint-group=$neg" "--network-endpoint-group-region=$Region" --global | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating backend service $backend" }
      Write-Ok "Created backend service $backend -> $neg"
    }

    if (Invoke-GcloudCompute @('compute', 'url-maps', 'describe', $urlmap)) {
      Write-Ok "URL map $urlmap exists"
    } else {
      & gcloud --project $ProjectId --quiet compute url-maps create $urlmap "--default-service=$backend" | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating URL map $urlmap" }
      Write-Ok "Created URL map $urlmap"
    }

    if (Invoke-GcloudCompute @('compute', 'ssl-certificates', 'describe', $certName, '--global')) {
      Write-Ok "Managed SSL certificate $certName exists ($domainsCsv)"
    } else {
      & gcloud --project $ProjectId --quiet compute ssl-certificates create $certName "--domains=$domainsCsv" --global | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating managed SSL cert $certName" }
      Write-Ok "Created managed SSL certificate $certName ($domainsCsv)"
    }

    if (Invoke-GcloudCompute @('compute', 'target-https-proxies', 'describe', $proxy)) {
      Write-Ok "Target HTTPS proxy $proxy exists"
    } else {
      & gcloud --project $ProjectId --quiet compute target-https-proxies create $proxy `
        "--url-map=$urlmap" "--ssl-certificates=$certName" | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating target HTTPS proxy $proxy" }
      Write-Ok "Created target HTTPS proxy $proxy"
    }

    if (Invoke-GcloudCompute @('compute', 'forwarding-rules', 'describe', $fwd, '--global')) {
      Write-Ok "Global forwarding rule $fwd exists"
    } else {
      & gcloud --project $ProjectId --quiet compute forwarding-rules create $fwd `
        --load-balancing-scheme=EXTERNAL_MANAGED --network-tier=PREMIUM `
        "--address=$LbPrefix-ip" --global "--target-https-proxy=$proxy" --ports=443 | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating forwarding rule $fwd" }
      Write-Ok "Created global HTTPS forwarding rule $fwd (${lbIp}:443)"
    }
  } elseif ($Routing -eq 'internal') {
    $ep = "$LbPrefix-psc-endpoint"
    if (Invoke-GcloudCompute @('compute', 'forwarding-rules', 'describe', $ep, "--region=$Region")) {
      Write-Ok "Internal PSC endpoint $ep exists"
    } else {
      & gcloud --project $ProjectId --quiet compute forwarding-rules create $ep `
        "--region=$Region" "--network=$netName" "--address=$LbPrefix-psc-ip" `
        "--target-service-attachment=$serviceAttachment" | Out-Null
      if ($LASTEXITCODE -ne 0) { Stop-Fail "Failed creating internal PSC endpoint $ep" }
      Write-Ok "Created internal PSC endpoint $ep ($lbIp)"
    }
  }

  Write-Step "Apigee X Provisioning Summary (gcloud + REST)"
  Write-Host "  Apigee Org:   $ApigeeOrg"
  Write-Host "  Instance:     $Region"
  Write-Host "  Ingress IP:   $(if ($lbIp) { $lbIp } else { 'n/a' })"
  Write-Host "  Host (prod):  $(if ($script:HostProd) { $script:HostProd } else { 'n/a' })"
  Write-Host "  Host (dev):   $(if ($script:HostDev) { $script:HostDev } else { 'n/a' })"
}

function Uninstall-ApigeeResources {
  $tfState = Join-Path $TfDir 'terraform.tfstate'
  if ($Provisioner -eq 'terraform' -or ($Provisioner -eq 'auto' -and (Test-Path -LiteralPath $tfState) -and (Get-Command terraform -ErrorAction SilentlyContinue))) {
    if ([string]::IsNullOrEmpty($env:GOOGLE_OAUTH_ACCESS_TOKEN) -and [string]::IsNullOrEmpty($env:GOOGLE_APPLICATION_CREDENTIALS)) {
      $env:GOOGLE_OAUTH_ACCESS_TOKEN = Get-GcpToken
    }
    Write-Step "Destroying Terraform-managed Apigee X resources in $ProjectId"
    & terraform "-chdir=$TfDir" destroy -parallelism=1 -auto-approve
    return
  }
  Write-Step "Destroying gcloud-managed PSC Load Balancer & Apigee X resources in $ProjectId"
  Invoke-GcloudCompute @('compute', 'forwarding-rules', 'delete', "$LbPrefix-fwd-rule", '--global') | Out-Null
  Invoke-GcloudCompute @('compute', 'forwarding-rules', 'delete', "$LbPrefix-psc-endpoint", "--region=$Region") | Out-Null
  Invoke-GcloudCompute @('compute', 'target-https-proxies', 'delete', "$LbPrefix-https-proxy") | Out-Null
  Invoke-GcloudCompute @('compute', 'url-maps', 'delete', "$LbPrefix-urlmap") | Out-Null
  $certs = (& gcloud --project $ProjectId --quiet compute ssl-certificates list "--filter=name~^$LbPrefix-cert-" --format='value(name)' 2>$null)
  foreach ($c in @($certs)) {
    if ($c) { Invoke-GcloudCompute @('compute', 'ssl-certificates', 'delete', $c.Trim(), '--global') | Out-Null }
  }
  Invoke-GcloudCompute @('compute', 'backend-services', 'delete', "$LbPrefix-backend", '--global') | Out-Null
  Invoke-GcloudCompute @('compute', 'network-endpoint-groups', 'delete', "$LbPrefix-neg", "--region=$Region") | Out-Null
  Invoke-GcloudCompute @('compute', 'addresses', 'delete', "$LbPrefix-ip", '--global') | Out-Null
  Invoke-GcloudCompute @('compute', 'addresses', 'delete', "$LbPrefix-psc-ip", "--region=$Region") | Out-Null
  Invoke-GcloudCompute @('compute', 'networks', 'subnets', 'delete', "$LbPrefix-psc-subnet", "--region=$Region") | Out-Null
  Invoke-GcloudCompute @('compute', 'networks', 'delete', "$LbPrefix-psc-network") | Out-Null
  Invoke-ApigeeRest -Method 'DELETE' -Uri "https://apigee.googleapis.com/v1/organizations/$ApigeeOrg" -AllowNotFound | Out-Null
  Write-Ok "Destroy commands completed"
}

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------
if ($Destroy) {
  Uninstall-ApigeeResources
  exit 0
}

$installed = Test-ApigeeInstalled
if ($installed) {
  if ($Check) {
    Write-Ok "Apigee X organization '$ApigeeOrg' is installed (state: ACTIVE)"
    exit 0
  }
  if (-not $Force) {
    Write-Ok "Apigee X organization '$ApigeeOrg' is already installed — skipping Apigee provisioning."
    Sync-HostsFromTerraform
    exit 0
  }
  Write-Warn "Apigee X organization '$ApigeeOrg' exists, proceeding anyway because -Force was set."
} else {
  if ($Check) {
    Write-Warn "No complete Apigee X installation found for '$ApigeeOrg'"
    exit 1
  }
}

$engine = $Provisioner
if ($engine -eq 'auto') {
  if (Get-Command terraform -ErrorAction SilentlyContinue) {
    $engine = 'terraform'
  } else {
    Write-Warn "Terraform not found in PATH — falling back to pure gcloud + Apigee REST API provisioning."
    $engine = 'gcloud'
  }
}

if ($engine -eq 'terraform') {
  Install-ViaTerraform
} else {
  Install-ViaGcloud
}

if ($WaitSsl -and $script:HostProd -and -not (Test-PlaceholderHost $script:HostProd)) {
  $maxWait = if ($env:SSL_WAIT_SECONDS) { [int]$env:SSL_WAIT_SECONDS } else { 1200 }
  $elapsed = 0
  Write-Step "Waiting for HTTPS Load Balancer & Google-managed SSL Certificate ($($script:HostProd))"
  while ($true) {
    try {
      $resp = Invoke-WebRequest -Uri "https://$($script:HostProd)/" -Method GET -TimeoutSec 10 -UseBasicParsing -ErrorAction Stop
      if ($resp.StatusCode -gt 0) {
        Write-Ok "HTTPS endpoint is live on $($script:HostProd) (HTTP $($resp.StatusCode))"
        break
      }
    } catch {
      if ($_.Exception.Response) {
        $code = [int]$_.Exception.Response.StatusCode
        Write-Ok "HTTPS endpoint is live on $($script:HostProd) (HTTP $code)"
        break
      }
    }
    if ($elapsed -ge $maxWait) {
      Write-Warn "SSL certificate is still provisioning after ${maxWait}s; continuing (Google-managed certs finish asynchronously)."
      break
    }
    $certInfo = (& gcloud compute ssl-certificates list --project $ProjectId "--filter=managed.domains:$($script:HostProd)" --format='value(name,managed.status)' 2>$null | Select-Object -First 1)
    Write-Host "  waiting (${elapsed}s/${maxWait}s) — cert: $(if ($certInfo) { $certInfo } else { 'pending' })"
    Start-Sleep -Seconds 30
    $elapsed += 30
  }
}
