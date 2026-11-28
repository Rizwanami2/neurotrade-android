#!/usr/bin/env bash
set -euo pipefail

# NEUROTRADE MT5 Bridge Setup for Oracle Cloud Always Free (VM.Standard.E2.1.Micro - Ubuntu x86_64)
# Usage: bash oracle_setup_mt5.sh [--mt5-url=<custom_broker_mt5_installer_url>]

if [[ "$(uname -m)" != "x86_64" ]]; then
  echo "ERROR: MetaTrader 5 under Wine requires an x86_64 Ubuntu VM (e.g., Oracle VM.Standard.E2.1.Micro). Detected: $(uname -m)"
  exit 1
fi

MT5_URL="https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe"
for arg in "$@"; do
  case "$arg" in
    --mt5-url=*) MT5_URL="${arg#*=}" ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_USER="${SUDO_USER:-$USER}"
APP_HOME="$(eval echo "~${APP_USER}")"

echo "[1/7] Adding 4 GB swapfile (essential for 1 GB RAM E2.1.Micro)..."
if [[ "$(swapon --show --noheadings | wc -l)" -eq 0 ]] && [[ ! -f /swapfile ]]; then
  sudo fallocate -l 4G /swapfile
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile
  sudo swapon /swapfile
  echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
  echo 'vm.swappiness=20' | sudo tee /etc/sysctl.d/99-neurotrade-swap.conf >/dev/null
  sudo sysctl -p /etc/sysctl.d/99-neurotrade-swap.conf >/dev/null || true
fi

echo "[2/7] Installing minimal headless display + WineHQ Staging..."
sudo dpkg --add-architecture i386
sudo apt-get update -y
sudo apt-get install -y ca-certificates curl wget gnupg software-properties-common xvfb xauth winbind cabextract procps fluxbox x11vnc openssl ufw

if ! wine --version 2>/dev/null | grep -qi 'staging'; then
  # MT5 build 63xx+ trips anti-debugger false positives on wine-stable (WineHQ bugs 58043/59074); winehq-staging bypasses them
  sudo systemctl stop neurotrade-mt5-xvfb 2>/dev/null || true
  wineserver -k 2>/dev/null || true
  if [[ ! -f "${APP_HOME}/.wine/drive_c/Program Files/MetaTrader 5/terminal64.exe" ]]; then
    rm -rf "${APP_HOME}/.wine"
  fi
  sudo apt-mark unhold winehq-stable wine-stable wine-stable-amd64 wine-stable-i386 2>/dev/null || true
  sudo apt-get purge -y 'wine*' 'libwine*' || true
  sudo apt-get autoremove -y
  CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME}")"
  sudo mkdir -pm755 /etc/apt/keyrings
  sudo wget -qO /etc/apt/keyrings/winehq-archive.key https://dl.winehq.org/wine-builds/winehq.key
  sudo wget -qO "/etc/apt/sources.list.d/winehq-${CODENAME}.sources" "https://dl.winehq.org/wine-builds/ubuntu/dists/${CODENAME}/winehq-${CODENAME}.sources"
  sudo apt-get update -y
  sudo apt-get install -y --install-recommends winehq-staging
fi
echo "    Using $(wine --version)"

echo "[3/7] Installing Node.js 20 LTS (if missing)..."
if ! command -v node >/dev/null 2>&1 || [[ "$(node -v | sed 's/v//' | cut -d. -f1)" -lt 18 ]]; then
  curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
  sudo apt-get install -y nodejs
fi

run_as_app() {
  if [[ "${EUID}" -eq 0 ]] && [[ "${APP_USER}" != "root" ]]; then
    sudo -u "${APP_USER}" "$@"
  else
    "$@"
  fi
}

echo "[4/7] Downloading & silently installing MetaTrader 5 under Wine Staging..."
mkdir -p "${APP_HOME}/mt5-bridge" "${APP_HOME}/mt5-installer"
cp -r "${SCRIPT_DIR}/relay" "${APP_HOME}/mt5-bridge/"
cp -r "${SCRIPT_DIR}/mt5-ea" "${APP_HOME}/mt5-bridge/"
sudo chown -R "${APP_USER}:${APP_USER}" "${APP_HOME}/mt5-bridge" "${APP_HOME}/mt5-installer"

if [[ ! -f "${APP_HOME}/mt5-installer/mt5setup.exe" ]]; then
  wget -O "${APP_HOME}/mt5-installer/mt5setup.exe" "${MT5_URL}"
fi

MT5_DIR="${APP_HOME}/.wine/drive_c/Program Files/MetaTrader 5"
if [[ ! -f "${MT5_DIR}/terminal64.exe" ]] || [[ ! -f "${MT5_DIR}/MetaEditor64.exe" ]]; then
  sudo systemctl stop neurotrade-mt5-xvfb 2>/dev/null || true
  run_as_app env HOME="${APP_HOME}" wineserver -k 2>/dev/null || true
  rm -f /tmp/.X98-lock /tmp/.X11-unix/X98
  run_as_app Xvfb :98 -screen 0 1024x768x16 -nolisten tcp -ac >/dev/null 2>&1 &
  TMP_XVFB_PID=$!
  sleep 2
  run_as_app env HOME="${APP_HOME}" DISPLAY=:98 WINEARCH=win64 WINEDEBUG=-all WINEDLLOVERRIDES="mscoree=d;mshtml=d" \
    wineboot --init >/dev/null 2>&1 || true
  run_as_app env HOME="${APP_HOME}" DISPLAY=:98 WINEARCH=win64 WINEDEBUG=-all WINEDLLOVERRIDES="mscoree=d;mshtml=d" \
    wine reg add 'HKEY_CURRENT_USER\Software\Wine' /v Version /t REG_SZ /d win10 /f >/dev/null 2>&1 || true
  echo "    Running mt5setup.exe /auto (typically 45-120s)..."
  run_as_app env HOME="${APP_HOME}" DISPLAY=:98 WINEARCH=win64 WINEDEBUG=-all WINEDLLOVERRIDES="mscoree=d;mshtml=d" \
    wine "${APP_HOME}/mt5-installer/mt5setup.exe" /auto >/tmp/neurotrade-mt5-install.log 2>&1 &
  INSTALLER_PID=$!
  for _ in $(seq 1 48); do
    if [[ -f "${MT5_DIR}/terminal64.exe" ]] && [[ -f "${MT5_DIR}/MetaEditor64.exe" ]] && ! pgrep -x mt5setup.exe >/dev/null 2>&1; then
      sleep 5
      break
    fi
    if ! kill -0 "${INSTALLER_PID}" 2>/dev/null && [[ -f "${MT5_DIR}/terminal64.exe" ]]; then
      sleep 3
      break
    fi
    sleep 5
  done
  run_as_app env HOME="${APP_HOME}" wineserver -k 2>/dev/null || true
  kill "${TMP_XVFB_PID}" 2>/dev/null || true
  rm -f /tmp/.X98-lock /tmp/.X11-unix/X98
fi

echo "[5/7] Generating Bridge Secret & /etc/neurotrade-bridge.env..."
if [[ ! -f /etc/neurotrade-bridge.env ]]; then
  SECRET="$(openssl rand -hex 20)"
  sudo tee /etc/neurotrade-bridge.env >/dev/null <<EOF
PORT=8787
BIND_HOST=0.0.0.0
BRIDGE_SECRET=${SECRET}
MAX_LOT_GOLD=0.10
MAX_LOT_BTC=0.20
MAX_OPEN_POSITIONS=3
EOF
  sudo chmod 600 /etc/neurotrade-bridge.env
fi
BRIDGE_SECRET="$(sudo grep '^BRIDGE_SECRET=' /etc/neurotrade-bridge.env | cut -d= -f2-)"

echo "[6/7] Creating systemd services (neurotrade-relay & neurotrade-mt5-xvfb)..."
sudo tee /etc/systemd/system/neurotrade-relay.service >/dev/null <<EOF
[Unit]
Description=NEUROTRADE MT5 Relay API
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
EnvironmentFile=/etc/neurotrade-bridge.env
WorkingDirectory=${APP_HOME}/mt5-bridge/relay
ExecStart=/usr/bin/node ${APP_HOME}/mt5-bridge/relay/server.mjs
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

sudo tee "${APP_HOME}/mt5-bridge/run-mt5.sh" >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
export DISPLAY=:99
export WINEARCH=win64
export WINEDEBUG=-all
export WINEDLLOVERRIDES="mscoree=d;mshtml=d"
rm -f /tmp/.X99-lock /tmp/.X11-unix/X99
Xvfb :99 -screen 0 1024x768x16 -nolisten tcp -ac &
XVFB_PID=$!
sleep 2
fluxbox >/dev/null 2>&1 &
TERM_EXE="$HOME/.wine/drive_c/Program Files/MetaTrader 5/terminal64.exe"
if [[ ! -f "$TERM_EXE" ]]; then
  echo "MT5 not installed yet under Wine. Connect via SSH VNC tunnel and run: DISPLAY=:99 WINEARCH=win64 WINEDEBUG=-all WINEDLLOVERRIDES='mscoree=d;mshtml=d' wine ~/mt5-installer/mt5setup.exe /auto"
  wait $XVFB_PID
  exit 0
fi
wine "$TERM_EXE" /portable
wait $XVFB_PID || true
EOF
sudo chmod +x "${APP_HOME}/mt5-bridge/run-mt5.sh"
sudo chown "${APP_USER}:${APP_USER}" "${APP_HOME}/mt5-bridge/run-mt5.sh"

sudo tee /etc/systemd/system/neurotrade-mt5-xvfb.service >/dev/null <<EOF
[Unit]
Description=Headless Wine + Xvfb MetaTrader 5 Service
After=neurotrade-relay.service

[Service]
Type=simple
User=${APP_USER}
Environment=HOME=${APP_HOME}
Environment=WINEARCH=win64
Environment=WINEDEBUG=-all
Environment="WINEDLLOVERRIDES=mscoree=d;mshtml=d"
WorkingDirectory=${APP_HOME}/mt5-bridge
ExecStart=/usr/bin/env bash ${APP_HOME}/mt5-bridge/run-mt5.sh
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now neurotrade-relay.service
sudo systemctl enable neurotrade-mt5-xvfb.service
sudo systemctl restart neurotrade-mt5-xvfb.service

echo "[7/7] Opening firewall ports (22 SSH, 8787 Relay)..."
if sudo ufw status | grep -q "Status: active"; then
  sudo ufw allow 8787/tcp
fi
if command -v iptables >/dev/null 2>&1 && ! sudo iptables -C INPUT -p tcp --dport 8787 -j ACCEPT >/dev/null 2>&1; then
  sudo iptables -I INPUT 1 -p tcp --dport 8787 -j ACCEPT || true
  if command -v netfilter-persistent >/dev/null 2>&1; then
    sudo netfilter-persistent save || true
  elif [[ -d /etc/iptables ]]; then
    sudo iptables-save | sudo tee /etc/iptables/rules.v4 >/dev/null || true
  fi
fi

PUB_IP="$(curl -fsS --max-time 4 https://ifconfig.me || echo '<YOUR_ORACLE_PUBLIC_IP>')"
echo ""
echo "=================================================================="
echo " NEUROTRADE ORACLE E2.1.Micro BRIDGE READY"
echo "------------------------------------------------------------------"
echo " Bridge URL   : http://${PUB_IP}:8787"
echo " Bridge Secret: ${BRIDGE_SECRET}"
echo " EA Source    : ${APP_HOME}/mt5-bridge/mt5-ea/NeuroTradeBridge.mq5"
echo "------------------------------------------------------------------"
echo " NEXT ONE-TIME SETUP STEPS:"
echo " 1. In Oracle Cloud Console -> Subnet Security List: Add Ingress Rule TCP port 8787"
echo " 2. Tunnel temporary VNC over SSH to log into MTrading MT5 (already running on :99):"
echo "    ssh -L 5900:127.0.0.1:5900 ${APP_USER}@${PUB_IP} 'x11vnc -display :99 -localhost -nopw -once'"
echo "    (Open VNC viewer -> 127.0.0.1:5900 -> log into MTrading Demo)"
echo " 3. In MT5: open Tools -> Options -> Expert Advisors,"
echo "    check 'Allow algorithmic trading' & 'Allow WebRequest for': http://127.0.0.1:8787"
echo " 4. Copy NeuroTradeBridge.mq5 into MQL5/Experts, compile (F7), attach to 1 chart"
echo "    with InpBridgeSecret=${BRIDGE_SECRET}, File -> Exit, then restart: sudo systemctl restart neurotrade-mt5-xvfb"
echo "=================================================================="
