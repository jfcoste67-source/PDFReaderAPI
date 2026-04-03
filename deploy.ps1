<#
.SYNOPSIS
    Deploy the Invoice PDF Reader FastAPI service to the remote Ubuntu VPS.

.DESCRIPTION
    - Uploads app files via SCP
    - Installs Python deps in a virtualenv
    - Creates a systemd service (uvicorn on 127.0.0.1:8001, internal only)
    - Generates a random API key stored in the systemd unit (PDF_API_KEY)
    - NOT exposed through nginx — Node app calls http://127.0.0.1:8001 directly

.PARAMETER SshUser
    SSH login user (default: root)

.PARAMETER SshKeyPath
    Path to the normalized SSH private key (default: ssh.normalized.key)

.EXAMPLE
    .\deploy.ps1
    .\deploy.ps1 -SshUser root -SshKeyPath .\ssh.normalized.key
#>
param(
    [Parameter(Mandatory = $false)]
    [string]$SshUser = "root",

    [Parameter(Mandatory = $false)]
    [string]$SshKeyPath = "ssh.normalized.key"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ── Configuration ───────────────────────────────────────────────────────────
$RemoteHost   = "69.62.105.107"
$RemoteDir    = "/opt/pdf-reader"
$ServiceName  = "pdf-reader"
$AppPort      = 8001          # internal only; 80/443 nginx, 3001 node, 5000 dotnet are taken
$NginxSnippet = "/etc/nginx/snippets/pdf-reader.conf"
$LocalFiles   = @("main.py", "extractor.py", "requirements.txt")

$SshOpts = "-i `"$SshKeyPath`" -o StrictHostKeyChecking=no"
$SshTarget = "$SshUser@$RemoteHost"

function Invoke-Remote {
    param([string]$Cmd)
    $full = "ssh $SshOpts $SshTarget `"$Cmd`""
    Write-Host "  >> $Cmd" -ForegroundColor DarkGray
    $out = Invoke-Expression $full
    if ($LASTEXITCODE -ne 0) { throw "Remote command failed (exit $LASTEXITCODE): $Cmd" }
    return $out
}

function Copy-ToRemote {
    param([string]$Local, [string]$Remote)
    $full = "scp $SshOpts `"$Local`" `"${SshTarget}:${Remote}`""
    Write-Host "  >> scp $Local → $Remote" -ForegroundColor DarkGray
    Invoke-Expression $full | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "SCP failed for $Local" }
}

# ── Validate key file exists ─────────────────────────────────────────────────
if (-not (Test-Path $SshKeyPath)) {
    Write-Error "SSH key not found: $SshKeyPath"
    exit 1
}

Write-Host "`n=== Invoice PDF Reader - Deployment ===" -ForegroundColor Cyan
Write-Host "Target : $SshTarget"
Write-Host "Port   : $AppPort  (internal only - Node app calls http://127.0.0.1:$AppPort)`n"

# ── 1. Create remote directory ───────────────────────────────────────────────
Write-Host "[1/6] Creating remote directory $RemoteDir ..."
Invoke-Remote "mkdir -p $RemoteDir"

# ── 2. Upload application files ──────────────────────────────────────────────
Write-Host "[2/6] Uploading application files ..."
foreach ($f in $LocalFiles) {
    if (-not (Test-Path $f)) { throw "Local file not found: $f" }
    Copy-ToRemote $f "$RemoteDir/$f"
}

# ── 3. Python virtualenv + dependencies ─────────────────────────────────────
Write-Host "[3/5] Setting up Python virtualenv and installing dependencies ..."
Invoke-Remote "set -e; apt-get install -y python3 python3-pip python3-venv > /dev/null 2>&1; python3 -m venv $RemoteDir/venv; $RemoteDir/venv/bin/pip install --quiet --upgrade pip; $RemoteDir/venv/bin/pip install --quiet -r $RemoteDir/requirements.txt"

# ── 4. Generate API key + systemd service unit ──────────────────────────────
Write-Host "[4/5] Installing systemd service ($ServiceName) ..."

# Reuse existing key if service already deployed, otherwise generate a new one
$ExistingKey = Invoke-Remote "grep -oP '(?<=PDF_API_KEY=)\S+' /etc/systemd/system/${ServiceName}.service 2>/dev/null || echo ''"
$ApiKey = if ($ExistingKey -and $ExistingKey.Length -gt 10) { $ExistingKey.Trim() } else {
    Invoke-Remote "python3 -c 'import secrets; print(secrets.token_hex(32))'"
}

$ServiceUnit = @"
[Unit]
Description=Invoice PDF Reader (FastAPI)
After=network.target

[Service]
Type=simple
User=www-data
WorkingDirectory=$RemoteDir
ExecStart=$RemoteDir/venv/bin/uvicorn main:app --host 127.0.0.1 --port $AppPort --workers 2
Restart=on-failure
RestartSec=5
Environment=PYTHONUNBUFFERED=1
Environment=PDF_API_KEY=$ApiKey

[Install]
WantedBy=multi-user.target
"@

# Escape for shell here-doc
$ServiceUnitEscaped = $ServiceUnit -replace '"', '\"'
Invoke-Remote "cat > /etc/systemd/system/${ServiceName}.service << 'UNIT_EOF'`n$ServiceUnit`nUNIT_EOF"
Invoke-Remote "chmod 600 /etc/systemd/system/${ServiceName}.service"  # key is in the unit file
Invoke-Remote "chown -R www-data:www-data $RemoteDir"
Invoke-Remote "systemctl daemon-reload"
Invoke-Remote "systemctl enable $ServiceName"
Invoke-Remote "systemctl restart $ServiceName"

# ── 5. Smoke test ────────────────────────────────────────────────────────────
Write-Host "[5/5] Smoke-testing service ..."
Start-Sleep -Seconds 3
$Status = Invoke-Remote "systemctl is-active $ServiceName"
if ($Status -ne "active") {
    Write-Warning "Service may not be running. Printing journal:"
    Invoke-Remote "journalctl -u $ServiceName -n 30 --no-pager" | Write-Host
} else {
    Write-Host "`n  Service is active." -ForegroundColor Green
}

Write-Host "`n=== Deployment complete ===" -ForegroundColor Cyan
Write-Host "Internal endpoint : http://127.0.0.1:$AppPort/extract  (Node app only)"
Write-Host "Service logs      : ssh -i $SshKeyPath $SshTarget 'journalctl -u $ServiceName -f'"
Write-Host ""
Write-Host "Add this to your Node app's .env:" -ForegroundColor Yellow
Write-Host "  PDF_API_URL=http://127.0.0.1:$AppPort" -ForegroundColor Yellow
Write-Host "  PDF_API_KEY=$ApiKey" -ForegroundColor Yellow
