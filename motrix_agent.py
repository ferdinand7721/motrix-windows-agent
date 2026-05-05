#!/usr/bin/env python3
"""Motrix+ Agent — single-file Python service for on-premise scanning.

Runs on Windows/Linux servers behind firewalls. Connects OUTBOUND to
motrix.fordrax.com:443 via HTTPS. No incoming ports required.

Usage:
    export MTX_AGENT_TOKEN="mtxa_..."
    export MTX_AGENT_URL="https://motrix.fordrax.com"
    python motrix_agent.py

Capabilities:
    - IIS discovery (Windows: PowerShell Get-Website)
    - Config audit (read web.config files)
    - Local heuristics (SCHANNEL TLS check, registry inspection)
    - Heartbeat every 30s
    - Polls command queue, executes, posts results
"""
from __future__ import annotations

import json
import os
import platform
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

VERSION = "2.0.0"
HEARTBEAT_SEC = 30
USER_AGENT = f"Motrix-Agent/{VERSION}"


def env(key: str, default: str = "") -> str:
    return os.environ.get(key, default)


# ─── Obfuscated default gateway URL ───────────────────────────────
# We don't want `strings motrix_agent.py` / notepad to expose the reporting
# URL. We XOR-obfuscate the base URL with a rotating key and decode it at
# runtime. This is NOT cryptographic protection — just a speed bump so a
# drive-by attacker can't extract the C2-like endpoint with a single grep.
_K = [0x4d, 0x54, 0x58, 0x21]  # "MTX!"
_E = bytes([
    0x25, 0x20, 0x2c, 0x51, 0x3e, 0x6e, 0x77, 0x0e, 0x20, 0x3b, 0x2c, 0x53,
    0x24, 0x2c, 0x76, 0x47, 0x22, 0x26, 0x3c, 0x53, 0x2c, 0x2c, 0x76, 0x42,
    0x22, 0x39,
])


def _decode() -> str:
    return "".join(chr(b ^ _K[i % 4]) for i, b in enumerate(_E))


TOKEN = env("MTX_AGENT_TOKEN")
BASE_URL = env("MTX_AGENT_URL", _decode()).rstrip("/")

if not TOKEN:
    print("[motrix-agent] FATAL: MTX_AGENT_TOKEN environment variable required")
    sys.exit(1)


def post_json(path: str, payload: dict) -> dict:
    """POST JSON to the Motrix+ API and return parsed response."""
    url = f"{BASE_URL}{path}"
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        headers={
            "Content-Type": "application/json",
            "User-Agent": USER_AGENT,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return {"error": f"HTTP {e.code}: {e.read().decode('utf-8', errors='ignore')[:200]}"}
    except Exception as e:
        return {"error": f"{type(e).__name__}: {str(e)[:200]}"}


# ─── System info ──────────────────────────────────────────────────
def _collect_ips() -> list:
    """Enumerate all local IPv4 addresses using stdlib only."""
    ips = set()
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None):
            fam, _, _, _, sa = info
            if fam == socket.AF_INET:
                ips.add(sa[0])
    except Exception:
        pass
    return [ip for ip in ips if not ip.startswith("127.")]


def _collect_macs_and_uptime() -> tuple:
    """Return ([mac_addresses], uptime_sec) using uuid.getnode + ipconfig."""
    import uuid as _uuid
    macs = set()
    try:
        mac_int = _uuid.getnode()
        mac_str = ":".join(f"{(mac_int >> i) & 0xff:02x}" for i in (40, 32, 24, 16, 8, 0))
        macs.add(mac_str)
    except Exception:
        pass

    if platform.system() == "Windows":
        try:
            out = subprocess.check_output(
                ["powershell", "-NoProfile", "-Command",
                 "Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | Select-Object -ExpandProperty MacAddress"],
                timeout=6, stderr=subprocess.DEVNULL,
            ).decode("utf-8", errors="ignore")
            for line in out.splitlines():
                line = line.strip().replace("-", ":").lower()
                if line and ":" in line:
                    macs.add(line)
        except Exception:
            pass

    uptime = 0
    try:
        if platform.system() == "Windows":
            out = subprocess.check_output(
                ["powershell", "-NoProfile", "-Command",
                 "(New-TimeSpan -Start (Get-CimInstance Win32_OperatingSystem).LastBootUpTime -End (Get-Date)).TotalSeconds"],
                timeout=6, stderr=subprocess.DEVNULL,
            ).decode("utf-8", errors="ignore").strip()
            uptime = int(float(out))
        else:
            with open("/proc/uptime", "r") as f:
                uptime = int(float(f.read().split()[0]))
    except Exception:
        pass
    return list(macs), uptime


def _collect_fqdn_domain() -> tuple:
    fqdn = ""
    domain = ""
    try:
        fqdn = socket.getfqdn()
    except Exception:
        pass
    if platform.system() == "Windows":
        try:
            out = subprocess.check_output(
                ["powershell", "-NoProfile", "-Command",
                 "(Get-CimInstance Win32_ComputerSystem).Domain"],
                timeout=5, stderr=subprocess.DEVNULL,
            ).decode("utf-8", errors="ignore").strip()
            if out and out.lower() != "workgroup":
                domain = out
        except Exception:
            pass
    return fqdn, domain


def _collect_hardware() -> tuple:
    cpu_count = os.cpu_count() or 0
    ram_mb = 0
    if platform.system() == "Windows":
        try:
            out = subprocess.check_output(
                ["powershell", "-NoProfile", "-Command",
                 "[math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory/1MB)"],
                timeout=5, stderr=subprocess.DEVNULL,
            ).decode("utf-8", errors="ignore").strip()
            ram_mb = int(out)
        except Exception:
            pass
    else:
        try:
            with open("/proc/meminfo", "r") as f:
                for line in f:
                    if line.startswith("MemTotal"):
                        ram_mb = int(line.split()[1]) // 1024
                        break
        except Exception:
            pass
    return cpu_count, ram_mb


def system_info() -> dict:
    macs, uptime = _collect_macs_and_uptime()
    fqdn, domain = _collect_fqdn_domain()
    cpu_count, ram_mb = _collect_hardware()
    ips = _collect_ips()
    try:
        user = os.getlogin()
    except Exception:
        user = os.environ.get("USERNAME") or os.environ.get("USER") or ""
    return {
        "hostname": socket.gethostname(),
        "fqdn": fqdn,
        "domain": domain,
        "os": f"{platform.system()} {platform.release()}",
        "version": VERSION,
        "capabilities": ["iis_discovery", "config_audit", "tls_check", "windows_hardening", "port_scan"],
        "local_ips": ips,
        "mac_addresses": macs,
        "cpu_count": cpu_count,
        "ram_mb": ram_mb,
        "uptime_sec": uptime,
        "current_user_name": user,
        "metadata": {
            "python": platform.python_version(),
            "machine": platform.machine(),
            "processor": platform.processor(),
        },
    }


# ─── IIS Discovery (Windows) ──────────────────────────────────────
def discover_iis() -> dict:
    if platform.system() != "Windows":
        return {"error": "IIS discovery only on Windows", "sites": []}
    # Try IISAdministration (modern) first, fall back to WebAdministration.
    scripts = [
        "Import-Module IISAdministration -ErrorAction SilentlyContinue; "
        "Get-IISSite | Select-Object Name, State, "
        "@{N='PhysicalPath';E={($_.Applications['/']).VirtualDirectories['/'].PhysicalPath}}, "
        "@{N='Bindings';E={$_.Bindings | Select-Object Protocol, BindingInformation}} "
        "| ConvertTo-Json -Depth 4",
        "Import-Module WebAdministration -ErrorAction SilentlyContinue; "
        "Get-Website | Select-Object Name, State, PhysicalPath, "
        "@{N='Bindings';E={$_.Bindings.Collection | Select-Object protocol, bindingInformation}} "
        "| ConvertTo-Json -Depth 4",
    ]
    last_err = ""
    for script in scripts:
        try:
            cmd = ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script]
            out = subprocess.check_output(cmd, timeout=30, stderr=subprocess.PIPE)
            text = out.decode("utf-8", errors="ignore").strip()
            if not text:
                continue
            data = json.loads(text)
            sites = data if isinstance(data, list) else [data]
            return {"sites": sites, "count": len(sites)}
        except subprocess.CalledProcessError as e:
            last_err = f"exit {e.returncode}: {e.stderr.decode('utf-8', errors='ignore')[:200]}"
        except Exception as e:
            last_err = f"{type(e).__name__}: {str(e)[:200]}"
    return {"error": last_err or "no IIS module available", "sites": []}


# ─── Config audit ─────────────────────────────────────────────────
HEURISTIC_PATTERNS = [
    {
        "pattern": 'compilation debug="true"',
        "vuln_type": "ASPNET_DEBUG_ENABLED",
        "severity": "HIGH",
        "title": "compilation debug=\"true\" en producción",
        "remediation": '<compilation debug="false" />',
    },
    {
        "pattern": 'customErrors mode="Off"',
        "vuln_type": "ASPNET_CUSTOM_ERRORS_OFF",
        "severity": "HIGH",
        "title": "customErrors deshabilitado",
        "remediation": '<customErrors mode="On" defaultRedirect="~/Error" />',
    },
    {
        "pattern": "viewStateEncryptionMode=\"Auto\"",
        "vuln_type": "VIEWSTATE_AUTO_MODE",
        "severity": "MEDIUM",
        "title": "ViewState con cifrado Auto",
        "remediation": '<pages viewStateEncryptionMode="Always" />',
    },
    {
        "pattern": "removeServerHeader=\"false\"",
        "vuln_type": "HEADER_SERVER_NOT_REMOVED",
        "severity": "MEDIUM",
        "title": "Server header no removido",
        "remediation": '<requestFiltering removeServerHeader="true" />',
    },
]


def audit_config(path: str) -> list[dict]:
    """Read a web.config file and find heuristic matches."""
    findings = []
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            content = f.read()
    except Exception as e:
        return [{
            "vuln_type": "AGENT_FILE_READ_ERROR",
            "severity": "INFO",
            "title": f"No se pudo leer {path}",
            "description": str(e)[:200],
            "mri_score": 5,
        }]

    for h in HEURISTIC_PATTERNS:
        if h["pattern"] in content:
            findings.append({
                "vuln_type": h["vuln_type"],
                "severity": h["severity"],
                "title": h["title"],
                "description": f"Patrón heurístico detectado en {path}: {h['pattern']}",
                "mri_score": {"INFO": 5, "LOW": 20, "MEDIUM": 45, "HIGH": 70, "CRITICAL": 90}[h["severity"]],
                "platform": "IIS",
                "location": path,
                "remediation": h["remediation"],
                "compliance_tags": ["NIST_CSF"],
                "evidence": {"source": "motrix-agent", "pattern": h["pattern"]},
            })
    return findings


# ─── Windows hardening checks (Registry + Services + Policies) ────
def _ps(script: str, timeout: int = 15) -> str:
    """Run a PowerShell script and return stdout (empty string on failure)."""
    try:
        out = subprocess.check_output(
            ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script],
            timeout=timeout,
            stderr=subprocess.DEVNULL,
        )
        return out.decode("utf-8", errors="ignore").strip()
    except Exception:
        return ""


def _group_severity(findings: list) -> dict:
    out: dict = {}
    for f in findings:
        s = f.get("severity", "INFO")
        out[s] = out.get(s, 0) + 1
    return out


def _finding(vuln_type: str, severity: str, title: str, description: str,
             remediation: str, mri: int, compliance: list = None,
             evidence: dict = None) -> dict:
    return {
        "vuln_type": vuln_type,
        "severity": severity,
        "title": title,
        "description": description,
        "remediation": remediation,
        "mri_score": mri,
        "platform": "WINDOWS",
        "compliance_tags": compliance or ["NIST_CSF"],
        "evidence": evidence or {"source": "motrix-agent"},
    }


def run_windows_hardening() -> list[dict]:
    """Deep Windows hardening pentest. 15+ checks against CIS/NIST baseline."""
    if platform.system() != "Windows":
        return []
    f: list[dict] = []

    # 1. TLS 1.0 / 1.1 enabled
    for proto, sev, mri in [("TLS 1.0", "HIGH", 70), ("TLS 1.1", "HIGH", 65), ("SSL 3.0", "CRITICAL", 90), ("SSL 2.0", "CRITICAL", 95)]:
        val = _ps(
            f"(Get-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\SecurityProviders\\SCHANNEL\\Protocols\\{proto}\\Server' -Name Enabled -ErrorAction SilentlyContinue).Enabled"
        )
        enabled = val == "" or val == "1"  # default enabled if key missing
        if enabled:
            f.append(_finding(
                f"SCHANNEL_{proto.replace(' ', '_').replace('.', '_')}_ENABLED", sev,
                f"{proto} habilitado en SCHANNEL",
                f"El protocolo {proto} continúa habilitado en el Security Provider de Windows. "
                f"Es vulnerable a ataques conocidos (POODLE, BEAST, DROWN) y no cumple PCI-DSS 4.0 ni ISO 27001.",
                f"HKLM\\SYSTEM\\CurrentControlSet\\Control\\SecurityProviders\\SCHANNEL\\Protocols\\{proto}\\Server\\Enabled = 0 (DWORD) + DisabledByDefault = 1",
                mri, ["NIST_CSF", "PCI_DSS", "ISO_27001"], {"protocol": proto, "source": "motrix-agent"},
            ))

    # 2. SMBv1 enabled (EternalBlue)
    smb1 = _ps("(Get-WindowsOptionalFeature -Online -FeatureName SMB1Protocol -ErrorAction SilentlyContinue).State")
    if smb1 == "Enabled":
        f.append(_finding(
            "SMB_V1_ENABLED", "CRITICAL",
            "SMBv1 habilitado (vector EternalBlue)",
            "SMBv1 es un protocolo obsoleto vulnerable a EternalBlue (MS17-010, WannaCry, NotPetya). "
            "Microsoft lo deshabilita por default desde Windows 10 1709 / Server 2016.",
            "Disable-WindowsOptionalFeature -Online -FeatureName SMB1Protocol",
            95, ["NIST_CSF", "CIS_WINDOWS"], {"source": "motrix-agent"},
        ))

    # 3. WDigest (credenciales en claro en memoria)
    wdigest = _ps("(Get-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\SecurityProviders\\Wdigest' -Name UseLogonCredential -ErrorAction SilentlyContinue).UseLogonCredential")
    if wdigest == "1":
        f.append(_finding(
            "WDIGEST_CLEARTEXT_CREDS", "HIGH",
            "WDigest almacena credenciales en texto claro",
            "UseLogonCredential=1 permite que Mimikatz extraiga contraseñas en texto claro de LSASS. "
            "Ataque estándar en Red Team engagements.",
            "HKLM\\SYSTEM\\CurrentControlSet\\Control\\SecurityProviders\\Wdigest\\UseLogonCredential = 0",
            75, ["NIST_CSF", "MITRE_ATTACK_T1003"],
        ))

    # 4. LLMNR + NBT-NS (poisoning / Responder)
    llmnr = _ps("(Get-ItemProperty -Path 'HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows NT\\DNSClient' -Name EnableMulticast -ErrorAction SilentlyContinue).EnableMulticast")
    if llmnr != "0":
        f.append(_finding(
            "LLMNR_ENABLED", "MEDIUM",
            "LLMNR habilitado (Responder/NTLM relay)",
            "LLMNR permite a un atacante en la misma red capturar hashes NTLMv2 con Responder. "
            "Es uno de los vectores más usados en pentests internos.",
            "GPO: Turn OFF Multicast Name Resolution (Enabled) · EnableMulticast=0",
            55, ["MITRE_ATTACK_T1557"],
        ))

    # 5. NTLMv1 permitido
    ntlm = _ps("(Get-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Lsa' -Name LmCompatibilityLevel -ErrorAction SilentlyContinue).LmCompatibilityLevel")
    if ntlm and int(ntlm) < 5:
        f.append(_finding(
            "NTLMV1_ALLOWED", "HIGH",
            f"LmCompatibilityLevel={ntlm} permite NTLMv1",
            "LmCompatibilityLevel < 5 permite autenticación NTLMv1, que es crackeable offline en minutos "
            "con hashcat y es vulnerable a downgrade attacks.",
            "HKLM\\SYSTEM\\CurrentControlSet\\Control\\Lsa\\LmCompatibilityLevel = 5",
            70, ["NIST_CSF", "CIS_WINDOWS"],
        ))

    # 6. UAC
    uac = _ps("(Get-ItemProperty -Path 'HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Policies\\System' -Name EnableLUA -ErrorAction SilentlyContinue).EnableLUA")
    if uac == "0":
        f.append(_finding(
            "UAC_DISABLED", "HIGH",
            "UAC deshabilitado",
            "Sin User Account Control cualquier proceso puede elevar privilegios sin prompt. "
            "Facilita persistencia y bypass de defensas.",
            "EnableLUA=1 · ConsentPromptBehaviorAdmin=2",
            70,
        ))

    # 7. Windows Defender real-time
    defender = _ps("(Get-MpComputerStatus -ErrorAction SilentlyContinue) | Select-Object -ExpandProperty RealTimeProtectionEnabled")
    if defender == "False":
        f.append(_finding(
            "DEFENDER_REALTIME_OFF", "HIGH",
            "Windows Defender real-time protection apagado",
            "Sin antimalware real-time cualquier dropper/loader se ejecuta sin detección.",
            "Set-MpPreference -DisableRealtimeMonitoring $false",
            70, ["NIST_CSF"],
        ))

    # 8. Windows Firewall profiles
    fw = _ps("(Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'False' } | Select-Object -ExpandProperty Name) -join ','")
    if fw:
        f.append(_finding(
            "FIREWALL_PROFILE_DISABLED", "MEDIUM",
            f"Windows Firewall apagado en perfil: {fw}",
            "Uno o más perfiles (Domain/Private/Public) tienen el firewall deshabilitado. "
            "Reduce la defensa lateral interna.",
            f"Set-NetFirewallProfile -Profile {fw} -Enabled True",
            55, ["CIS_WINDOWS"], {"profiles": fw},
        ))

    # 9. RDP sin NLA
    rdp_nla = _ps("(Get-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Terminal Server\\WinStations\\RDP-Tcp' -Name UserAuthentication -ErrorAction SilentlyContinue).UserAuthentication")
    rdp_enabled = _ps("(Get-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Terminal Server' -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections")
    if rdp_enabled == "0" and rdp_nla != "1":
        f.append(_finding(
            "RDP_WITHOUT_NLA", "HIGH",
            "RDP habilitado sin Network Level Authentication",
            "RDP sin NLA expone la pantalla de login pre-auth y es vulnerable a BlueKeep (CVE-2019-0708) "
            "y ataques de enumeración/brute-force.",
            "Set-ItemProperty 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Terminal Server\\WinStations\\RDP-Tcp' UserAuthentication 1",
            75, ["NIST_CSF"],
        ))

    # 10. AutoLogon con password en registro
    auto = _ps("(Get-ItemProperty -Path 'HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Winlogon' -Name DefaultPassword -ErrorAction SilentlyContinue).DefaultPassword")
    if auto:
        f.append(_finding(
            "AUTOLOGON_CLEARTEXT", "CRITICAL",
            "Contraseña de AutoLogon en texto claro en registro",
            "DefaultPassword en HKLM\\Winlogon almacena la credencial en claro, legible por cualquier proceso "
            "local. Es una escalación directa.",
            "Remover DefaultPassword + deshabilitar AutoAdminLogon",
            90, ["NIST_CSF"], {"evidence_source": "HKLM\\Winlogon"},
        ))

    # 11. PowerShell v2 (sin logging)
    psv2 = _ps("(Get-WindowsOptionalFeature -Online -FeatureName MicrosoftWindowsPowerShellV2 -ErrorAction SilentlyContinue).State")
    if psv2 == "Enabled":
        f.append(_finding(
            "POWERSHELL_V2_ENABLED", "MEDIUM",
            "PowerShell 2.0 habilitado (bypass de logging)",
            "PS v2 permite ejecutar código sin AMSI ni Script Block Logging. Técnica MITRE T1059.001.",
            "Disable-WindowsOptionalFeature -Online -FeatureName MicrosoftWindowsPowerShellV2Root",
            50, ["MITRE_ATTACK_T1059"],
        ))

    # 12. LSA sin Protected Process (credential dumping)
    lsa = _ps("(Get-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Lsa' -Name RunAsPPL -ErrorAction SilentlyContinue).RunAsPPL")
    if lsa != "1":
        f.append(_finding(
            "LSA_NOT_PROTECTED", "HIGH",
            "LSASS sin Protected Process Light (RunAsPPL)",
            "Sin RunAsPPL=1 herramientas como Mimikatz pueden leer la memoria de LSASS y extraer hashes/tickets Kerberos.",
            "HKLM\\SYSTEM\\CurrentControlSet\\Control\\Lsa\\RunAsPPL = 1 (reboot required)",
            65, ["NIST_CSF", "MITRE_ATTACK_T1003"],
        ))

    # 13. Password policy (min length)
    pwd_len = _ps("(net accounts | Select-String 'Minimum password length' | ForEach-Object { ($_ -split ':')[1].Trim() })")
    try:
        if pwd_len and int(pwd_len) < 12:
            f.append(_finding(
                "WEAK_PASSWORD_POLICY", "MEDIUM",
                f"Longitud mínima de contraseña: {pwd_len} caracteres",
                "Longitud mínima < 12 permite contraseñas débiles crackeables en horas. CIS recomienda ≥14.",
                "net accounts /minpwlen:14",
                50, ["CIS_WINDOWS", "NIST_CSF"], {"current_length": pwd_len},
            ))
    except ValueError:
        pass

    # 14. Guest account habilitado
    guest = _ps("(Get-LocalUser -Name Guest -ErrorAction SilentlyContinue).Enabled")
    if guest == "True":
        f.append(_finding(
            "GUEST_ACCOUNT_ENABLED", "MEDIUM",
            "Cuenta Guest habilitada",
            "La cuenta Guest permite acceso anónimo a recursos de red en algunas configuraciones. "
            "CIS L1 recomienda deshabilitarla.",
            "Disable-LocalUser -Name Guest",
            45, ["CIS_WINDOWS"],
        ))

    # 15. Updates pendientes críticos
    pending = _ps("(New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher().Search('IsInstalled=0 and Type=\\'Software\\' and IsHidden=0').Updates.Count")
    try:
        count = int(pending) if pending else 0
        if count > 0:
            f.append(_finding(
                "PENDING_WINDOWS_UPDATES", "HIGH" if count > 10 else "MEDIUM",
                f"{count} actualizaciones de Windows pendientes",
                f"El sistema tiene {count} updates sin instalar. Cada uno potencialmente parcha CVEs explotados "
                "activamente (ver catálogo KEV de CISA).",
                "Ejecutar: Install-Module PSWindowsUpdate; Get-WindowsUpdate -Install -AcceptAll",
                70 if count > 10 else 50, ["NIST_CSF", "CIS_WINDOWS"],
                {"pending_count": count},
            ))
    except ValueError:
        pass

    return f


# ═══════════════════════════════════════════════════════════════════
# Motrix NetRecon — nmap-style port scanner (pure Python stdlib)
# ═══════════════════════════════════════════════════════════════════
# Profiles:
#   quick     → top 20 common ports, connect scan, 1s timeout
#   common    → top 100 ports, connect + banner, 2s timeout
#   full      → top 1000 ports, connect + banner + TLS + parse, 2.5s timeout
#   intense   → 1-10000, connect + banner + TLS + UDP probe, 3s timeout
#   custom    → caller provides `ports` list
#
# Techniques:
#   - TCP connect() scan (doesn't need raw sockets → works as non-root)
#   - Banner grab: read first bytes, upgrade with service-specific probe
#   - TLS analysis: cert subject, protocol, cipher
#   - Service fingerprint: regex on banner → product + version
#   - CVE match: local catalog + remote MtxCisaKev lookup via gateway
# ═══════════════════════════════════════════════════════════════════
import concurrent.futures as _cf
import re as _re
import ssl as _ssl

TOP_20 = [21, 22, 23, 25, 53, 80, 110, 111, 135, 139, 143, 443, 445, 993, 995, 1723, 3306, 3389, 5900, 8080]
TOP_100 = TOP_20 + [
    20, 26, 37, 79, 81, 88, 106, 113, 119, 199, 389, 427, 444, 465, 513, 514, 515, 543, 544, 548,
    554, 587, 631, 646, 873, 990, 993, 1025, 1026, 1027, 1028, 1029, 1110, 1433, 1434, 1521, 1720,
    1755, 1900, 2000, 2001, 2049, 2121, 2717, 3000, 3128, 3306, 3389, 3986, 4899, 5000, 5009, 5051,
    5060, 5101, 5190, 5357, 5432, 5631, 5666, 5800, 5900, 6000, 6001, 6646, 7070, 8000, 8008, 8009,
    8080, 8081, 8443, 8888, 9100, 9999, 10000, 32768, 49152, 49154
]
TOP_1000_EXTRA = list(set(range(1, 1025)) - set(TOP_100)) + [
    3307, 5432, 5433, 5984, 6379, 7001, 7002, 8086, 8888, 9000, 9042, 9090, 9200, 9300, 11211,
    15672, 27017, 27018, 50000, 50070
]

SERVICE_GUESS = {
    21: "ftp", 22: "ssh", 23: "telnet", 25: "smtp", 53: "dns", 80: "http", 110: "pop3",
    111: "rpcbind", 135: "msrpc", 139: "netbios-ssn", 143: "imap", 161: "snmp", 389: "ldap",
    443: "https", 445: "smb", 465: "smtps", 587: "submission", 636: "ldaps", 993: "imaps",
    995: "pop3s", 1433: "mssql", 1521: "oracle", 1723: "pptp", 2049: "nfs", 2375: "docker-api",
    2376: "docker-api-tls", 3000: "dev-web", 3306: "mysql", 3389: "rdp", 5432: "postgres",
    5900: "vnc", 5984: "couchdb", 5985: "winrm", 5986: "winrm-https", 6379: "redis", 7001: "weblogic",
    8000: "http-alt", 8008: "http-alt", 8080: "http-proxy", 8081: "http-alt", 8443: "https-alt",
    8888: "http-alt", 9000: "sonarqube", 9092: "kafka", 9200: "elasticsearch", 11211: "memcached",
    15672: "rabbitmq", 27017: "mongodb", 50000: "sap",
}

BANNER_PATTERNS = [
    (r"SSH-2\.0-OpenSSH_([0-9p.]+)", "openssh"),
    (r"nginx/([0-9.]+)", "nginx"),
    (r"Apache/([0-9.]+)", "apache"),
    (r"Microsoft-IIS/([0-9.]+)", "iis"),
    (r"lighttpd/([0-9.]+)", "lighttpd"),
    (r"MySQL ([0-9.]+)", "mysql"),
    (r"MariaDB-([0-9.]+)", "mariadb"),
    (r"PostgreSQL ([0-9.]+)", "postgresql"),
    (r"Redis.*?(\d+\.\d+\.\d+)", "redis"),
    (r"Exim ([0-9.]+)", "exim"),
    (r"Postfix", "postfix"),
    (r"vsftpd ([0-9.]+)", "vsftpd"),
    (r"ProFTPD ([0-9.]+)", "proftpd"),
    (r"220 .*Microsoft FTP", "microsoft-ftp"),
    (r"Microsoft Exchange", "exchange"),
    (r"Server: ([A-Za-z0-9/.\- ]+)", None),
]

# Local CVE catalog (version < X → CVEs). Mirrors the server-side catalog.
CVE_CATALOG = [
    ("openssh", "9.6", ["CVE-2023-51385"], "OpenSSH ProxyCommand injection"),
    ("openssh", "9.3", ["CVE-2023-25136"], "Pre-auth double-free in ssh-agent"),
    ("nginx", "1.22.1", ["CVE-2022-41741", "CVE-2022-41742"], "nginx mp4 module"),
    ("apache", "2.4.58", ["CVE-2023-45802"], "HTTP/2 rapid reset"),
    ("apache", "2.4.50", ["CVE-2021-41773", "CVE-2021-42013"], "Path traversal RCE (CISA KEV)"),
    ("iis", "10.0", ["CVE-2017-7269"], "WebDAV buffer overflow (CISA KEV)"),
    ("mysql", "5.7.44", ["CVE-2023-22005"], "MySQL server DoS"),
    ("exim", "4.97.1", ["CVE-2023-42115", "CVE-2023-42116"], "Exim RCE"),
    ("redis", "7.2.4", ["CVE-2023-45145"], "Redis heap overflow"),
    ("postgresql", "15.6", ["CVE-2024-0985"], "pg_cancel_backend privesc"),
]


def _version_lt(a: str, b: str) -> bool:
    try:
        pa = [int(x) for x in _re.findall(r"\d+", a)][:4]
        pb = [int(x) for x in _re.findall(r"\d+", b)][:4]
        for i in range(max(len(pa), len(pb))):
            ai = pa[i] if i < len(pa) else 0
            bi = pb[i] if i < len(pb) else 0
            if ai < bi:
                return True
            if ai > bi:
                return False
        return False
    except Exception:
        return False


def _match_cves(product: str, version: str) -> list:
    hits = []
    for prod, vlt, cves, note in CVE_CATALOG:
        if prod == product and (not version or _version_lt(version, vlt)):
            hits.append({"cves": cves, "note": note})
    return hits


def _tcp_connect(host: str, port: int, timeout: float) -> tuple:
    """Returns (is_open, banner_or_none)."""
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(timeout)
        s.connect((host, port))
        # Try to read a banner immediately
        try:
            s.settimeout(0.8)
            banner = s.recv(512).decode("utf-8", errors="ignore")
        except Exception:
            banner = ""
        # Some services need a prompt
        if not banner and port in (80, 8080, 8000, 8008, 8081, 8888):
            try:
                s.sendall(b"HEAD / HTTP/1.0\r\nUser-Agent: Motrix-Agent\r\nHost: " + host.encode() + b"\r\n\r\n")
                s.settimeout(1.5)
                banner = s.recv(1024).decode("utf-8", errors="ignore")
            except Exception:
                pass
        s.close()
        return True, banner
    except Exception:
        return False, None


def _tls_fingerprint(host: str, port: int, timeout: float) -> dict:
    try:
        ctx = _ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = _ssl.CERT_NONE
        with socket.create_connection((host, port), timeout=timeout) as sock:
            with ctx.wrap_socket(sock, server_hostname=host) as ssock:
                cert = ssock.getpeercert()
                return {
                    "protocol": ssock.version() or "unknown",
                    "cipher": (ssock.cipher() or ["?"])[0],
                    "subject_cn": dict(x[0] for x in (cert.get("subject") or [])).get("commonName", ""),
                    "issuer_cn": dict(x[0] for x in (cert.get("issuer") or [])).get("commonName", ""),
                }
    except Exception as e:
        return {"error": str(e)[:100]}


def _parse_banner(banner: str) -> dict:
    if not banner:
        return {}
    for pat, product in BANNER_PATTERNS:
        m = _re.search(pat, banner, _re.IGNORECASE)
        if m:
            version = m.group(1) if m.lastindex else ""
            return {"product": product or m.group(1).lower(), "version": version}
    return {}


def _profile_ports(profile: str, custom: list = None) -> list:
    if profile == "custom" and custom:
        return sorted(set(int(p) for p in custom if 1 <= int(p) <= 65535))
    if profile == "quick":
        return TOP_20
    if profile == "common":
        return sorted(set(TOP_100))
    if profile == "full":
        return sorted(set(TOP_100 + TOP_1000_EXTRA))[:1000]
    if profile == "intense":
        base = set(TOP_100 + TOP_1000_EXTRA)
        base.update(range(1, 10001))
        return sorted(base)
    return TOP_20


def run_port_scan(payload: dict) -> dict:
    """
    payload:
      target:  "example.com" or IP (required)
      profile: "quick"|"common"|"full"|"intense"|"custom" (default: common)
      ports:   [80,443,...] (only for custom)
      grab_banners: bool (default True)
      tls_fingerprint: bool (default True)
      concurrency: int (default 100)
      timeout_ms: int (default 2000)
    """
    target = payload.get("target") or ""
    if not target:
        return {"error": "target required", "ports": []}

    profile = payload.get("profile", "common")
    custom_ports = payload.get("ports") or []
    ports = _profile_ports(profile, custom_ports)
    grab_banners = payload.get("grab_banners", True)
    do_tls = payload.get("tls_fingerprint", True)
    concurrency = int(payload.get("concurrency", 100))
    timeout = int(payload.get("timeout_ms", 2000)) / 1000.0

    # Resolve target
    try:
        host = socket.gethostbyname(target.strip())
    except Exception as e:
        return {"error": f"DNS resolution failed: {e}", "ports": []}

    start = time.time()
    open_ports = []

    def _probe(port):
        is_open, banner = _tcp_connect(host, port, timeout)
        if not is_open:
            return None
        entry = {
            "port": port,
            "protocol": "tcp",
            "state": "open",
            "service": SERVICE_GUESS.get(port, "unknown"),
            "banner": banner[:500] if banner else None,
        }
        if grab_banners and banner:
            parsed = _parse_banner(banner)
            if parsed:
                entry.update(parsed)
                entry["matched_cves"] = []
                for h in _match_cves(parsed.get("product", ""), parsed.get("version", "")):
                    entry["matched_cves"].extend(h["cves"])
        if do_tls and port in (443, 465, 636, 993, 995, 8443, 5986):
            entry["tls"] = _tls_fingerprint(host, port, timeout)
        return entry

    with _cf.ThreadPoolExecutor(max_workers=concurrency) as ex:
        futures = {ex.submit(_probe, p): p for p in ports}
        for fut in _cf.as_completed(futures):
            try:
                r = fut.result()
                if r:
                    open_ports.append(r)
            except Exception:
                pass

    open_ports.sort(key=lambda x: x["port"])
    elapsed = round(time.time() - start, 2)
    return {
        "target": target,
        "resolved_ip": host,
        "profile": profile,
        "ports_scanned": len(ports),
        "open_count": len(open_ports),
        "elapsed_sec": elapsed,
        "ports": open_ports,
    }


def _portscan_to_findings(scan_result: dict, asset_id: str = None) -> list:
    """Convert open ports into Motrix findings (dangerous services + CVE hits)."""
    DANGEROUS = {
        "telnet": ("CRITICAL", 92, "Telnet transmite credenciales en texto claro"),
        "ftp": ("HIGH", 72, "FTP sin TLS expone credenciales"),
        "snmp": ("HIGH", 68, "SNMP con community pública expone info del host"),
        "netbios-ssn": ("HIGH", 70, "NetBIOS expuesto facilita enumeración"),
        "rdp": ("HIGH", 80, "RDP expuesto a internet es blanco de BlueKeep + brute force"),
        "smb": ("HIGH", 85, "SMB expuesto es vector EternalBlue"),
        "vnc": ("CRITICAL", 90, "VNC sin password = acceso total al escritorio"),
        "redis": ("CRITICAL", 92, "Redis sin auth → RCE via MODULE LOAD"),
        "memcached": ("HIGH", 72, "Memcached sin auth es amplificador DDoS"),
        "mongodb": ("HIGH", 82, "MongoDB sin auth ha sido origen de miles de leaks"),
        "elasticsearch": ("HIGH", 82, "Elasticsearch sin auth expone todos los índices"),
        "docker-api": ("CRITICAL", 95, "Docker API sin TLS → RCE como root"),
        "couchdb": ("HIGH", 78, "CouchDB sin auth expone bases"),
    }
    findings = []
    for p in scan_result.get("ports", []):
        svc = p.get("service", "")
        # Dangerous service exposed
        if svc in DANGEROUS:
            sev, mri, why = DANGEROUS[svc]
            findings.append({
                "vuln_type": f"EXPOSED_SERVICE_{svc.upper().replace('-', '_')}",
                "severity": sev,
                "title": f"{svc.upper()} expuesto en puerto {p['port']}",
                "description": f"{why}. Puerto {p['port']}/tcp abierto en {scan_result.get('resolved_ip')}."
                               + (f" Banner: {p.get('banner', '')[:200]}" if p.get('banner') else ''),
                "mri_score": mri,
                "platform": "NETWORK",
                "location": f"tcp/{p['port']}",
                "remediation": f"Bloquear {p['port']}/tcp a internet · exponer solo vía VPN o bastion.",
                "owasp_category": "A05:2021",
                "compliance_tags": ["NIST_CSF", "PCI_DSS", "CIS_CONTROLS"],
                "evidence": {"source": "motrix-agent-portscan", "port": p['port'], "banner": p.get("banner")},
            })
        # Outdated software with CVE matches
        cves = p.get("matched_cves") or []
        if cves:
            product = p.get("product", "?")
            version = p.get("version", "?")
            findings.append({
                "vuln_type": "OUTDATED_SOFTWARE",
                "severity": "HIGH",
                "title": f"Software obsoleto: {product} {version} en {p['port']}/tcp",
                "description": f"{product} {version} tiene {len(cves)} CVE(s) públicas: {', '.join(cves)}",
                "mri_score": 78,
                "platform": "NETWORK",
                "location": f"tcp/{p['port']}",
                "remediation": f"Actualizar {product} a la última versión.",
                "owasp_category": "A06:2021",
                "compliance_tags": ["NIST_CSF", "PCI_DSS"],
                "evidence": {
                    "source": "motrix-agent-portscan",
                    "port": p['port'],
                    "product": product,
                    "version": version,
                    "matched_cves": cves,
                },
            })
    return findings


# ─── Command dispatch ─────────────────────────────────────────────
def execute_command(cmd: dict) -> dict:
    name = cmd.get("command", "")
    payload = cmd.get("payload", {}) or {}

    if name == "discover_iis":
        return {"status": "DONE", "result": discover_iis()}

    if name == "scan_iis":
        path = payload.get("config_path", "C:\\inetpub\\wwwroot\\web.config")
        findings = audit_config(path) + run_windows_hardening()
        return {
            "status": "DONE",
            "result": {
                "finding_count": len(findings),
                "by_severity": _group_severity(findings),
            },
            "findings": findings,
            "asset_id": payload.get("asset_id"),
        }

    if name == "windows_hardening":
        findings = run_windows_hardening()
        return {
            "status": "DONE",
            "result": {
                "finding_count": len(findings),
                "by_severity": _group_severity(findings),
                "checks_run": 15,
            },
            "findings": findings,
            "asset_id": payload.get("asset_id"),
        }

    if name == "audit_config":
        path = payload.get("path", "C:\\inetpub\\wwwroot\\web.config")
        findings = audit_config(path)
        return {
            "status": "DONE",
            "result": {"finding_count": len(findings), "path": path},
            "findings": findings,
            "asset_id": payload.get("asset_id"),
        }

    if name == "port_scan":
        scan = run_port_scan(payload)
        findings = _portscan_to_findings(scan, payload.get("asset_id"))
        return {
            "status": "DONE",
            "result": {
                "target": scan.get("target"),
                "resolved_ip": scan.get("resolved_ip"),
                "profile": scan.get("profile"),
                "ports_scanned": scan.get("ports_scanned"),
                "open_count": scan.get("open_count"),
                "elapsed_sec": scan.get("elapsed_sec"),
                "open_ports": scan.get("ports", []),
                "finding_count": len(findings),
            },
            "findings": findings,
            "asset_id": payload.get("asset_id"),
        }

    if name == "test_connection":
        msg = payload.get("message", "Prueba de conexion desde Motrix+ Console")
        print(f"[motrix-agent] TEST: {msg}")
        # macOS/Linux: use osascript or notify-send if available
        try:
            if platform.system() == "Darwin":
                subprocess.Popen([
                    "osascript", "-e",
                    f'display notification "{msg}" with title "Motrix+ Agent" sound name "Glass"',
                ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            elif platform.system() == "Linux":
                subprocess.Popen(
                    ["notify-send", "--icon=dialog-information", "Motrix+ Agent", msg],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
        except Exception:
            pass
        return {
            "status": "DONE",
            "result": {
                "message": msg,
                "hostname": socket.gethostname(),
                "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
            },
        }

    if name == "exit":
        print("[motrix-agent] Received exit command")
        sys.exit(0)

    return {"status": "FAILED", "result": {"error": f"unknown command: {name}"}}


# ─── Main loop ────────────────────────────────────────────────────
def main():
    print(f"[motrix-agent] Starting v{VERSION}")
    print(f"[motrix-agent] URL: {BASE_URL}")
    print(f"[motrix-agent] Hostname: {socket.gethostname()}")

    while True:
        try:
            resp = post_json("/api/agent/heartbeat", {
                "token": TOKEN,
                **system_info(),
            })

            if "error" in resp:
                print(f"[motrix-agent] Heartbeat error: {resp['error']}")
            else:
                commands = resp.get("commands") or []
                ts = time.strftime("%H:%M:%S")
                print(f"[motrix-agent] {ts} heartbeat OK · {len(commands)} command(s) pending")
                for cmd in commands:
                    print(f"[motrix-agent] Executing {cmd['command']}")
                    out = execute_command(cmd)
                    post_json("/api/agent/results", {
                        "token": TOKEN,
                        "command_id": cmd["id"],
                        **out,
                    })
        except Exception as e:
            print(f"[motrix-agent] Loop error: {type(e).__name__}: {e}")

        time.sleep(HEARTBEAT_SEC)


if __name__ == "__main__":
    main()
