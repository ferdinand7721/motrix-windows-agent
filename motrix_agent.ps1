# ═══════════════════════════════════════════════════════════════════
# Fordrax Motrix+ Agent v3.0 — Pure PowerShell (Zero Dependencies)
# ═══════════════════════════════════════════════════════════════════
# NO requiere Python, Node, ni ningún runtime externo.
# Solo PowerShell 5.1+ (incluido en Windows 10/11/Server 2016+).
# ═══════════════════════════════════════════════════════════════════

param(
    [string]$Token  = $env:MTX_AGENT_TOKEN,
    [string]$Gateway = $(if($env:MTX_AGENT_URL){$env:MTX_AGENT_URL}else{"https://motrix.fordrax.com"}),
    [int]$HeartbeatSec = 30
)

$ErrorActionPreference = "Continue"
$VERSION = "3.0.0"
$UA = "Motrix-Agent/$VERSION PowerShell"

if (-not $Token) {
    # Try reading from config file
    $cfgPath = Join-Path $PSScriptRoot "config.env"
    if (Test-Path $cfgPath) {
        Get-Content $cfgPath | ForEach-Object {
            if ($_ -match "^([^#=]+)=(.+)$") {
                if ($Matches[1].Trim() -eq "MTX_AGENT_TOKEN") { $Token = $Matches[2].Trim() }
                if ($Matches[1].Trim() -eq "MTX_AGENT_URL")   { $Gateway = $Matches[2].Trim() }
            }
        }
    }
}

if (-not $Token) {
    Write-Host "[motrix-agent] FATAL: MTX_AGENT_TOKEN no configurado" -ForegroundColor Red
    exit 1
}

$Gateway = $Gateway.TrimEnd("/")

# ─── TLS 1.2 ──────────────────────────────────────────────────────
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ─── HTTP helper ──────────────────────────────────────────────────
function Post-Json {
    param([string]$Path, [hashtable]$Body)
    $url = "$Gateway$Path"
    $json = $Body | ConvertTo-Json -Depth 10 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    try {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = "POST"
        $req.ContentType = "application/json"
        $req.UserAgent = $UA
        $req.Timeout = 30000
        $stream = $req.GetRequestStream()
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Close()
        $resp = $req.GetResponse()
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $text = $reader.ReadToEnd()
        $reader.Close()
        $resp.Close()
        return ($text | ConvertFrom-Json)
    } catch [System.Net.WebException] {
        $errResp = $_.Exception.Response
        if ($errResp) {
            $reader = New-Object System.IO.StreamReader($errResp.GetResponseStream())
            $errBody = $reader.ReadToEnd()
            $reader.Close()
            return @{ error = "HTTP $([int]$errResp.StatusCode): $errBody" }
        }
        return @{ error = $_.Exception.Message }
    } catch {
        return @{ error = $_.Exception.Message }
    }
}

# ─── System info ──────────────────────────────────────────────────
function Get-SystemInfo {
    $hostname = [System.Net.Dns]::GetHostName()
    $fqdn = try { [System.Net.Dns]::GetHostEntry("").HostName } catch { $hostname }
    $domain = try { (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).Domain } catch { "" }
    $os = "$([System.Environment]::OSVersion.Platform) $([System.Environment]::OSVersion.Version)"
    $cpu = try { (Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1).NumberOfLogicalProcessors } catch { $env:NUMBER_OF_PROCESSORS }
    $ram = try { [math]::Round((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).TotalPhysicalMemory / 1MB) } catch { 0 }
    $uptime = try { [math]::Round(((Get-Date) - (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).LastBootUpTime).TotalSeconds) } catch { 0 }
    $user = $env:USERNAME
    $localIps = @()
    try {
        $localIps = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notmatch "^127\." -and $_.IPAddress -notmatch "^169\.254\." } |
            Select-Object -ExpandProperty IPAddress)
    } catch {
        # Fallback: parse ipconfig
        try {
            $ipconfig = ipconfig 2>$null
            $localIps = @($ipconfig | Select-String "IPv4.*:\s*(\d+\.\d+\.\d+\.\d+)" -AllMatches |
                ForEach-Object { $_.Matches } | ForEach-Object { $_.Groups[1].Value } |
                Where-Object { $_ -notmatch "^127\." -and $_ -notmatch "^169\.254\." })
        } catch {}
    }
    $macs = @()
    try {
        $macs = @(Get-NetAdapter -ErrorAction SilentlyContinue |
            Where-Object { $_.Status -eq "Up" } |
            Select-Object -ExpandProperty MacAddress)
    } catch {
        # Fallback: getmac
        try {
            $macs = @(getmac /FO CSV /NH 2>$null | ConvertFrom-Csv -Header "MAC","Transport","Name" |
                Where-Object { $_.MAC -ne "N/A" -and $_.MAC -ne "" } |
                Select-Object -ExpandProperty MAC)
        } catch {}
    }

    return @{
        token = $Token
        hostname = $hostname
        fqdn = $fqdn
        domain = $domain
        os = "Windows $([System.Environment]::OSVersion.Version)"
        version = $VERSION
        capabilities = @("iis_discovery","config_audit","windows_hardening","port_scan","tls_check","software_inventory","full_assessment","test_connection")
        local_ips = $localIps
        mac_addresses = $macs
        cpu_count = [int]$cpu
        ram_mb = [int]$ram
        uptime_sec = [int]$uptime
        current_user_name = $user
        metadata = @{
            powershell = $PSVersionTable.PSVersion.ToString()
            clr = [System.Environment]::Version.ToString()
        }
    }
}

# ─── IIS Discovery ────────────────────────────────────────────────
function Invoke-IISDiscovery {
    $sites = @()
    try {
        Import-Module IISAdministration -ErrorAction SilentlyContinue
        $sites = @(Get-IISSite -ErrorAction SilentlyContinue | Select-Object Name, State, @{N="Bindings";E={$_.Bindings | ForEach-Object { "$($_.Protocol)/$($_.BindingInformation)" }}})
    } catch {
        try {
            Import-Module WebAdministration -ErrorAction SilentlyContinue
            $sites = @(Get-Website -ErrorAction SilentlyContinue | Select-Object Name, State, PhysicalPath)
        } catch {}
    }
    return @{ sites = $sites; count = $sites.Count }
}

# ─── Config audit ─────────────────────────────────────────────────
function Invoke-ConfigAudit {
    param([string]$Path = "C:\inetpub\wwwroot\web.config")
    $findings = @()
    if (-not (Test-Path $Path)) {
        return @{ findings = @(@{ vuln_type="AGENT_FILE_NOT_FOUND"; severity="INFO"; title="web.config no encontrado"; description="$Path no existe"; mri_score=5 }) }
    }
    $content = Get-Content $Path -Raw -ErrorAction SilentlyContinue
    $patterns = @(
        @{ pattern='compilation debug="true"';        vuln_type="ASPNET_DEBUG_ENABLED";         severity="HIGH";   title='debug=true en produccion';       mri_score=70 },
        @{ pattern='customErrors mode="Off"';         vuln_type="ASPNET_CUSTOM_ERRORS_OFF";     severity="HIGH";   title='customErrors deshabilitado';     mri_score=70 },
        @{ pattern='viewStateEncryptionMode="Auto"';  vuln_type="VIEWSTATE_AUTO_MODE";          severity="MEDIUM"; title='ViewState cifrado Auto';         mri_score=45 },
        @{ pattern='removeServerHeader="false"';      vuln_type="HEADER_SERVER_NOT_REMOVED";    severity="MEDIUM"; title='Server header no removido';      mri_score=40 }
    )
    foreach ($p in $patterns) {
        if ($content -match [regex]::Escape($p.pattern)) {
            $findings += @{
                vuln_type = $p.vuln_type; severity = $p.severity; title = $p.title
                description = "Patron detectado en ${Path}: $($p.pattern)"
                mri_score = $p.mri_score; platform = "IIS"; location = $Path
                remediation = "Corregir en web.config"; compliance_tags = @("NIST_CSF")
                evidence = @{ source = "motrix-agent-ps"; pattern = $p.pattern }
            }
        }
    }
    return @{ findings = $findings; path = $Path; finding_count = $findings.Count }
}

# ─── Windows Hardening (15 checks) ───────────────────────────────
function Invoke-WindowsHardening {
    $f = @()

    # 1-4. TLS/SSL protocols
    foreach ($info in @(
        @{proto="TLS 1.0"; sev="HIGH"; mri=70},
        @{proto="TLS 1.1"; sev="HIGH"; mri=65},
        @{proto="SSL 3.0"; sev="CRITICAL"; mri=90},
        @{proto="SSL 2.0"; sev="CRITICAL"; mri=95}
    )) {
        $regPath = "HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\SCHANNEL\Protocols\$($info.proto)\Server"
        $val = try { (Get-ItemProperty -Path $regPath -Name Enabled -ErrorAction SilentlyContinue).Enabled } catch { $null }
        if ($null -eq $val -or $val -eq 1) {
            $f += @{ vuln_type="SCHANNEL_$($info.proto -replace '[ .]','_')_ENABLED"; severity=$info.sev; title="$($info.proto) habilitado en SCHANNEL"; description="Protocolo $($info.proto) activo — vulnerable a POODLE/BEAST/DROWN"; mri_score=$info.mri; platform="WINDOWS"; remediation="Deshabilitar en registro SCHANNEL"; compliance_tags=@("NIST_CSF","PCI_DSS"); evidence=@{source="motrix-agent-ps"} }
        }
    }

    # 5. SMBv1
    $smb1 = try { (Get-WindowsOptionalFeature -Online -FeatureName SMB1Protocol -ErrorAction SilentlyContinue).State } catch { "" }
    if ($smb1 -eq "Enabled") {
        $f += @{ vuln_type="SMB_V1_ENABLED"; severity="CRITICAL"; title="SMBv1 habilitado (EternalBlue)"; description="SMBv1 vulnerable a MS17-010/WannaCry"; mri_score=95; platform="WINDOWS"; remediation="Disable-WindowsOptionalFeature -Online -FeatureName SMB1Protocol"; compliance_tags=@("NIST_CSF","CIS_WINDOWS"); evidence=@{source="motrix-agent-ps"} }
    }

    # 6. WDigest
    $wd = try { (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\SecurityProviders\Wdigest" -Name UseLogonCredential -ErrorAction SilentlyContinue).UseLogonCredential } catch { $null }
    if ($wd -eq 1) {
        $f += @{ vuln_type="WDIGEST_CLEARTEXT_CREDS"; severity="HIGH"; title="WDigest almacena creds en claro"; description="Mimikatz puede extraer passwords de LSASS"; mri_score=75; platform="WINDOWS"; remediation="UseLogonCredential=0"; compliance_tags=@("NIST_CSF"); evidence=@{source="motrix-agent-ps"} }
    }

    # 7. LLMNR
    $llmnr = try { (Get-ItemProperty "HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient" -Name EnableMulticast -ErrorAction SilentlyContinue).EnableMulticast } catch { $null }
    if ($null -eq $llmnr -or $llmnr -ne 0) {
        $f += @{ vuln_type="LLMNR_ENABLED"; severity="MEDIUM"; title="LLMNR habilitado (Responder/relay)"; description="Permite captura de hashes NTLMv2"; mri_score=55; platform="WINDOWS"; remediation="GPO: EnableMulticast=0"; compliance_tags=@("MITRE_ATT&CK"); evidence=@{source="motrix-agent-ps"} }
    }

    # 8. NTLMv1
    $ntlm = try { (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa" -Name LmCompatibilityLevel -ErrorAction SilentlyContinue).LmCompatibilityLevel } catch { $null }
    if ($null -ne $ntlm -and $ntlm -lt 5) {
        $f += @{ vuln_type="NTLMV1_ALLOWED"; severity="HIGH"; title="LmCompatibilityLevel=$ntlm permite NTLMv1"; description="Crackeable offline con hashcat"; mri_score=70; platform="WINDOWS"; remediation="LmCompatibilityLevel=5"; compliance_tags=@("NIST_CSF","CIS_WINDOWS"); evidence=@{source="motrix-agent-ps"} }
    }

    # 9. UAC
    $uac = try { (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" -Name EnableLUA -ErrorAction SilentlyContinue).EnableLUA } catch { $null }
    if ($uac -eq 0) {
        $f += @{ vuln_type="UAC_DISABLED"; severity="HIGH"; title="UAC deshabilitado"; description="Procesos pueden elevar sin prompt"; mri_score=70; platform="WINDOWS"; remediation="EnableLUA=1"; compliance_tags=@("CIS_WINDOWS"); evidence=@{source="motrix-agent-ps"} }
    }

    # 10. Defender real-time
    $defender = try { (Get-MpComputerStatus -ErrorAction SilentlyContinue).RealTimeProtectionEnabled } catch { $null }
    if ($defender -eq $false) {
        $f += @{ vuln_type="DEFENDER_REALTIME_OFF"; severity="HIGH"; title="Defender real-time apagado"; description="Sin antimalware activo"; mri_score=70; platform="WINDOWS"; remediation="Set-MpPreference -DisableRealtimeMonitoring `$false"; compliance_tags=@("NIST_CSF"); evidence=@{source="motrix-agent-ps"} }
    }

    # 11. Firewall
    $fwOff = try { @(Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq "False" } | Select-Object -ExpandProperty Name) } catch { @() }
    if ($fwOff.Count -gt 0) {
        $f += @{ vuln_type="FIREWALL_PROFILE_DISABLED"; severity="MEDIUM"; title="Firewall apagado: $($fwOff -join ',')"; description="Perfiles con firewall deshabilitado"; mri_score=55; platform="WINDOWS"; remediation="Set-NetFirewallProfile -Enabled True"; compliance_tags=@("CIS_WINDOWS"); evidence=@{source="motrix-agent-ps"; profiles=$fwOff} }
    }

    # 12. RDP sin NLA
    $rdpNla = try { (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp" -Name UserAuthentication -ErrorAction SilentlyContinue).UserAuthentication } catch { $null }
    $rdpOn = try { (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server" -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections } catch { 1 }
    if ($rdpOn -eq 0 -and $rdpNla -ne 1) {
        $f += @{ vuln_type="RDP_WITHOUT_NLA"; severity="HIGH"; title="RDP sin NLA"; description="Vulnerable a BlueKeep + brute force"; mri_score=75; platform="WINDOWS"; remediation="UserAuthentication=1"; compliance_tags=@("NIST_CSF"); evidence=@{source="motrix-agent-ps"} }
    }

    # 13. LSA RunAsPPL
    $lsa = try { (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa" -Name RunAsPPL -ErrorAction SilentlyContinue).RunAsPPL } catch { $null }
    if ($lsa -ne 1) {
        $f += @{ vuln_type="LSA_NOT_PROTECTED"; severity="HIGH"; title="LSASS sin RunAsPPL"; description="Mimikatz puede leer memoria de LSASS"; mri_score=65; platform="WINDOWS"; remediation="RunAsPPL=1 + reboot"; compliance_tags=@("NIST_CSF"); evidence=@{source="motrix-agent-ps"} }
    }

    # 14. Guest account
    $guest = try { (Get-LocalUser -Name Guest -ErrorAction SilentlyContinue).Enabled } catch { $null }
    if ($guest -eq $true) {
        $f += @{ vuln_type="GUEST_ACCOUNT_ENABLED"; severity="MEDIUM"; title="Cuenta Guest habilitada"; description="Acceso anonimo posible"; mri_score=45; platform="WINDOWS"; remediation="Disable-LocalUser -Name Guest"; compliance_tags=@("CIS_WINDOWS"); evidence=@{source="motrix-agent-ps"} }
    }

    # 15. PowerShell v2
    $psv2 = try { (Get-WindowsOptionalFeature -Online -FeatureName MicrosoftWindowsPowerShellV2 -ErrorAction SilentlyContinue).State } catch { "" }
    if ($psv2 -eq "Enabled") {
        $f += @{ vuln_type="POWERSHELL_V2_ENABLED"; severity="MEDIUM"; title="PowerShell 2.0 habilitado"; description="Bypass de AMSI y Script Block Logging"; mri_score=50; platform="WINDOWS"; remediation="Disable-WindowsOptionalFeature -Online -FeatureName MicrosoftWindowsPowerShellV2Root"; compliance_tags=@("MITRE_ATT&CK"); evidence=@{source="motrix-agent-ps"} }
    }

    return @{ findings = $f; finding_count = $f.Count; checks_run = 15 }
}

# ─── Port scan ────────────────────────────────────────────────────
function Invoke-PortScan {
    param([hashtable]$Payload)
    $target = $Payload.target
    if (-not $target) { return @{ error = "target required"; ports = @() } }

    $profile = if ($Payload.profile) { $Payload.profile } else { "common" }
    $timeout = if ($Payload.timeout_ms) { [int]$Payload.timeout_ms } else { 2000 }
    $concurrency = if ($Payload.concurrency) { [int]$Payload.concurrency } else { 50 }

    $top20 = @(21,22,23,25,53,80,110,135,139,143,443,445,993,995,1433,3306,3389,5900,8080,9200)
    $top100 = $top20 + @(81,88,389,465,587,636,1521,1723,2049,2375,3000,4443,5000,5432,5601,5672,5984,5985,6379,7001,8000,8008,8081,8443,8888,9000,9092,9300,9666,11211,15672,27017,50000)

    $ports = switch ($profile) {
        "quick"   { $top20 }
        "common"  { $top100 | Sort-Object -Unique }
        "full"    { (1..1024) + $top100 | Sort-Object -Unique }
        "intense" { (1..10000) | Sort-Object -Unique }
        default   { $top100 | Sort-Object -Unique }
    }

    if ($Payload.ports -and $Payload.ports.Count -gt 0) { $ports = $Payload.ports }

    try { $ip = [System.Net.Dns]::GetHostAddresses($target)[0].IPAddressToString } catch { $ip = $target }

    $start = Get-Date
    $openPorts = [System.Collections.Concurrent.ConcurrentBag[object]]::new()

    $scriptBlock = {
        param($ip, $port, $timeout)
        try {
            $client = New-Object System.Net.Sockets.TcpClient
            $result = $client.BeginConnect($ip, $port, $null, $null)
            $success = $result.AsyncWaitHandle.WaitOne($timeout, $false)
            if ($success -and $client.Connected) {
                $banner = ""
                try {
                    $stream = $client.GetStream()
                    $stream.ReadTimeout = 800
                    $buf = New-Object byte[] 512
                    $read = $stream.Read($buf, 0, 512)
                    if ($read -gt 0) { $banner = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read) }
                } catch {}
                $client.Close()
                return @{ port=$port; open=$true; banner=$banner }
            }
            $client.Close()
            return @{ port=$port; open=$false }
        } catch {
            return @{ port=$port; open=$false }
        }
    }

    $svcGuess = @{21="ftp";22="ssh";23="telnet";25="smtp";53="dns";80="http";110="pop3";135="msrpc";139="netbios-ssn";143="imap";443="https";445="smb";993="imaps";995="pop3s";1433="mssql";1521="oracle";3306="mysql";3389="rdp";5432="postgres";5900="vnc";6379="redis";8080="http-proxy";9200="elasticsearch";27017="mongodb"}

    # Run in parallel using runspaces
    $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $concurrency)
    $pool.Open()
    $jobs = @()

    foreach ($p in $ports) {
        $ps = [System.Management.Automation.PowerShell]::Create()
        $ps.RunspacePool = $pool
        $ps.AddScript($scriptBlock).AddArgument($ip).AddArgument($p).AddArgument($timeout) | Out-Null
        $jobs += @{ PS=$ps; Handle=$ps.BeginInvoke() }
    }

    foreach ($j in $jobs) {
        try {
            $r = $j.PS.EndInvoke($j.Handle)
            if ($r -and $r.open) { $openPorts.Add($r) }
        } catch {} finally { $j.PS.Dispose() }
    }
    $pool.Close()

    $elapsed = [math]::Round(((Get-Date) - $start).TotalSeconds, 2)
    $results = @()
    foreach ($op in ($openPorts | Sort-Object { $_.port })) {
        $entry = @{
            port = $op.port; protocol = "tcp"; state = "open"
            service = if ($svcGuess[[int]$op.port]) { $svcGuess[[int]$op.port] } else { "unknown" }
            banner = if ($op.banner) { $op.banner.Substring(0, [Math]::Min(400, $op.banner.Length)) } else { $null }
            matched_cves = @()
        }
        # Banner parse
        if ($op.banner -match "OpenSSH_([0-9p.]+)") { $entry.product = "openssh"; $entry.version = $Matches[1] }
        elseif ($op.banner -match "nginx/([0-9.]+)") { $entry.product = "nginx"; $entry.version = $Matches[1] }
        elseif ($op.banner -match "Apache/([0-9.]+)") { $entry.product = "apache"; $entry.version = $Matches[1] }
        elseif ($op.banner -match "Microsoft-IIS/([0-9.]+)") { $entry.product = "iis"; $entry.version = $Matches[1] }
        $results += $entry
    }

    return @{
        target = $target; resolved_ip = $ip; profile = $profile
        ports_scanned = $ports.Count; open_count = $results.Count
        elapsed_sec = $elapsed; ports = $results
    }
}

function ConvertTo-Findings {
    param([hashtable]$ScanResult)
    $dangerous = @{
        telnet=@("CRITICAL",92,"Credenciales en texto claro");
        ftp=@("HIGH",72,"FTP sin TLS");
        smb=@("HIGH",85,"SMB expuesto (EternalBlue)");
        rdp=@("HIGH",80,"RDP expuesto (BlueKeep)");
        vnc=@("CRITICAL",90,"Acceso escritorio sin auth");
        redis=@("CRITICAL",92,"Redis sin auth = RCE");
        mongodb=@("HIGH",82,"MongoDB sin auth");
        elasticsearch=@("HIGH",82,"Elasticsearch sin auth")
    }
    $findings = @()
    foreach ($p in $ScanResult.ports) {
        $svc = $p.service
        if ($dangerous[$svc]) {
            $d = $dangerous[$svc]
            $findings += @{ vuln_type="EXPOSED_SERVICE_$($svc.ToUpper())"; severity=$d[0]; title="$($svc.ToUpper()) en puerto $($p.port)"; description="$($d[2]). Puerto $($p.port)/tcp abierto."; mri_score=$d[1]; platform="NETWORK"; location="tcp/$($p.port)"; remediation="Cerrar $($p.port)/tcp a internet"; compliance_tags=@("NIST_CSF","PCI_DSS"); evidence=@{source="motrix-agent-ps";port=$p.port} }
        }
    }
    return $findings
}

# ─── Software inventory ───────────────────────────────────────────
function Get-SoftwareInventory {
    $software = @()

    # Windows installed programs
    try {
        $regPaths = @(
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
            "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
        )
        foreach ($path in $regPaths) {
            Get-ItemProperty $path -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName -and $_.DisplayVersion } |
                ForEach-Object {
                    $software += @{
                        name = $_.DisplayName
                        version = $_.DisplayVersion
                        source = "windows-registry"
                        publisher = $_.Publisher
                    }
                }
        }
    } catch {}

    # IIS version
    try {
        $iisVer = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\InetStp" -ErrorAction SilentlyContinue).VersionString
        if ($iisVer) {
            $software += @{ name = "IIS"; version = $iisVer; source = "registry" }
        }
    } catch {}

    # .NET versions
    try {
        $dotnet = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full" -ErrorAction SilentlyContinue).Release
        if ($dotnet) {
            $ver = switch {
                ($dotnet -ge 528040) { "4.8" }
                ($dotnet -ge 461808) { "4.7.2" }
                ($dotnet -ge 460798) { "4.7" }
                ($dotnet -ge 394802) { "4.6.2" }
                default { "4.x" }
            }
            $software += @{ name = ".NET Framework"; version = $ver; source = "registry" }
        }
    } catch {}

    # OpenSSH version
    try {
        $ssh = ssh -V 2>&1
        if ($ssh -match "OpenSSH.*?(\d+\.\d+)") {
            $software += @{ name = "openssh"; version = $Matches[1]; source = "cli" }
        }
    } catch {}

    # Apache if detected
    try {
        $apache = httpd -v 2>&1
        if ($apache -match "Apache/(\d+\.\d+\.\d+)") {
            $software += @{ name = "apache"; version = $Matches[1]; source = "cli" }
        }
    } catch {}

    # nginx if detected
    try {
        $nginx = nginx -v 2>&1
        if ($nginx -match "nginx/(\d+\.\d+\.\d+)") {
            $software += @{ name = "nginx"; version = $Matches[1]; source = "cli" }
        }
    } catch {}

    # PHP if detected
    try {
        $php = php -v 2>&1
        if ($php -match "PHP (\d+\.\d+\.\d+)") {
            $software += @{ name = "php"; version = $Matches[1]; source = "cli" }
        }
    } catch {}

    # MySQL/MariaDB if detected
    try {
        $mysql = mysql --version 2>&1
        if ($mysql -match "(\d+\.\d+\.\d+)") {
            $dbName = if ($mysql -match "MariaDB") { "mariadb" } else { "mysql" }
            $software += @{ name = $dbName; version = $Matches[1]; source = "cli" }
        }
    } catch {}

    # Node.js if detected
    try {
        $node = node --version 2>&1
        if ($node -match "v(\d+\.\d+\.\d+)") {
            $software += @{ name = "nodejs"; version = $Matches[1]; source = "cli" }
        }
    } catch {}

    return $software
}

# ─── Command dispatch ─────────────────────────────────────────────
function Invoke-Command-Dispatch {
    param([hashtable]$Cmd)
    $name = $Cmd.command
    $payload = if ($Cmd.payload) { $Cmd.payload } else { @{} }

    switch ($name) {
        "discover_iis" {
            return @{ status="DONE"; result=(Invoke-IISDiscovery) }
        }
        "scan_iis" {
            $cfg = Invoke-ConfigAudit -Path $(if($payload.config_path){$payload.config_path}else{"C:\inetpub\wwwroot\web.config"})
            $hard = Invoke-WindowsHardening
            $allFindings = @($cfg.findings) + @($hard.findings)
            return @{ status="DONE"; result=@{finding_count=$allFindings.Count}; findings=$allFindings; asset_id=$payload.asset_id }
        }
        "windows_hardening" {
            $hard = Invoke-WindowsHardening
            return @{ status="DONE"; result=@{finding_count=$hard.finding_count; checks_run=$hard.checks_run}; findings=$hard.findings; asset_id=$payload.asset_id }
        }
        "audit_config" {
            $cfg = Invoke-ConfigAudit -Path $(if($payload.path){$payload.path}else{"C:\inetpub\wwwroot\web.config"})
            return @{ status="DONE"; result=$cfg; findings=$cfg.findings; asset_id=$payload.asset_id }
        }
        "port_scan" {
            $scan = Invoke-PortScan -Payload $payload
            $findings = ConvertTo-Findings -ScanResult $scan
            return @{ status="DONE"; result=@{target=$scan.target; resolved_ip=$scan.resolved_ip; profile=$scan.profile; ports_scanned=$scan.ports_scanned; open_count=$scan.open_count; elapsed_sec=$scan.elapsed_sec; open_ports=$scan.ports; finding_count=$findings.Count}; findings=$findings; asset_id=$payload.asset_id }
        }
        "software_inventory" {
            $inventory = Get-SoftwareInventory
            return @{ status="DONE"; result=@{software=$inventory; count=$inventory.Count}; asset_id=$payload.asset_id }
        }
        "full_assessment" {
            # Full assessment: hardening + port scan + config + software inventory
            $hard = Invoke-WindowsHardening
            $cfg = Invoke-ConfigAudit -Path $(if($payload.config_path){$payload.config_path}else{"C:\inetpub\wwwroot\web.config"})
            $inventory = Get-SoftwareInventory
            $allFindings = @($hard.findings) + @($cfg.findings)
            $scan = $null
            if ($payload.target -or $payload.port_scan) {
                $scan = Invoke-PortScan -Payload $payload
            }
            $portFindings = if ($scan) { ConvertTo-Findings -ScanResult $scan } else { @() }
            $allFindings = $allFindings + $portFindings
            return @{
                status="DONE"
                result=@{
                    finding_count=$allFindings.Count
                    hardening_checks=$hard.checks_run
                    config_path=$cfg.path
                    software_count=$inventory.Count
                    port_scan=$(if($scan){@{open_count=$scan.open_count; ports_scanned=$scan.ports_scanned}}else{$null})
                }
                findings=$allFindings
                software_inventory=$inventory
                port_scan_results=$(if($scan){$scan.ports}else{@()})
                asset_id=$payload.asset_id
            }
        }
        "test_connection" {
            $msg = if ($payload.message) { $payload.message } else { "Conexion verificada desde Motrix+ Console" }
            Write-Host "[motrix-agent] TEST: $msg" -ForegroundColor Magenta
            Show-TrayNotification -Title "Motrix+ Agent" -Message $msg -Type "Info"
            return @{ status="DONE"; result=@{ message=$msg; hostname=[System.Net.Dns]::GetHostName(); timestamp=(Get-Date -Format "yyyy-MM-dd HH:mm:ss") } }
        }
        "exit" {
            Write-Host "[motrix-agent] Exit command received"
            exit 0
        }
        default {
            return @{ status="FAILED"; result=@{error="unknown command: $name"} }
        }
    }
}

# ─── Tray icon (Windows notification area) ────────────────────────
function Show-TrayNotification {
    param([string]$Title, [string]$Message, [string]$Type = "Info")
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
        $icon = New-Object System.Windows.Forms.NotifyIcon
        $icon.Icon = [System.Drawing.SystemIcons]::Shield
        $icon.BalloonTipTitle = $Title
        $icon.BalloonTipText = $Message
        $icon.BalloonTipIcon = $Type
        $icon.Visible = $true
        $icon.ShowBalloonTip(8000)
        Start-Sleep -Seconds 9
        $icon.Dispose()
    } catch {}
}

# ─── Main loop ────────────────────────────────────────────────────
Write-Host "[motrix-agent] Starting v$VERSION (PowerShell)" -ForegroundColor Cyan
Write-Host "[motrix-agent] URL: $Gateway"
Write-Host "[motrix-agent] Host: $([System.Net.Dns]::GetHostName())"

while ($true) {
    try {
        $sysInfo = Get-SystemInfo
        $resp = Post-Json -Path "/api/agent/heartbeat" -Body $sysInfo

        if ($resp.error) {
            Write-Host "[motrix-agent] Heartbeat error: $($resp.error)" -ForegroundColor Red
        } else {
            $cmds = $resp.commands
            $ts = Get-Date -Format "HH:mm:ss"
            $cmdCount = if ($cmds) { $cmds.Count } else { 0 }
            Write-Host "[motrix-agent] $ts heartbeat OK - $cmdCount command(s) pending"

            if ($cmds -and $cmds.Count -gt 0) {
                foreach ($cmd in $cmds) {
                    Write-Host "[motrix-agent] Executing: $($cmd.command)" -ForegroundColor Yellow
                    $out = Invoke-Command-Dispatch -Cmd $cmd
                    Post-Json -Path "/api/agent/results" -Body @{
                        token = $Token
                        command_id = $cmd.id
                        status = $out.status
                        result = $out.result
                        findings = $out.findings
                        asset_id = $out.asset_id
                    } | Out-Null
                    Write-Host "[motrix-agent] $($cmd.command) -> $($out.status)" -ForegroundColor Green
                }
            }
        }
    } catch {
        Write-Host "[motrix-agent] Error: $_" -ForegroundColor Red
    }

    Start-Sleep -Seconds $HeartbeatSec
}
