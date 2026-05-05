# ═══════════════════════════════════════════════════════════════════
# Fordrax Motrix+ Agent — Windows Uninstaller
# ═══════════════════════════════════════════════════════════════════
# Set-ExecutionPolicy Bypass -Scope Process -Force; iwr https://motrix.fordrax.com/agent/uninstall.ps1 -UseBasicParsing | iex
# ═══════════════════════════════════════════════════════════════════

try {
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Dir = "C:\ProgramData\Motrix"
$TaskName = "MotrixAgent"
$TrayTask = "MotrixTray"

Write-Host ""
Write-Host "  ================================================================" -ForegroundColor Red
Write-Host "    FORDRAX MOTRIX+ AGENT — DESINSTALADOR" -ForegroundColor Red
Write-Host "  ================================================================" -ForegroundColor Red
Write-Host ""

# 1. Stop tasks
Write-Host "[1/4] Deteniendo agente..." -ForegroundColor Cyan
Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
Stop-ScheduledTask -TaskName $TrayTask -ErrorAction SilentlyContinue
# Kill any running PowerShell agent processes
Get-Process powershell -ErrorAction SilentlyContinue | Where-Object {
    try { $_.MainModule.FileName -and $_.CommandLine -match "motrix" } catch { $false }
} | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep 2
Write-Host "    [OK] Agente detenido" -ForegroundColor Green

# 2. Remove scheduled tasks
Write-Host "[2/4] Eliminando tareas programadas..." -ForegroundColor Cyan
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName $TrayTask -Confirm:$false -ErrorAction SilentlyContinue
Write-Host "    [OK] Tareas eliminadas" -ForegroundColor Green

# 3. Remove files
Write-Host "[3/4] Eliminando archivos..." -ForegroundColor Cyan
if (Test-Path $Dir) {
    Remove-Item -Path $Dir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "    [OK] $Dir eliminado" -ForegroundColor Green
} else {
    Write-Host "    [OK] Directorio no existia" -ForegroundColor Green
}

# 4. Verify
Write-Host "[4/4] Verificando..." -ForegroundColor Cyan
$taskExists = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
$dirExists = Test-Path $Dir
if (-not $taskExists -and -not $dirExists) {
    Write-Host "    [OK] Desinstalacion completa" -ForegroundColor Green
} else {
    Write-Host "    [!!] Algunos elementos no se pudieron eliminar" -ForegroundColor Yellow
    if ($taskExists) { Write-Host "    Tarea '$TaskName' sigue existiendo" -ForegroundColor Yellow }
    if ($dirExists)  { Write-Host "    Directorio $Dir sigue existiendo" -ForegroundColor Yellow }
}

Write-Host ""
Write-Host "  ================================================================" -ForegroundColor Green
Write-Host "    MOTRIX AGENT DESINSTALADO" -ForegroundColor Green
Write-Host "  ================================================================" -ForegroundColor Green
Write-Host ""

} catch {
    Write-Host "  [ERROR] $_" -ForegroundColor Red
}

Read-Host "Presiona ENTER para cerrar"
