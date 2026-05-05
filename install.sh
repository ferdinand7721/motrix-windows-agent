#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════
# Fordrax Motrix+ Agent — Linux/macOS Installer
# ═══════════════════════════════════════════════════════════════════
# Uso:
#   export MTX_AGENT_TOKEN="mtxa_..."
#   curl -fsSL https://motrix.fordrax.com/agent/install.sh | sudo -E bash
# ═══════════════════════════════════════════════════════════════════

set -e

echo ""
echo "=== Fordrax Motrix+ Agent Installer ==="
echo ""

# Verify token
if [ -z "$MTX_AGENT_TOKEN" ]; then
  echo "[ERROR] MTX_AGENT_TOKEN no esta definido."
  echo ""
  echo "  Primero ejecuta:"
  echo '  export MTX_AGENT_TOKEN="mtxa_TU_TOKEN_AQUI"'
  echo ""
  exit 1
fi
echo "[OK] Token: ${MTX_AGENT_TOKEN:0:16}..."

# Verify python3
if ! command -v python3 >/dev/null 2>&1; then
  echo "[ERROR] python3 no encontrado. Instalalo primero."
  exit 1
fi
echo "[OK] Python: $(python3 --version)"

INSTALL_DIR="/opt/motrix"
mkdir -p "$INSTALL_DIR"
echo "[OK] Directorio: $INSTALL_DIR"

AGENT_URL="https://motrix.fordrax.com/agent/motrix_agent.py"
AGENT_PATH="$INSTALL_DIR/motrix_agent.py"
CONFIG_PATH="$INSTALL_DIR/config.env"
GATEWAY_URL="${MTX_AGENT_URL:-https://motrix.fordrax.com}"

echo "[..] Descargando agente desde $AGENT_URL"
curl -fsSL "$AGENT_URL" -o "$AGENT_PATH"
chmod +x "$AGENT_PATH"
echo "[OK] Agent descargado: $AGENT_PATH"

# Save config
cat > "$CONFIG_PATH" <<CONF
MTX_AGENT_TOKEN=$MTX_AGENT_TOKEN
MTX_AGENT_URL=$GATEWAY_URL
CONF
chmod 600 "$CONFIG_PATH"
echo "[OK] Config guardada: $CONFIG_PATH (permisos 600)"

# Try to install as systemd service
if command -v systemctl >/dev/null 2>&1; then
  cat > /etc/systemd/system/motrix-agent.service <<SVC
[Unit]
Description=Fordrax Motrix+ Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=$CONFIG_PATH
ExecStart=$(command -v python3) $AGENT_PATH
Restart=always
RestartSec=10
User=root

[Install]
WantedBy=multi-user.target
SVC
  systemctl daemon-reload
  systemctl enable motrix-agent
  systemctl restart motrix-agent
  sleep 2
  if systemctl is-active --quiet motrix-agent; then
    echo "[OK] Servicio systemd motrix-agent CORRIENDO"
  else
    echo "[!!] Servicio no inicio — revisa: journalctl -u motrix-agent -f"
  fi
else
  echo "[!!] systemd no disponible — ejecuta manualmente:"
fi

echo ""
echo "=== Instalacion completa ==="
echo ""
echo "  El agente ya esta corriendo como servicio."
echo ""
echo "  Controles:"
echo "    sudo systemctl status motrix-agent   # estado"
echo "    sudo systemctl restart motrix-agent  # reiniciar"
echo "    sudo journalctl -u motrix-agent -f   # logs en vivo"
echo ""
echo "  Si no tienes systemd, ejecuta manualmente:"
echo "    export MTX_AGENT_TOKEN=\"$MTX_AGENT_TOKEN\""
echo "    export MTX_AGENT_URL=\"$GATEWAY_URL\""
echo "    python3 $AGENT_PATH"
echo ""
echo "  Verifica en: https://motrix.fordrax.com/agents"
echo ""
