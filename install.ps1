# ═══════════════════════════════════════════════════════════════════
# Fordrax Motrix+ Agent — One-Line Windows Installer
# ZERO DEPENDENCIES — solo PowerShell (ya viene en Windows)
# ═══════════════════════════════════════════════════════════════════
# COMANDO UNICO (PowerShell como Admin):
#   Set-ExecutionPolicy Bypass -Scope Process -Force; $env:MTX_AGENT_TOKEN="mtxa_..."; iwr https://motrix.fordrax.com/agent/install.ps1 -UseBasicParsing | iex
# ═══════════════════════════════════════════════════════════════════

$Dir = "C:\ProgramData\Motrix"
$AgentUrl = "https://motrix.fordrax.com/agent/motrix_agent.ps1"
$AgentPath = Join-Path $Dir "motrix_agent.ps1"
$ConfigPath = Join-Path $Dir "config.env"
$LogDir = Join-Path $Dir "logs"
$TaskName = "MotrixAgent"
$Gateway = if($env:MTX_AGENT_URL){$env:MTX_AGENT_URL}else{"https://motrix.fordrax.com"}

try {
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Write-Host ""
Write-Host "  ================================================================" -ForegroundColor Cyan
Write-Host "    FORDRAX MOTRIX+ AGENT — ZERO-DEPENDENCY INSTALLER" -ForegroundColor Cyan
Write-Host "    Solo PowerShell. Sin Python. Sin Java. Sin nada mas." -ForegroundColor DarkGray
Write-Host "  ================================================================" -ForegroundColor Cyan
Write-Host ""

# 1. Admin
Write-Host "[1/7] Verificando administrador..." -ForegroundColor Cyan
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "    [XX] Requiere PowerShell como Administrador" -ForegroundColor Red
    Read-Host "ENTER para cerrar"; return
}
Write-Host "    [OK] Administrador confirmado" -ForegroundColor Green

# 2. Token
Write-Host "[2/7] Verificando token..." -ForegroundColor Cyan
if (-not $env:MTX_AGENT_TOKEN) {
    Write-Host '    [XX] Falta $env:MTX_AGENT_TOKEN' -ForegroundColor Red
    Write-Host '    Ejecuta primero: $env:MTX_AGENT_TOKEN = "mtxa_..."' -ForegroundColor Yellow
    Read-Host "ENTER para cerrar"; return
}
Write-Host "    [OK] Token: $($env:MTX_AGENT_TOKEN.Substring(0,16))..." -ForegroundColor Green

# 3. Directories
Write-Host "[3/7] Creando directorios..." -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $Dir | Out-Null
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
Write-Host "    [OK] $Dir" -ForegroundColor Green

# 4. Download
Write-Host "[4/7] Descargando agente PowerShell..." -ForegroundColor Cyan
Invoke-WebRequest -Uri $AgentUrl -OutFile $AgentPath -UseBasicParsing
Write-Host "    [OK] $AgentPath" -ForegroundColor Green

# 5. Config
Write-Host "[5/7] Guardando configuracion..." -ForegroundColor Cyan
"MTX_AGENT_TOKEN=$($env:MTX_AGENT_TOKEN)`nMTX_AGENT_URL=$Gateway" | Set-Content $ConfigPath -Encoding UTF8
try {
    $acl = Get-Acl $ConfigPath
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule("BUILTIN\Administrators","FullControl","Allow")))
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule("NT AUTHORITY\SYSTEM","FullControl","Allow")))
    Set-Acl $ConfigPath $acl
} catch {}
Write-Host "    [OK] Config guardada (SYSTEM + Admins only)" -ForegroundColor Green

# 6. Task Scheduler
Write-Host "[6/7] Registrando tarea programada..." -ForegroundColor Cyan
$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Start-Sleep 1
}
$psExe = (Get-Command powershell.exe).Source
$action = New-ScheduledTaskAction -Execute $psExe -Argument "-ExecutionPolicy Bypass -NoProfile -WindowStyle Hidden -File `"$AgentPath`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -RestartCount 9999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit (New-TimeSpan -Days 365) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "Fordrax Motrix+ Agent" | Out-Null
Write-Host "    [OK] Tarea '$TaskName' — arranca con Windows, auto-restart" -ForegroundColor Green

# 7. Start
Write-Host "[7/7] Iniciando agente..." -ForegroundColor Cyan
Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
Start-Sleep 3
Start-Process -WindowStyle Hidden -FilePath $psExe -ArgumentList "-ExecutionPolicy Bypass -NoProfile -File `"$AgentPath`""
Write-Host "    [OK] Motrix Agent CORRIENDO" -ForegroundColor Green

Write-Host ""
Write-Host "  ================================================================" -ForegroundColor Green
Write-Host "    INSTALACION COMPLETA — ZERO DEPENDENCIES" -ForegroundColor Green
Write-Host "  ================================================================" -ForegroundColor Green
Write-Host ""
Write-Host "  Agente:  $AgentPath (PowerShell puro)"
Write-Host "  Config:  $ConfigPath"
Write-Host "  Logs:    $LogDir"
Write-Host "  Tarea:   $TaskName"
Write-Host ""
Write-Host "  Controles:" -ForegroundColor Cyan
Write-Host "    Start-ScheduledTask $TaskName"
Write-Host "    Stop-ScheduledTask  $TaskName"
Write-Host "    Get-Content $LogDir\agent.log -Tail 30 -Wait"
Write-Host ""
Write-Host "  Verifica en: https://motrix.fordrax.com/agents" -ForegroundColor White
Write-Host ""

} catch {
    Write-Host ""
    Write-Host "  [ERROR] $_" -ForegroundColor Red
    Write-Host "  Linea: $($_.InvocationInfo.ScriptLineNumber)" -ForegroundColor DarkGray
    Write-Host ""
}

Read-Host "Presiona ENTER para cerrar"
