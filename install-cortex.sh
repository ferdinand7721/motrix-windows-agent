#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════
# Fordrax Motrix Cortex S7 Agent — Go Binary Installer (Linux)
# ZERO DEPENDENCIES — single binary, no Python, no runtime
# ═══════════════════════════════════════════════════════════════════
# export MTX_TENANT_ID="..." MTX_API_KEY="..."
# curl -fsSL https://motrix.fordrax.com/agent/install-cortex.sh | sudo -E bash
# ═══════════════════════════════════════════════════════════════════

set -e

INSTALL_DIR="/opt/motrix-cortex"
BIN_NAME="motrix-agent"
CONFIG="$INSTALL_DIR/config.yaml"
LOG_DIR="$INSTALL_DIR/logs"
SERVICE_NAME="motrix-cortex-agent"
GATEWAY="${MTX_GATEWAY_URL:-wss://motrix.fordrax.com/ws}"

# Detect architecture
ARCH=$(uname -m)
case $ARCH in
  x86_64) BIN_URL="https://motrix.fordrax.com/agent/dist/motrix-agent-linux-amd64" ;;
  aarch64|arm64) BIN_URL="https://motrix.fordrax.com/agent/dist/motrix-agent-linux-arm64" ;;
  *) echo "[ERROR] Arquitectura no soportada: $ARCH"; exit 1 ;;
esac

echo ""
echo "================================================================"
echo "  FORDRAX MOTRIX CORTEX S7 — GO AGENT INSTALLER"
echo "  Single binary · Zero deps · 5 security modules"
echo "================================================================"
echo ""

# 1. Root check
echo "[1/7] Verificando root..."
if [ "$EUID" -ne 0 ]; then
  echo "    [XX] Requiere root (sudo)"
  exit 1
fi
echo "    [OK] Root confirmado"

# 2. Credentials
echo "[2/7] Verificando credenciales..."
if [ -z "$MTX_AGENT_TOKEN" ]; then
  echo "    [XX] Falta MTX_AGENT_TOKEN"
  echo "    Obtenlos en: https://motrix.fordrax.com/settings/api-keys"
  exit 1
fi
echo "    [OK] Tenant: ${MTX_TENANT_ID:0:8}..."

# 3. Directories
echo "[3/7] Creando directorios..."
mkdir -p "$INSTALL_DIR" "$LOG_DIR"
echo "    [OK] $INSTALL_DIR"

# 4. Download binary
echo "[4/7] Descargando agente Go para $ARCH..."
curl -fsSL "$BIN_URL" -o "$INSTALL_DIR/$BIN_NAME"
chmod +x "$INSTALL_DIR/$BIN_NAME"
echo "    [OK] $INSTALL_DIR/$BIN_NAME"

# 5. Config
echo "[5/7] Generando configuracion..."
HOSTNAME=$(hostname)
cat > "$CONFIG" << YAML
# Motrix Cortex S7 Agent Configuration
# Generated: $(date -u +"%Y-%m-%dT%H:%M:%SZ")

agent_id: "agent-$HOSTNAME-$RANDOM"
tenant_id: "auto"
api_key: "$MTX_AGENT_TOKEN"
gateway_url: "$GATEWAY"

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
YAML
chmod 600 "$CONFIG"
echo "    [OK] $CONFIG (permisos 600)"

# 6. Systemd service
echo "[6/7] Registrando servicio systemd..."
cat > /etc/systemd/system/${SERVICE_NAME}.service << SVC
[Unit]
Description=Fordrax Motrix Cortex S7 Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$INSTALL_DIR/$BIN_NAME --service --config $CONFIG
Restart=always
RestartSec=10
User=root
WorkingDirectory=$INSTALL_DIR
StandardOutput=append:$LOG_DIR/agent.log
StandardError=append:$LOG_DIR/agent.log

# Security hardening
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=$INSTALL_DIR

[Install]
WantedBy=multi-user.target
SVC
systemctl daemon-reload
systemctl enable $SERVICE_NAME
systemctl restart $SERVICE_NAME
sleep 2

# 7. Verify
echo "[7/7] Verificando..."
$INSTALL_DIR/$BIN_NAME --version
if systemctl is-active --quiet $SERVICE_NAME; then
  echo "    [OK] Servicio CORRIENDO"
else
  echo "    [!!] Servicio no inicio — revisa: journalctl -u $SERVICE_NAME -f"
fi

echo ""
echo "================================================================"
echo "  CORTEX S7 AGENT INSTALADO"
echo "================================================================"
echo ""
echo "  Binario: $INSTALL_DIR/$BIN_NAME (Go, zero deps)"
echo "  Config:  $CONFIG"
echo "  Logs:    $LOG_DIR/agent.log"
echo "  Service: $SERVICE_NAME"
echo ""
echo "  Controles:"
echo "    systemctl status $SERVICE_NAME"
echo "    systemctl restart $SERVICE_NAME"
echo "    journalctl -u $SERVICE_NAME -f"
echo ""
echo "  Modulos: SCANNER · ARGUS · MALWARE · DECEPTION · RAE"
echo ""
