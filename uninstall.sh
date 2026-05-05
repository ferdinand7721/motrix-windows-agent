#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════
# Fordrax Motrix+ Agent — Linux/macOS Uninstaller
# ═══════════════════════════════════════════════════════════════════
# curl -fsSL https://motrix.fordrax.com/agent/uninstall.sh | sudo bash
# ═══════════════════════════════════════════════════════════════════

set -e

echo ""
echo "=== Fordrax Motrix+ Agent — Desinstalador ==="
echo ""

# Stop agent processes
echo "[1/3] Deteniendo agente..."
pkill -f "motrix_agent" 2>/dev/null || true
sleep 1
echo "[OK] Procesos detenidos"

# Remove cron/systemd if exists
echo "[2/3] Eliminando servicios..."
if command -v systemctl >/dev/null 2>&1; then
    systemctl stop motrix-agent 2>/dev/null || true
    systemctl disable motrix-agent 2>/dev/null || true
    rm -f /etc/systemd/system/motrix-agent.service 2>/dev/null
    systemctl daemon-reload 2>/dev/null || true
fi
crontab -l 2>/dev/null | grep -v motrix | crontab - 2>/dev/null || true
echo "[OK] Servicios eliminados"

# Remove files
echo "[3/3] Eliminando archivos..."
rm -rf /opt/motrix
echo "[OK] /opt/motrix eliminado"

echo ""
echo "=== Motrix Agent desinstalado ==="
echo ""
