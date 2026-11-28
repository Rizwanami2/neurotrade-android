# NEUROTRADE — Oracle Always Free (`VM.Standard.E2.1.Micro`) MT5 Bridge

Lightweight single-VM setup allowing **MTrading MetaTrader 5** to run headless under Wine on **Oracle Always Free `VM.Standard.E2.1.Micro`** while your **NEUROTRADE Android app** stays live-connected to account equity, positions, and execution.

## Architecture
```
NEUROTRADE APK (Phone)
   │  HTTP/HTTPS + Bearer Secret
   ▼
relay/server.mjs (Node.js, 0 dependencies, port 8787)
   │  Localhost HTTP (127.0.0.1:8787 — avoids Wine TLS issues)
   ▼
mt5-ea/NeuroTradeBridge.mq5 (Inside MT5 Wine + Xvfb)
   │
   ▼
MTrading Broker Server (XAUUSD / BTCUSD)
```

## Quick Setup Steps
1. **Create Oracle Cloud VM:** Choose Ubuntu 22.04 or 24.04 **x86_64** with shape **`VM.Standard.E2.1.Micro`** (Always Free).
2. **Open Oracle Firewall:** In OCI Console → Virtual Cloud Networks → Security List → Add Ingress Rule:
   - Source CIDR: `0.0.0.0/0` (or your phone IP)
   - IP Protocol: `TCP`, Destination Port Range: `8787`
   - Also allow port `8787/tcp` inside Ubuntu iptables if OCI image blocks non-22 ports:
     ```bash
     sudo iptables -I INPUT 6 -m state --state NEW -p tcp --dport 8787 -j ACCEPT
     sudo netfilter-persistent save || true
     ```
3. **Upload `oracle-mt5-bridge/` & Run Setup:**
   ```bash
   scp -r oracle-mt5-bridge ubuntu@<ORACLE_IP>:~/
   ssh ubuntu@<ORACLE_IP>
   cd ~/oracle-mt5-bridge
   bash oracle_setup_mt5.sh
   ```
   *(If MTrading gives you a branded `mtrading5setup.exe` link from your Client Portal, pass `--mt5-url=<URL>` or search MTrading inside the MetaQuotes server login list.)*
4. **One-Time Graphical Login + Attach EA via SSH VNC Tunnel:**
   - On your PC/phone run:
     ```bash
     ssh -L 5900:127.0.0.1:5900 ubuntu@<ORACLE_IP> "x11vnc -display :99 -localhost -nopw -once"
     ```
   - Connect a VNC client to `127.0.0.1:5900`.
   - Inside VNC terminal run `DISPLAY=:99 wine ~/mt5-installer/mt5setup.exe`, log into your **MTrading Demo** account first.
   - Set **Tools → Options → Charts → Max bars in chart = 5000** (keeps 1 GB RAM light), hide unused Market Watch pairs except `XAUUSD` & `BTCUSD`.
   - In **Tools → Options → Expert Advisors**, enable:
     - **Allow algorithmic trading**
     - **Allow WebRequest for listed URL:** `http://127.0.0.1:8787`
   - Copy `~/mt5-bridge/mt5-ea/NeuroTradeBridge.mq5` into your MT5 `MQL5/Experts/` folder (`File → Open Data Folder`), compile in MetaEditor (`F7`), attach to **1 chart**, set `InpBridgeSecret` from setup output, keep `InpAllowLiveTrading = false` for initial Demo soak test.
   - Close VNC when done so VNC uses zero RAM 24/7!
5. **Connect Your NEUROTRADE App:**
   - Open NEUROTRADE → **Settings → MT5 / MTRADING CONFIG**.
   - Enable **Oracle MT5 Live Bridge**, enter `http://<ORACLE_IP>:8787` and your `Bridge Secret`, tap **TEST ORACLE BRIDGE**, then **SAVE MT5 CONFIG**.
