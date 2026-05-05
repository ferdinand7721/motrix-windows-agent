# ═══════════════════════════════════════════════════════════════════
# Fordrax Motrix Cortex S7 Agent — Go Binary Installer (Windows)
# ZERO DEPENDENCIES — single EXE, no Python, no Java, no runtime
# ═══════════════════════════════════════════════════════════════════
# Set-ExecutionPolicy Bypass -Scope Process -Force; $env:MTX_TENANT_ID="..."; $env:MTX_API_KEY="..."; iwr https://motrix.fordrax.com/agent/install-cortex.ps1 -UseBasicParsing | iex
# ═══════════════════════════════════════════════════════════════════

$Dir = "C:\ProgramData\MotrixCortex"
$BinUrl = "https://motrix.fordrax.com/agent/dist/motrix-agent-windows-amd64.exe"
$BinPath = Join-Path $Dir "motrix-agent.exe"
$ConfigPath = Join-Path $Dir "config.yaml"
$LogDir = Join-Path $Dir "logs"
$TaskName = "MotrixCortexAgent"
$GatewayUrl = if($env:MTX_GATEWAY_URL){$env:MTX_GATEWAY_URL}else{"https://motrix.fordrax.com"}

try {
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Write-Host ""
Write-Host "  ================================================================" -ForegroundColor Cyan
Write-Host "    FORDRAX MOTRIX CORTEX S7 — GO AGENT INSTALLER" -ForegroundColor Cyan
Write-Host "    Single binary. Zero dependencies. 5 security modules." -ForegroundColor DarkGray
Write-Host "  ================================================================" -ForegroundColor Cyan
Write-Host ""

# 1. Admin check
Write-Host "[1/7] Verificando administrador..." -ForegroundColor Cyan
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "    [XX] Requiere PowerShell como Administrador" -ForegroundColor Red
    Read-Host "ENTER para cerrar"; return
}
Write-Host "    [OK] Administrador confirmado" -ForegroundColor Green

# 2. Credentials
Write-Host "[2/7] Verificando credenciales..." -ForegroundColor Cyan
if (-not $env:MTX_AGENT_TOKEN) {
    Write-Host '    [XX] Falta $env:MTX_AGENT_TOKEN' -ForegroundColor Red
    Write-Host '    Obtenlos en: https://motrix.fordrax.com/settings/api-keys' -ForegroundColor Yellow
    Read-Host "ENTER para cerrar"; return
}
Write-Host "    [OK] Token: $($env:MTX_AGENT_TOKEN.Substring(0,16))..." -ForegroundColor Green

# 3. Directories
Write-Host "[3/7] Creando directorios..." -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $Dir | Out-Null
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
Write-Host "    [OK] $Dir" -ForegroundColor Green

# 4. Download binary
Write-Host "[4/7] Descargando agente Go (~7MB)..." -ForegroundColor Cyan
Invoke-WebRequest -Uri $BinUrl -OutFile $BinPath -UseBasicParsing
Write-Host "    [OK] $BinPath" -ForegroundColor Green

# 5. Generate config.yaml
Write-Host "[5/7] Generando configuracion..." -ForegroundColor Cyan
$hostname = [System.Net.Dns]::GetHostName()
$configYaml = @"
# Motrix Cortex S7 Agent Configuration
# Generated: $(Get-Date -Format "yyyy-MM-dd HH:mm:ss")

agent_id: "agent-$hostname-$(Get-Random -Maximum 9999)"
tenant_id: "auto"
api_key: "$($env:MTX_AGENT_TOKEN)"
gateway_url: "$GatewayUrl"

heartbeat_interval_sec: 60
scan_interval_minutes: 15
scan_on_start: true
max_scan_duration_min: 30

rae_enabled: true
rae_authorized_categories:
  - header
  - directory
  - method
  - config

enabled_modules:
  - scanner
  - argus
  - malware
  - deception
  - rae
"@
Set-Content -Path $ConfigPath -Value $configYaml -Encoding UTF8
# Restrict permissions
$acl = Get-Acl $ConfigPath
$acl.SetAccessRuleProtection($true, $false)
# Use SID instead of name (works on all Windows languages)
$adminSid = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")
$systemSid = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-18")
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid,"FullControl","Allow")))
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid,"FullControl","Allow")))
Set-Acl $ConfigPath $acl
Write-Host "    [OK] Config: $ConfigPath (SYSTEM + Admins only)" -ForegroundColor Green

# 6. Register scheduled task
Write-Host "[6/7] Registrando servicio..." -ForegroundColor Cyan
$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Start-Sleep 1
}
$action = New-ScheduledTaskAction -Execute $BinPath -Argument "--service --config `"$ConfigPath`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -RestartCount 9999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit (New-TimeSpan -Days 365) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "Motrix Cortex S7 Agent — Cognitive Security" | Out-Null
Write-Host "    [OK] Tarea '$TaskName' registrada" -ForegroundColor Green

# 7. Start agent service
Write-Host "[7/8] Iniciando agente..." -ForegroundColor Cyan
Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
Start-Sleep 3
& $BinPath --version 2>$null
Write-Host "    [OK] Motrix Cortex Agent CORRIENDO" -ForegroundColor Green

# 8. Install system tray companion
Write-Host "[8/8] Instalando tray icon..." -ForegroundColor Cyan
$TrayUrl = "$GatewayUrl/agent/motrix-tray.ps1"
$TrayPath = Join-Path $Dir "motrix-tray.ps1"
$TrayShortcut = Join-Path ([System.Environment]::GetFolderPath('Startup')) "MotrixTray.lnk"
try {
    Invoke-WebRequest -Uri $TrayUrl -OutFile $TrayPath -UseBasicParsing
    # Create startup shortcut
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($TrayShortcut)
    $sc.TargetPath = "powershell.exe"
    $sc.Arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$TrayPath`""
    $sc.WorkingDirectory = $Dir
    $sc.Description = "Motrix Cortex S7 Tray"
    $sc.Save()
    # Launch tray now
    Start-Process powershell.exe -ArgumentList "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$TrayPath`"" -WindowStyle Hidden
    Write-Host "    [OK] Tray icon instalado (auto-inicio con Windows)" -ForegroundColor Green
} catch {
    Write-Host "    [!!] Tray icon no disponible: $_" -ForegroundColor Yellow
}

Write-Host ""
Write-Host "  ================================================================" -ForegroundColor Green
Write-Host "    CORTEX S7 AGENT INSTALADO" -ForegroundColor Green
Write-Host "  ================================================================" -ForegroundColor Green
Write-Host ""
Write-Host "  Binario:  $BinPath (Go, zero deps)"
Write-Host "  Config:   $ConfigPath"
Write-Host "  Logs:     $LogDir"
Write-Host "  Servicio: $TaskName"
Write-Host "  Tray:     $TrayPath"
Write-Host ""
Write-Host "  Modulos del agente:" -ForegroundColor Cyan
Write-Host "    SCANNER    — 60+ checks de hardening (Windows + Linux)"
Write-Host "    ARGUS      — Deteccion de ataques en tiempo real"
Write-Host "    MALWARE    — Webshell scanner + File Integrity"
Write-Host "    DECEPTION  — Honeypots + canary tokens"
Write-Host "    RAE        — Auto-remediacion con rollback"
Write-Host "    SECRET     — 20 patrones de API keys, tokens, credenciales"
Write-Host "    CODE       — 20 reglas de analisis estatico (SQLi, XSS, SSRF)"
Write-Host "    DEPENDENCY — 15 CVEs conocidas (NPM + Python)"
Write-Host "    CONFIG     — 10 checks de Docker, nginx, .env"
Write-Host ""
Write-Host "  System Tray:" -ForegroundColor Cyan
Write-Host "    Click izquierdo  — Version y estado"
Write-Host "    Click derecho    — Actualizaciones, politica, sistema, acerca de"
Write-Host ""

} catch {
    Write-Host "  [ERROR] $_" -ForegroundColor Red
}

Read-Host "Presiona ENTER para cerrar"
