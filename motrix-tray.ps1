# ---
# Fordrax Motrix Cortex S7 - System Tray Companion (Windows)
# Runs in user session, communicates with the background service
# 4 options: Update, Policy, About, System Check
# ---

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$Dir = "C:\ProgramData\MotrixCortex"
$BinPath = Join-Path $Dir "motrix-agent.exe"
$ConfigPath = Join-Path $Dir "config.yaml"
$GatewayUrl = "https://motrix.fordrax.com"
$TaskName = "MotrixCortexAgent"
$TrayTitle = "Fordrax Motrix Cortex S7"
$CurrentVersion = "unknown"

# -- Create icon from embedded base64 (cyan M+ on dark bg) ---
function New-TrayIcon {
    $bmp = New-Object System.Drawing.Bitmap(16, 16)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.Clear([System.Drawing.Color]::FromArgb(10, 10, 15))
    $g.DrawString("M", (New-Object System.Drawing.Font("Consolas", 9, [System.Drawing.FontStyle]::Bold)),
        (New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(0, 188, 212))),
        (New-Object System.Drawing.PointF(1, 0)))
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

# -- Get local version ---
function Get-LocalVersion {
    try {
        $output = & $BinPath --version 2>&1 | Out-String
        if ($output -match "v([\d]+\.[\d]+\.[\d]+\-?[A-Za-z0-9]*)") { return $Matches[1] }
        if ($output -match "([\d]+\.[\d]+\.[\d]+)") { return $Matches[1] }
        return $CurrentVersion
    } catch { return $CurrentVersion }
}

# -- Get remote version ---
function Get-RemoteVersion {
    try {
        $resp = Invoke-RestMethod -Uri "$GatewayUrl/api/agent/version" -TimeoutSec 10 -ErrorAction SilentlyContinue
        return $resp.version
    } catch { return $null }
}

# -- Check sync status ---
function Get-SyncStatus {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) { return @{ Running = $false; Status = "NO INSTALADO" } }
    $running = $task.State -eq "Running"

    # Check last heartbeat by file modification time
    $configAge = (Get-Date) - (Get-Item $ConfigPath -ErrorAction SilentlyContinue).LastWriteTime
    $synced = $configAge.TotalMinutes -lt 5

    return @{
        Running = $running
        Status = if ($running) { "SINCRONIZADO" } else { "DETENIDO" }
        TaskState = $task.State
    }
}

# -- Menu action: Buscar Actualizaciones ---
function Start-UpdateCheck {
    $local = Get-LocalVersion
    $remote = Get-RemoteVersion

    if (-not $remote) {
        [System.Windows.Forms.MessageBox]::Show(
            "No se pudo conectar al gateway.`n`nURL: $GatewayUrl`nVerifique su conexion a internet.",
            "$TrayTitle - Actualizacion",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
        return
    }

    if ($remote -eq $local) {
        [System.Windows.Forms.MessageBox]::Show(
            "El agente esta actualizado.`n`nVersion local: v$local`nVersion remota: v$remote",
            "$TrayTitle - Actualizado",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        )
        return
    }

    $result = [System.Windows.Forms.MessageBox]::Show(
        "Nueva version disponible!`n`nLocal: v$local`nRemota: v$remote`n`nDesea actualizar ahora?`nEl agente se reiniciara automaticamente.",
        "$TrayTitle - Actualizacion disponible",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )

    if ($result -eq [System.Windows.Forms.DialogResult]::Yes) {
        try {
            # Elevate to Admin for stop/download/start
            $updateScript = @"
Stop-ScheduledTask -TaskName '$TaskName' -ErrorAction SilentlyContinue
Stop-Process -Name 'motrix-agent*' -Force -ErrorAction SilentlyContinue
Start-Sleep 3
Invoke-WebRequest -Uri '$GatewayUrl/agent/dist/motrix-agent-windows-amd64.exe' -OutFile '$BinPath' -UseBasicParsing
Start-ScheduledTask -TaskName '$TaskName'
"@
            $updateFile = Join-Path $Dir "update-agent.ps1"
            Set-Content -Path $updateFile -Value $updateScript -Encoding ASCII
            $proc = Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$updateFile`"" -Verb RunAs -Wait -PassThru
            Remove-Item $updateFile -ErrorAction SilentlyContinue
            if ($proc.ExitCode -eq 0) {
                Start-Sleep 2
                $newVer = Get-LocalVersion
                [System.Windows.Forms.MessageBox]::Show(
                    "Agente actualizado exitosamente.`n`nNueva version: v$newVer`nServicio reiniciado.",
                    "$TrayTitle - Actualizado",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Information
                )
            } else {
                [System.Windows.Forms.MessageBox]::Show(
                    "La actualizacion no se completo.`nCodigo de salida: $($proc.ExitCode)",
                    "$TrayTitle - Error",
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                )
            }
        } catch {
            [System.Windows.Forms.MessageBox]::Show(
                "Error al actualizar: $_",
                "$TrayTitle - Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            )
        }
    }
}

# -- Menu action: Comprobar Politica ---
function Start-PolicyCheck {
    $sync = Get-SyncStatus
    $configExists = Test-Path $ConfigPath
    $configContent = if ($configExists) { Get-Content $ConfigPath -Raw } else { "No encontrado" }

    # Extract key config values
    $agentId = if ($configContent -match 'agent_id:\s*"?([^"\n]+)') { $Matches[1] } else { "N/A" }
    $gateway = if ($configContent -match 'gateway_url:\s*"?([^"\n]+)') { $Matches[1] } else { "N/A" }
    $modules = if ($configContent -match 'enabled_modules:') { "Configurados" } else { "Default" }
    $rae = if ($configContent -match 'rae_enabled:\s*true') { "HABILITADO" } else { "DESHABILITADO" }

    [System.Windows.Forms.MessageBox]::Show(
        "=== POLITICA DEL AGENTE ===`n`n" +
        "Agent ID: $agentId`n" +
        "Gateway: $gateway`n" +
        "Modulos: $modules`n" +
        "RAE Auto-Fix: $rae`n" +
        "Servicio: $($sync.Status)`n" +
        "Config: $ConfigPath`n`n" +
        "Ultima sincronizacion con el gateway en cada heartbeat (cada 60s).",
        "$TrayTitle - Politica",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    )
}

# -- Menu action: Acerca de ---
function Start-About {
    $ver = Get-LocalVersion
    $binDate = (Get-Item $BinPath -ErrorAction SilentlyContinue).LastWriteTime
    $binSize = [math]::Round((Get-Item $BinPath -ErrorAction SilentlyContinue).Length / 1MB, 1)
    $sync = Get-SyncStatus
    $os = [System.Environment]::OSVersion.VersionString
    $hostname = [System.Net.Dns]::GetHostName()

    [System.Windows.Forms.MessageBox]::Show(
        "FORDRAX MOTRIX CORTEX S7 AGENT`n" +
        "Cognitive Security Fabric`n`n" +
        "Version: v$ver`n" +
        "Binario: $binSize MB ($binDate)`n" +
        "Hostname: $hostname`n" +
        "OS: $os`n" +
        "Servicio: $($sync.Status)`n`n" +
        "Fordrax Solutions`n" +
        "Mexico & Worldwide 2026",
        "$TrayTitle - Acerca de",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    )
}

# -- Menu action: Verificacion de Sistema ---
function Start-SystemCheck {
    $checks = @()

    # Check 1: Binary exists
    $binExists = Test-Path $BinPath
    $checks += "$(if($binExists){'[OK]'}else{'[XX]'}) Binario: $(if($binExists){"$BinPath ($('{0:N1}' -f ((Get-Item $BinPath).Length/1MB)) MB)"}else{'NO ENCONTRADO'})"

    # Check 2: Config exists
    $cfgExists = Test-Path $ConfigPath
    $checks += "$(if($cfgExists){'[OK]'}else{'[XX]'}) Config: $(if($cfgExists){$ConfigPath}else{'NO ENCONTRADO'})"

    # Check 3: Service running
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $taskOk = $task -and $task.State -eq "Running"
    $checks += "$(if($taskOk){'[OK]'}else{'[XX]'}) Servicio: $(if($task){$task.State}else{'NO REGISTRADO'})"

    # Check 4: Process running
    $proc = Get-Process -Name "motrix-agent*" -ErrorAction SilentlyContinue
    $procOk = $null -ne $proc
    $checks += "$(if($procOk){'[OK]'}else{'[XX]'}) Proceso: $(if($procOk){"PID $($proc.Id), RAM $([math]::Round($proc.WorkingSet64/1MB,1)) MB"}else{'NO CORRIENDO'})"

    # Check 5: Gateway connectivity
    $gwOk = $false
    try {
        $resp = Invoke-WebRequest -Uri "$GatewayUrl/api/agent/heartbeat" -Method POST -ContentType "application/json" -Body '{"token":"check"}' -UseBasicParsing -TimeoutSec 5 -ErrorAction SilentlyContinue
        $gwOk = $resp.StatusCode -lt 500
    } catch {
        try { $gwOk = $_.Exception.Response.StatusCode.value__ -lt 500 } catch {}
    }
    $checks += "$(if($gwOk){'[OK]'}else{'[XX]'}) Gateway: $(if($gwOk){"$GatewayUrl (conectado)"}else{'SIN CONEXION'})"

    # Check 6: Windows Defender
    try {
        $defender = Get-MpComputerStatus -ErrorAction SilentlyContinue
        $defOk = $defender.RealTimeProtectionEnabled
        $checks += "$(if($defOk){'[OK]'}else{'[!!]'}) Defender: $(if($defOk){'Real-Time Protection ACTIVO'}else{'DESHABILITADO (riesgo)'})"
    } catch {
        $checks += "[??] Defender: No se pudo verificar"
    }

    # Check 7: Firewall
    try {
        $fw = Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object {$_.Enabled -eq $true}
        $fwOk = $fw.Count -gt 0
        $checks += "$(if($fwOk){'[OK]'}else{'[!!]'}) Firewall: $($fw.Count) perfiles activos"
    } catch {
        $checks += "[??] Firewall: No se pudo verificar"
    }

    $allOk = ($checks | Where-Object { $_ -match '^\[XX\]' }).Count -eq 0
    $icon = if ($allOk) { [System.Windows.Forms.MessageBoxIcon]::Information } else { [System.Windows.Forms.MessageBoxIcon]::Warning }

    [System.Windows.Forms.MessageBox]::Show(
        "=== VERIFICACION DE SISTEMA ===`n`n" +
        ($checks -join "`n") + "`n`n" +
        "$(if($allOk){'Todos los componentes operativos.'}else{'Se detectaron problemas. Revise los items marcados [XX].'})",
        "$TrayTitle - Sistema",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        $icon
    )
}

# ---
# MAIN - Create system tray
# ---

$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Icon = New-TrayIcon
$notify.Visible = $true

# Update tooltip with status
$sync = Get-SyncStatus
$ver = Get-LocalVersion
$notify.Text = "Motrix Cortex S7 v$ver - $($sync.Status)"

# Context menu (right click)
$menu = New-Object System.Windows.Forms.ContextMenuStrip

$menuUpdate = $menu.Items.Add("Buscar actualizaciones")
$menuUpdate.Add_Click({ Start-UpdateCheck })

$menuPolicy = $menu.Items.Add("Comprobar politica")
$menuPolicy.Add_Click({ Start-PolicyCheck })

$menuSystem = $menu.Items.Add("Verificacion de sistema")
$menuSystem.Add_Click({ Start-SystemCheck })

$menu.Items.Add("-") | Out-Null  # Separator

$menuAbout = $menu.Items.Add("Acerca de")
$menuAbout.Add_Click({ Start-About })

$menuExit = $menu.Items.Add("Cerrar tray")
$menuExit.Add_Click({
    $notify.Visible = $false
    $notify.Dispose()
    [System.Windows.Forms.Application]::Exit()
})

$notify.ContextMenuStrip = $menu

# Left click - show version + sync status
$notify.Add_Click({
    if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $v = Get-LocalVersion
        $s = Get-SyncStatus
        $notify.ShowBalloonTip(3000, "Motrix Cortex S7",
            "Version: v$v`nEstado: $($s.Status)`nServicio: $($s.TaskState)",
            [System.Windows.Forms.ToolTipIcon]::Info)
    }
})

# Refresh tooltip every 30 seconds
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 30000
$timer.Add_Tick({
    $s = Get-SyncStatus
    $v = Get-LocalVersion
    $notify.Text = "Motrix Cortex S7 v$v - $($s.Status)"
})
$timer.Start()

# Run message loop
[System.Windows.Forms.Application]::Run()
