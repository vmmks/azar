#!/usr/bin/env bash
# =====================================================================
#  Azar Tunnel - encrypted reverse tunnel between an IRAN server and a
#  FOREIGN server, built on Xray VLESS Reverse Proxy + REALITY.
#
#  IRAN server   = portal : users + 3x-ui live here, traffic exits abroad
#  FOREIGN server = bridge : dials the Iran server and sends traffic out
#
#  The foreign server opens NO ports; it connects to Iran (reverse).
# =====================================================================

AZAR_VERSION="1.0.0"
AZAR_REPO_RAW="${AZAR_REPO_RAW:-https://raw.githubusercontent.com/vmmks/gretls/main/azar.sh}"
MIN_XRAY="25.10.15"

BASE=/usr/local/azar
ETC=/etc/azar
XRAY=$BASE/xray
STATE=$ETC/state.json
CONF=$ETC/config.json
LOGDIR=/var/log/azar
SVC=azar
BIN=/usr/local/bin/azar
SYSCTL_FILE=/etc/sysctl.d/99-azar.conf

SNI_CANDIDATES="www.digikala.com www.aparat.com divar.ir snapp.ir www.filimo.com www.namava.ir torob.com www.varzesh3.com www.isna.ir www.irna.ir web.bale.ai web.rubika.ir tapsi.ir"

# ---------------------------------------------------------------- ui --
R='\033[0;31m'; G='\033[0;32m'; Y='\033[1;33m'; B='\033[0;36m'; W='\033[1m'; N='\033[0m'
info() { echo -e "${B}[*]${N} $*"; }
ok()   { echo -e "${G}[+]${N} $*"; }
warn() { echo -e "${Y}[!]${N} $*"; }
err()  { echo -e "${R}[x]${N} $*"; }
line() { echo -e "${B}------------------------------------------------------------${N}"; }
pause(){ echo; read -rp "Press Enter to continue..." _; }

ask() { # ask "Question" default -> REPLY
  local q="$1" d="$2" a
  if [ -n "$d" ]; then read -rp "$(echo -e "${W}$q${N} [$d]: ")" a; REPLY="${a:-$d}"
  else read -rp "$(echo -e "${W}$q${N}: ")" a; REPLY="$a"; fi
}
confirm() { # confirm "Question" y|n
  local d="${2:-y}" a
  read -rp "$(echo -e "${W}$1${N} [$( [ "$d" = y ] && echo Y/n || echo y/N)]: ")" a
  a="${a:-$d}"; [[ "$a" =~ ^[Yy] ]]
}

fix_perms() { chown root:nogroup "$ETC" 2>/dev/null; chmod 750 "$ETC"; [ -f "$STATE" ] && chmod 600 "$STATE"; }
need_root() { [ "$(id -u)" -eq 0 ] || { err "Run as root (sudo -i)."; exit 1; }; }
is_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
port_busy() { ss -ltnH "sport = :$1" 2>/dev/null | grep -q .; }
installed() { [ -f "$STATE" ] && [ -x "$XRAY" ]; }
role() { [ -f "$STATE" ] && py get role 2>/dev/null; }

# ------------------------------------------------------------ python --
# All JSON work (state, pairing code, Xray config) happens here.
read -r -d '' PYCODE <<'PYEOF'
import json, sys, os, uuid, base64, secrets
STATE = os.environ.get("AZAR_STATE", "/etc/azar/state.json")
PRIVATE = ["0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16",
           "172.16.0.0/12","192.168.0.0/16","224.0.0.0/3","::1/128","fc00::/7","fe80::/10"]

def load():
    try:
        with open(STATE) as f: return json.load(f)
    except Exception: return {}
def save(s):
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f: json.dump(s, f, indent=1)
    os.chmod(tmp, 0o600); os.replace(tmp, STATE)
def env(k, d=""): return os.environ.get(k, d)

def ensure_uuids(s):
    need = len(s["ips"]) * int(s["conns"])
    u = s.get("uuids", [])
    while len(u) < need: u.append(str(uuid.uuid4()))
    s["uuids"] = u[:need]

def server_stream(s):
    st = {"network": s["net"], "security": "reality",
          "realitySettings": {"target": s["sni"] + ":443", "serverNames": [s["sni"]],
                              "privateKey": s["priv"], "shortIds": [s["sid"]]}}
    if s["net"] == "xhttp": st["xhttpSettings"] = {"path": s["path"], "mode": "auto"}
    return st

def client_stream(p):
    st = {"network": p["net"], "security": "reality",
          "realitySettings": {"serverName": p["sni"], "fingerprint": "chrome",
                              "publicKey": p["pbk"], "shortId": p["sid"]}}
    if p["net"] == "xhttp": st["xhttpSettings"] = {"path": p["path"], "mode": "auto"}
    return st

def gen_iran(s):
    vision = s["net"] == "raw"
    clients = []
    for i, u in enumerate(s["uuids"]):
        c = {"id": u, "email": "r%d@azar" % (i + 1), "reverse": {"tag": "azar-rev"}}
        if vision: c["flow"] = "xtls-rprx-vision"
        clients.append(c)
    panel = int(s.get("panel") or 0)
    if panel:
        c = {"id": s["fwd"], "email": "fwd@azar"}
        if vision: c["flow"] = "xtls-rprx-vision"
        clients.append(c)
    inbounds = [
        {"tag": "azar-in", "listen": "0.0.0.0", "port": int(s["port"]), "protocol": "vless",
         "settings": {"clients": clients, "decryption": "none"}, "streamSettings": server_stream(s)},
        {"tag": "azar-socks", "listen": "127.0.0.1", "port": int(s["socks"]), "protocol": "socks",
         "settings": {"udp": True, "ip": "127.0.0.1"}},
    ]
    outbounds = [{"tag": "block", "protocol": "blackhole"}]
    rules = []
    if panel:
        outbounds.append({"tag": "panel", "protocol": "freedom", "settings": {"finalRules": [
            {"action": "allow", "network": "tcp", "ip": ["127.0.0.1"], "port": str(panel)},
            {"action": "block"}]}})
        rules.append({"type": "field", "inboundTag": ["azar-in"], "user": ["fwd@azar"], "outboundTag": "panel"})
    rules += [{"type": "field", "inboundTag": ["azar-in"], "outboundTag": "block"},
              {"type": "field", "inboundTag": ["azar-socks"], "outboundTag": "azar-rev"}]
    return {"log": {"loglevel": "warning", "access": "none"}, "inbounds": inbounds,
            "outbounds": outbounds, "routing": {"rules": rules}}

def gen_foreign(s):
    outbounds = [{"tag": "exit", "protocol": "freedom", "settings": {"finalRules": [
                    {"action": "block", "ip": PRIVATE}, {"action": "allow"}]}},
                 {"tag": "block", "protocol": "blackhole"}]
    inbounds, rules = [], [{"type": "field", "inboundTag": ["azar-rev"], "outboundTag": "exit"}]
    for pi, p in enumerate(s.get("peers", [])):
        vision = p["net"] == "raw"
        conns = int(p["conns"])
        for ii, ip in enumerate(p["ips"]):
            for ci in range(conns):
                o = {"tag": "p%d-ip%d-c%d" % (pi + 1, ii + 1, ci + 1), "protocol": "vless",
                     "settings": {"address": ip, "port": int(p["port"]), "id": p["uuids"][ii * conns + ci],
                                  "encryption": "none", "reverse": {"tag": "azar-rev"}},
                     "streamSettings": client_stream(p)}
                if vision: o["settings"]["flow"] = "xtls-rprx-vision"
                outbounds.append(o)
        if int(p.get("panel") or 0) and int(p.get("local_panel") or 0):
            tag = "p%d-panel" % (pi + 1)
            inbounds.append({"tag": tag + "-in", "listen": "127.0.0.1", "port": int(p["local_panel"]),
                             "protocol": "tunnel",
                             "settings": {"address": "127.0.0.1", "port": int(p["panel"]), "network": "tcp"}})
            o = {"tag": tag, "protocol": "vless",
                 "settings": {"address": p["ips"][0], "port": int(p["port"]), "id": p["fwd"], "encryption": "none"},
                 "streamSettings": client_stream(p)}
            if vision: o["settings"]["flow"] = "xtls-rprx-vision"
            outbounds.append(o)
            rules.append({"type": "field", "inboundTag": [tag + "-in"], "outboundTag": tag})
    return {"log": {"loglevel": "warning", "access": "none"}, "inbounds": inbounds,
            "outbounds": outbounds, "routing": {"rules": rules}}

def make_code(s):
    d = {"v": 1, "tid": s["tid"], "name": s.get("name", "iran"), "ips": s["ips"], "port": int(s["port"]),
         "net": s["net"], "path": s.get("path", ""), "sni": s["sni"], "pbk": s["pub"], "sid": s["sid"],
         "conns": int(s["conns"]), "uuids": s["uuids"], "fwd": s.get("fwd", ""), "panel": int(s.get("panel") or 0)}
    return "azar://" + base64.urlsafe_b64encode(json.dumps(d, separators=(",", ":")).encode()).decode().rstrip("=")

def parse_code(c):
    c = c.strip()
    if c.startswith("azar://"): c = c[7:]
    c += "=" * (-len(c) % 4)
    d = json.loads(base64.urlsafe_b64decode(c.encode()).decode())
    for k in ("tid", "ips", "port", "net", "sni", "pbk", "sid", "conns", "uuids"):
        if k not in d: raise ValueError("missing " + k)
    if len(d["uuids"]) < len(d["ips"]) * int(d["conns"]): raise ValueError("bad uuid count")
    return d

cmd, a = sys.argv[1], sys.argv[2:]
s = load()
if cmd == "get":
    v = s
    for k in a[0].split("."): v = v[int(k)] if isinstance(v, list) else v.get(k, "")
    print(",".join(map(str, v)) if isinstance(v, list) else v)
elif cmd == "new-iran":
    s = {"role": "iran", "tid": secrets.token_hex(3), "name": env("NAME", "iran"),
         "ips": [x.strip() for x in env("IPS").split(",") if x.strip()], "port": int(env("PORT")),
         "net": env("NET"), "path": "/" + secrets.token_hex(6), "sni": env("SNI"),
         "priv": env("PRIV"), "pub": env("PUB"), "sid": env("SID"), "conns": int(env("CONNS")),
         "socks": int(env("SOCKS")), "panel": int(env("PANEL") or 0), "fwd": str(uuid.uuid4())}
    ensure_uuids(s); save(s)
elif cmd == "new-foreign":
    save({"role": "foreign", "peers": [], "fw_lock": False})
elif cmd == "set":  # set key value (value parsed as JSON when possible)
    try: val = json.loads(a[1])
    except Exception: val = a[1]
    if a[0] == "ips": val = [x.strip() for x in str(a[1]).split(",") if x.strip()]
    s[a[0]] = val
    if s.get("role") == "iran" and a[0] in ("ips", "conns"): ensure_uuids(s)
    if a[0] == "regen": s["uuids"] = []; s["fwd"] = str(uuid.uuid4()); s["tid"] = secrets.token_hex(3); s.pop("regen"); ensure_uuids(s)
    save(s)
elif cmd == "code":
    print(make_code(s))
elif cmd == "check-code":
    d = parse_code(a[0]); print("%s|%s|%s|%s|%s|%s" % (d["tid"], d.get("name", ""), ",".join(d["ips"]), d["port"], d["net"], d.get("panel", 0)))
elif cmd == "add-peer":
    d = parse_code(a[0]); d["local_panel"] = int(a[1] or 0)
    peers = [p for p in s.get("peers", []) if p["tid"] != d["tid"]]
    peers.append(d); s["peers"] = peers; save(s)
elif cmd == "del-peer":
    i = int(a[0]) - 1; s["peers"].pop(i); save(s)
elif cmd == "peers":
    for i, p in enumerate(s.get("peers", [])):
        print("%d|%s|%s|%s|%s|%s|%s|%s" % (i + 1, p["tid"], p.get("name", ""), ",".join(p["ips"]), p["port"], p["net"], p["conns"], p.get("local_panel", 0)))
elif cmd == "gen":
    cfg = gen_iran(s) if s["role"] == "iran" else gen_foreign(s)
    out = a[0]; tmp = out + ".tmp"
    with open(tmp, "w") as f: json.dump(cfg, f, indent=1)
    os.chmod(tmp, 0o640); os.replace(tmp, out)
else:
    sys.exit("unknown command " + cmd)
PYEOF

py() { python3 -c "$PYCODE" "$@"; }

# ------------------------------------------------------------- setup --
install_deps() {
  local miss=""
  for b in curl unzip python3 openssl ss; do command -v "$b" >/dev/null || miss="$miss $b"; done
  [ -z "$miss" ] && return 0
  info "Installing:$miss"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null 2>&1
  apt-get install -y -qq curl unzip python3 openssl iproute2 ca-certificates >/dev/null 2>&1 \
    || { err "apt install failed. Install manually: curl unzip python3 openssl iproute2"; exit 1; }
}

xray_ver() { "$1" version 2>/dev/null | awk 'NR==1{print $2}'; }
ver_ok() { [ -n "$1" ] && [ "$(printf '%s\n%s\n' "$MIN_XRAY" "$1" | sort -V | head -1)" = "$MIN_XRAY" ]; }

install_xray() { # $1 = force
  if [ -z "$1" ] && [ -x "$XRAY" ] && ver_ok "$(xray_ver "$XRAY")"; then
    ok "Xray core $(xray_ver "$XRAY") already installed."; return 0; fi
  mkdir -p "$BASE"
  local a
  case "$(uname -m)" in
    x86_64|amd64) a=64 ;; aarch64|arm64) a=arm64-v8a ;; armv7*) a=arm32-v7a ;;
    *) err "Unsupported CPU: $(uname -m)"; return 1 ;;
  esac
  local url="${AZAR_XRAY_URL:-https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-$a.zip}"
  local tmp; tmp=$(mktemp -d)
  info "Downloading Xray core..."
  if curl -fL --connect-timeout 15 -m 600 -o "$tmp/x.zip" "$url" 2>/dev/null && unzip -oq "$tmp/x.zip" -d "$tmp/x" 2>/dev/null \
     && ver_ok "$(xray_ver "$tmp/x/xray")"; then
    install -m 755 "$tmp/x/xray" "$XRAY"; cp -f "$tmp"/x/*.dat "$BASE/" 2>/dev/null
  else
    warn "Download from GitHub failed (common on Iran servers)."
    local xui; xui=$(ls /usr/local/x-ui/bin/xray-linux-* 2>/dev/null | head -1)
    if [ -n "$xui" ] && ver_ok "$(xray_ver "$xui")"; then
      info "Using the Xray core from 3x-ui ($(xray_ver "$xui"))."
      install -m 755 "$xui" "$XRAY"; cp -f /usr/local/x-ui/bin/*.dat "$BASE/" 2>/dev/null
    else
      [ -n "$xui" ] && warn "3x-ui core is $(xray_ver "$xui"), need >= $MIN_XRAY."
      echo "Upload Xray-linux-$a.zip (from github.com/XTLS/Xray-core/releases) to this server,"
      echo "for example with: scp Xray-linux-$a.zip root@THIS_SERVER:/root/"
      ask "Path to the zip file (empty = cancel)" ""
      [ -f "$REPLY" ] && unzip -oq "$REPLY" -d "$tmp/m" 2>/dev/null && ver_ok "$(xray_ver "$tmp/m/xray")" \
        || { err "No usable Xray core (need >= $MIN_XRAY)."; rm -rf "$tmp"; return 1; }
      install -m 755 "$tmp/m/xray" "$XRAY"; cp -f "$tmp"/m/*.dat "$BASE/" 2>/dev/null
    fi
  fi
  rm -rf "$tmp"
  ok "Xray core $(xray_ver "$XRAY") installed."
}

self_install() {
  mkdir -p "$ETC" "$LOGDIR"; fix_perms
  local src; src=$(readlink -f "$0" 2>/dev/null)
  if [ -f "$src" ] && [ "$src" != "$BIN" ] && grep -q AZAR_VERSION "$src" 2>/dev/null; then
    install -m 755 "$src" "$BIN"
  elif [ "$src" != "$BIN" ]; then
    curl -fsSL --connect-timeout 15 "$AZAR_REPO_RAW" -o "$BIN.tmp" 2>/dev/null && grep -q AZAR_VERSION "$BIN.tmp" \
      && install -m 755 "$BIN.tmp" "$BIN"; rm -f "$BIN.tmp"
  fi
  [ -x "$BIN" ] && ok "Menu command installed: ${W}azar${N}" || warn "Could not install the 'azar' command (run the script again to open the menu)."
}

write_units() {
  cat > /etc/systemd/system/$SVC.service <<EOF
[Unit]
Description=Azar Tunnel ($(role))
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nobody
Group=nogroup
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
Environment=XRAY_LOCATION_ASSET=$BASE
ExecStart=$XRAY run -c $CONF
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  cat > /etc/systemd/system/$SVC-watchdog.service <<EOF
[Unit]
Description=Azar Tunnel watchdog
[Service]
Type=oneshot
ExecStart=$BIN watchdog
EOF
  cat > /etc/systemd/system/$SVC-watchdog.timer <<EOF
[Unit]
Description=Azar Tunnel watchdog (every minute)
[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
AccuracySec=10s
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}

apply_config() { # generate + validate + (re)start
  py gen "$CONF.new" || { err "Config generation failed."; return 1; }
  local out; out=$("$XRAY" run -test -c "$CONF.new" 2>&1)
  if ! echo "$out" | grep -q "Configuration OK"; then
    err "Xray rejected the config:"; echo "$out" | tail -5; rm -f "$CONF.new"; return 1
  fi
  mv -f "$CONF.new" "$CONF"; chown root:nogroup "$CONF"; chmod 640 "$CONF"
  systemctl enable "$SVC" >/dev/null 2>&1
  systemctl restart "$SVC"; sleep 2
  if systemctl is-active --quiet "$SVC"; then ok "Azar service is running."
  else err "Service failed to start:"; journalctl -u "$SVC" -n 15 --no-pager; return 1; fi
}

optimize() {
  cat > "$SYSCTL_FILE" <<'EOF'
# Azar Tunnel network tuning
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.core.rmem_max=33554432
net.core.wmem_max=33554432
net.ipv4.tcp_rmem=4096 131072 33554432
net.ipv4.tcp_wmem=4096 65536 33554432
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_notsent_lowat=16384
net.core.somaxconn=4096
net.core.netdev_max_backlog=16384
net.ipv4.ip_local_port_range=10000 65000
fs.file-max=1048576
EOF
  modprobe tcp_bbr 2>/dev/null
  sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1
  if [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" = bbr ]; then ok "BBR + network tuning enabled."
  else warn "Tuning applied, but this kernel did not accept BBR."; fi
}

enable_watchdog() { systemctl enable --now $SVC-watchdog.timer >/dev/null 2>&1 && ok "Watchdog enabled (checks every minute)."; }

detect_ip() {
  local ip
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip=$(curl -4 -fsS -m 6 "$u" 2>/dev/null | tr -d '[:space:]'); [[ "$ip" =~ ^[0-9.]+$ ]] && { echo "$ip"; return; }
  done
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'
}

sni_ok() { # prints handshake ms if domain gives TLS 1.3 with SNI
  local t0 t1 out
  t0=$(date +%s%N)
  out=$(timeout 10 "$XRAY" tls ping "$1" 2>&1) || return 1
  t1=$(date +%s%N)
  echo "$out" | awk '/Pinging with SNI/{f=1} f' | grep -q "Handshake succeeded" || return 1
  echo "$out" | awk '/Pinging with SNI/{f=1} f' | grep -q "TLS 1.3" || return 1
  echo $(( (t1 - t0) / 1000000 ))
}

choose_sni() {
  info "Testing camouflage domains from this server (TLS 1.3 required)..."
  local good=() d ms
  for d in $SNI_CANDIDATES; do
    if ms=$(sni_ok "$d"); then good+=("$ms $d"); echo -e "   ${G}OK${N}  $d (${ms}ms)"; else echo -e "   ${R}--${N}  $d"; fi
  done
  local sorted=(); [ ${#good[@]} -gt 0 ] && mapfile -t sorted < <(printf '%s\n' "${good[@]}" | sort -n | awk '{print $2}')
  echo
  if [ ${#sorted[@]} -gt 0 ]; then
    local i=1; for d in "${sorted[@]:0:6}"; do echo "  $i) $d"; i=$((i+1)); done
    echo "  c) Enter my own domain"
    ask "Choose camouflage domain" 1
    if [[ "$REPLY" =~ ^[0-9]+$ ]] && [ "$REPLY" -ge 1 ] && [ "$REPLY" -le ${#sorted[@]} ]; then
      SNI="${sorted[$((REPLY-1))]}"; return 0; fi
  else
    warn "No candidate passed. Enter a domain reachable from this server that supports TLS 1.3."
  fi
  while true; do
    ask "Domain (e.g. www.example.ir)" ""; [ -z "$REPLY" ] && continue
    if sni_ok "$REPLY" >/dev/null; then SNI="$REPLY"; return 0; fi
    warn "$REPLY failed the TLS 1.3 test from this server."
    confirm "Use it anyway?" n && { SNI="$REPLY"; return 0; }
  done
}

ask_port() { # ask_port "Question" default -> PORT_OUT (free)
  local q="$1" d="$2"
  while true; do
    ask "$q" "$d"
    is_port "$REPLY" || { warn "Invalid port."; continue; }
    if port_busy "$REPLY" && ! { [ -n "$KEEP_PORT" ] && [ "$REPLY" = "$KEEP_PORT" ]; }; then
      warn "Port $REPLY is already in use."; continue; fi
    PORT_OUT="$REPLY"; return 0
  done
}

ask_transport() {
  echo "  1) RAW + REALITY + Vision   (fastest, recommended)"
  echo "  2) XHTTP + REALITY          (spreads traffic over HTTP requests, harder to throttle, a bit slower)"
  ask "Transport" "${1:-1}"
  [ "$REPLY" = 2 ] && NET=xhttp || NET=raw
}

ask_conns() {
  while true; do
    ask "Parallel connections per Iran IP (1-8)" "${1:-2}"
    [[ "$REPLY" =~ ^[1-8]$ ]] && { CONNS=$REPLY; return; }; warn "Enter 1-8."
  done
}

ask_ips() {
  while true; do
    ask "Iran server IP(s) for the tunnel, comma separated (more IPs = automatic failover)" "$1"
    local ok_all=1 x; IFS=',' read -ra arr <<< "$REPLY"
    for x in "${arr[@]}"; do x="${x// /}"; [[ "$x" =~ ^[0-9a-fA-F:.]+$ ]] || ok_all=0; done
    [ -n "$REPLY" ] && [ $ok_all = 1 ] && { IPS="${REPLY// /}"; return; }; warn "Invalid IP list."
  done
}

detect_xui_port() {
  local p
  p=$( (/usr/local/x-ui/x-ui setting -show 2>/dev/null || x-ui setting -show 2>/dev/null) | grep -oiE 'port[^0-9]*[0-9]+' | head -1 | grep -oE '[0-9]+$')
  echo "${p:-2053}"
}

show_code() {
  line; echo -e "${W}Pairing code${N} - paste it on the FOREIGN server (Install > Foreign, or menu > Add Iran server)."
  echo -e "${Y}Keep it private: it contains the tunnel keys.${N}"; echo
  echo "$(py code)"; echo; line
}

xui_guide() {
  local sp; sp=$(py get socks)
  line
  echo -e "${W}Connect 3x-ui to the tunnel${N} (on this Iran server):"
  echo " 1) 3x-ui panel > Xray Configs > Outbounds > Add Outbound"
  echo "      Protocol: socks    Tag: azar    Address: 127.0.0.1    Port: $sp"
  echo " 2) Make 'azar' the FIRST outbound (default route), or add a routing rule"
  echo "    that sends your inbounds to outbound 'azar'."
  echo " 3) Recommended: routing rule  geoip:ir + geosite:ir  ->  direct"
  echo "    (Iranian sites skip the tunnel: faster and saves foreign bandwidth)."
  echo " 4) Save and Restart Xray in the panel."
  echo
  echo "Outbound JSON (if you prefer to paste it):"
  echo "  {\"tag\":\"azar\",\"protocol\":\"socks\",\"settings\":{\"servers\":[{\"address\":\"127.0.0.1\",\"port\":$sp}]}}"
  line
}

# ----------------------------------------------------------- install --
install_iran() {
  need_root; install_deps; install_xray || return 1
  echo; line; echo -e "${W}Install on IRAN server${N}"; line
  local dip; dip=$(detect_ip)
  ask_ips "$dip"
  local dp=443; port_busy 443 && dp=8443
  ask_port "Tunnel port on this server (443 looks most normal)" "$dp"; local TPORT=$PORT_OUT
  ask_transport 1
  ask_conns 2
  choose_sni
  ask_port "Local SOCKS port for 3x-ui (127.0.0.1 only)" 10808; local SOCKS=$PORT_OUT
  local PANEL
  echo "The foreign server can reach your 3x-ui panel through the tunnel (for your Telegram bots)."
  ask "3x-ui panel port to share with the foreign server (0 = none)" "$(detect_xui_port)"; PANEL="$REPLY"
  is_port "$PANEL" || PANEL=0
  ask "Name for this Iran server" "iran1"; local NAME="$REPLY"

  local kp; kp=$("$XRAY" x25519)
  local PRIV PUB
  PRIV=$(echo "$kp" | awk -F': ' 'NR==1{print $2}'); PUB=$(echo "$kp" | awk -F': ' 'NR==2{print $2}')
  [ -n "$PRIV" ] && [ -n "$PUB" ] || { err "Key generation failed."; return 1; }
  mkdir -p "$ETC"; fix_perms
  IPS="$IPS" PORT="$TPORT" NET="$NET" SNI="$SNI" PRIV="$PRIV" PUB="$PUB" SID="$(openssl rand -hex 8)" \
    CONNS="$CONNS" SOCKS="$SOCKS" PANEL="$PANEL" NAME="$NAME" py new-iran || { err "Saving settings failed."; return 1; }

  self_install; write_units
  apply_config || return 1
  confirm "Enable BBR + network speed tuning?" y && optimize
  enable_watchdog
  echo; ok "Iran side is ready."
  show_code
  xui_guide
  warn "If a firewall is active here, allow TCP port $TPORT."
  echo -e "Open the menu any time with: ${W}azar${N}"
}

read_code() {
  while true; do
    echo "Paste the pairing code from the Iran server (starts with azar://):"
    read -r CODE
    [ -z "$CODE" ] && return 1
    if INFO=$(py check-code "$CODE" 2>/dev/null); then return 0; fi
    err "Invalid code. Copy the whole line."
  done
}

add_peer_flow() {
  read_code || return 1
  local tid name ips port net panel
  IFS='|' read -r tid name ips port net panel <<< "$INFO"
  ok "Iran server: $name  IPs: $ips  port: $port  transport: $net"
  local LP=0
  if [ "$panel" != 0 ]; then
    local existing; existing=$(py peers | awk -F'|' -v t="$tid" '$2==t{print $8}')
    KEEP_PORT="$existing"
    ask_port "Local port on THIS server for the Iran 3x-ui panel (bots use 127.0.0.1:PORT)" "${existing:-$panel}"
    LP=$PORT_OUT; KEEP_PORT=""
  fi
  py add-peer "$CODE" "$LP" || { err "Could not save."; return 1; }
  apply_config || return 1
  wait_connected "$ips" "$port"
  [ "$LP" != 0 ] && echo -e "Bots on this server can reach the Iran panel at: ${W}127.0.0.1:$LP${N}"
}

wait_connected() { # ips port
  info "Waiting for the tunnel to connect..."
  local i n
  for i in $(seq 1 20); do
    n=$(conn_count_to "$1" "$2"); [ "$n" -gt 0 ] && { ok "Connected: $n tunnel connection(s) up."; return 0; }; sleep 1
  done
  warn "No connection yet. Check: Iran service running, port $2 open on the Iran firewall, and IPs correct."
  warn "Use menu > Logs to see errors."
}

conn_count_to() { # ips(comma) port
  local ip n=0 c; IFS=',' read -ra arr <<< "$1"
  for ip in "${arr[@]}"; do
    ip="${ip// /}"
    c=$(ss -tnH state established "( dport = :$2 )" 2>/dev/null | awk -v ip="$ip" 'index($4, ip":")==1 || index($4, "["ip"]:")==1' | wc -l)
    n=$((n + c))
  done; echo $n
}

firewall_lock() {
  local sshp; sshp=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}'); sshp=${sshp:-22}
  line
  echo -e "${W}Firewall lock${N}: block ALL incoming connections to this foreign server except SSH."
  echo "Azar does not need any open port here (it connects out to Iran)."
  echo -e "SSH port that stays open: ${W}$sshp${N}"
  warn "Anything else that listens here (other inbounds, webhook bots) will be blocked unless you list it."
  confirm "Enable firewall lock?" y || return 0
  ask "Extra TCP ports to keep open, comma separated (empty = none)" ""
  local extra="$REPLY"
  command -v ufw >/dev/null || { apt-get install -y -qq ufw >/dev/null 2>&1 || { err "ufw install failed."; return 1; }; }
  ufw allow "$sshp"/tcp >/dev/null
  local p; IFS=',' read -ra arr <<< "$extra"; for p in "${arr[@]}"; do p="${p// /}"; is_port "$p" && ufw allow "$p"/tcp >/dev/null; done
  ufw default deny incoming >/dev/null; ufw default allow outgoing >/dev/null
  ufw --force enable >/dev/null && py set fw_lock true && ok "Firewall locked (SSH $sshp open)."
}

firewall_unlock() {
  command -v ufw >/dev/null && ufw --force disable >/dev/null && py set fw_lock false && ok "Firewall lock disabled."
}

install_foreign() {
  need_root; install_deps; install_xray || return 1
  echo; line; echo -e "${W}Install on FOREIGN server${N}"; line
  mkdir -p "$ETC"; fix_perms
  [ -f "$STATE" ] && [ "$(role)" = foreign ] || py new-foreign
  self_install; write_units
  add_peer_flow || return 1
  confirm "Enable BBR + network speed tuning?" y && optimize
  enable_watchdog
  firewall_lock
  echo; ok "Foreign side is ready."
  echo -e "Open the menu any time with: ${W}azar${N}"
}

# -------------------------------------------------------------- menu --
status() {
  line
  local st; st=$(systemctl is-active $SVC 2>/dev/null)
  echo -e "Role: ${W}$(role)${N}   Service: $( [ "$st" = active ] && echo -e "${G}active${N}" || echo -e "${R}$st${N}")   Xray: $(xray_ver "$XRAY")"
  if [ "$(role)" = iran ]; then
    local port socks; port=$(py get port); socks=$(py get socks)
    echo "IPs: $(py get ips)   Port: $port   Transport: $(py get net)   SNI: $(py get sni)   Connections/IP: $(py get conns)"
    local n; n=$(ss -tnH state established "( sport = :$port )" 2>/dev/null | wc -l)
    echo -e "Established tunnel connections: ${W}$n${N}"
    info "Testing through the tunnel..."
    local r; r=$(curl -s --noproxy '' -m 10 -o /dev/null -w '%{http_code} %{time_total}' -x socks5h://127.0.0.1:$socks http://www.gstatic.com/generate_204)
    if [ "${r%% *}" = 204 ]; then ok "Tunnel works. Latency: ${r##* }s"
      local eip; eip=$(curl -s --noproxy '' -m 10 -x socks5h://127.0.0.1:$socks https://api.ipify.org); echo "Exit IP (foreign): $eip"
    else err "Tunnel test failed (no foreign server connected?)."; fi
  else
    local p tid name ips port net conns lp
    while IFS='|' read -r p tid name ips port net conns lp; do
      [ -z "$p" ] && continue
      echo -e "$p) ${W}$name${N}  $ips:$port  $net  x$conns  -> up: ${W}$(conn_count_to "$ips" "$port")${N}$( [ "$lp" != 0 ] && echo "   panel: 127.0.0.1:$lp")"
    done < <(py peers)
    echo "Firewall lock: $(py get fw_lock)"
  fi
  line
}

speedtest() {
  [ "$(role)" = iran ] || { warn "Run the speed test on the Iran server."; return; }
  local socks; socks=$(py get socks)
  info "Downloading 25 MB through the tunnel..."
  local r; r=$(curl -s --noproxy '' -m 120 -o /dev/null -w '%{speed_download}' -x socks5h://127.0.0.1:$socks "https://speed.cloudflare.com/__down?bytes=25000000")
  awk -v b="${r:-0}" 'BEGIN{ if (b>0) printf "Speed: %.1f Mbit/s\n", b*8/1000000; else print "Speed test failed." }'
}

logs_menu() {
  echo "  1) Last 80 lines   2) Live (Ctrl+C to stop)   3) Watchdog log"
  ask "Choice" 1
  case "$REPLY" in
    2) journalctl -u $SVC -f ;;
    3) tail -n 50 "$LOGDIR/watchdog.log" 2>/dev/null || echo "(empty)" ;;
    *) journalctl -u $SVC -n 80 --no-pager ;;
  esac
}

edit_iran() {
  echo "  1) Iran IPs ($(py get ips))"
  echo "  2) Tunnel port ($(py get port))"
  echo "  3) Transport ($(py get net))"
  echo "  4) Connections per IP ($(py get conns))"
  echo "  5) Camouflage domain / SNI ($(py get sni))"
  echo "  6) Shared panel port ($(py get panel))"
  echo "  7) Local SOCKS port ($(py get socks))"
  echo "  8) New keys + IDs (invalidates the old code)"
  echo "  0) Back"
  ask "Choice" 0
  local ch="$REPLY"
  case "$ch" in
    1) ask_ips "$(py get ips)"; py set ips "$IPS" ;;
    2) KEEP_PORT=$(py get port); ask_port "Tunnel port" "$KEEP_PORT"; KEEP_PORT=""; py set port "$PORT_OUT" ;;
    3) ask_transport "$( [ "$(py get net)" = xhttp ] && echo 2 || echo 1)"; py set net "$NET" ;;
    4) ask_conns "$(py get conns)"; py set conns "$CONNS" ;;
    5) choose_sni; py set sni "$SNI" ;;
    6) ask "Panel port (0 = none)" "$(py get panel)"; is_port "$REPLY" || REPLY=0; py set panel "$REPLY" ;;
    7) KEEP_PORT=$(py get socks); ask_port "Local SOCKS port" "$KEEP_PORT"; KEEP_PORT=""; py set socks "$PORT_OUT"; warn "Update the 3x-ui outbound port too." ;;
    8) local kp; kp=$("$XRAY" x25519)
       py set priv "$(echo "$kp" | awk -F': ' 'NR==1{print $2}')"; py set pub "$(echo "$kp" | awk -F': ' 'NR==2{print $2}')"
       py set sid "$(openssl rand -hex 8)"; py set regen 1 ;;
    *) return ;;
  esac
  apply_config && { [ "$ch" = 7 ] || { warn "Settings changed: paste the NEW code on the foreign server (menu > Add/replace Iran server)."; show_code; }; }
}

peers_menu() {
  status
  echo "  1) Add / replace an Iran server (paste code)"
  echo "  2) Remove an Iran server"
  echo "  0) Back"
  ask "Choice" 0
  case "$REPLY" in
    1) add_peer_flow ;;
    2) ask "Number to remove" ""; [[ "$REPLY" =~ ^[0-9]+$ ]] && py del-peer "$REPLY" && apply_config ;;
  esac
}

watchdog() { # run by timer
  installed || exit 0
  mkdir -p /run/azar "$LOGDIR"
  local f=/run/azar/fails n healthy=0
  n=$(cat $f 2>/dev/null || echo 0)
  if ! systemctl is-active --quiet $SVC; then
    systemctl restart $SVC; echo "$(date '+%F %T') service was down -> restarted" >> "$LOGDIR/watchdog.log"; echo 0 > $f; return
  fi
  if [ "$(py get role)" = iran ]; then
    [ "$(curl -s --noproxy '' -m 10 -o /dev/null -w '%{http_code}' -x socks5h://127.0.0.1:"$(py get socks)" http://www.gstatic.com/generate_204)" = 204 ] && healthy=1
  else
    local p tid name ips port rest
    while IFS='|' read -r p tid name ips port rest; do
      [ -n "$p" ] && [ "$(conn_count_to "$ips" "$port")" -gt 0 ] && healthy=1
    done < <(py peers)
  fi
  if [ $healthy = 1 ]; then
    [ "$n" -gt 0 ] && echo "$(date '+%F %T') recovered after $n failed check(s)" >> "$LOGDIR/watchdog.log"
    echo 0 > $f
  else
    n=$((n + 1)); echo $n > $f
    echo "$(date '+%F %T') check failed ($n)" >> "$LOGDIR/watchdog.log"
    if [ $n -ge 3 ]; then systemctl restart $SVC; echo "$(date '+%F %T') 3 failures -> restarted" >> "$LOGDIR/watchdog.log"; echo 0 > $f; fi
  fi
  tail -n 500 "$LOGDIR/watchdog.log" > "$LOGDIR/watchdog.log.tmp" 2>/dev/null && mv -f "$LOGDIR/watchdog.log.tmp" "$LOGDIR/watchdog.log"
}

uninstall() {
  confirm "Remove Azar Tunnel completely from this server?" n || return
  systemctl disable --now $SVC $SVC-watchdog.timer >/dev/null 2>&1
  [ "$(py get fw_lock 2>/dev/null)" = True ] && confirm "Disable the firewall lock (ufw) too?" y && ufw --force disable >/dev/null
  rm -f /etc/systemd/system/$SVC.service /etc/systemd/system/$SVC-watchdog.service /etc/systemd/system/$SVC-watchdog.timer
  systemctl daemon-reload
  confirm "Remove network tuning (BBR) too?" n && { rm -f "$SYSCTL_FILE"; sysctl --system >/dev/null 2>&1; }
  rm -rf "$BASE" "$ETC" "$LOGDIR" /run/azar
  rm -f "$BIN"
  ok "Azar Tunnel removed."; exit 0
}

update_core() { install_xray force && systemctl restart $SVC && ok "Restarted with Xray $(xray_ver "$XRAY")."; }

main_menu() {
  while true; do
    clear
    echo -e "${G}=============== Azar Tunnel v$AZAR_VERSION ===============${N}"
    if ! installed; then
      echo "  1) Install on IRAN server   (users + 3x-ui)"
      echo "  2) Install on FOREIGN server (traffic exit)"
      echo "  0) Exit"
      ask "Choice" ""
      case "$REPLY" in 1) install_iran; pause ;; 2) install_foreign; pause ;; 0) exit 0 ;; esac
      continue
    fi
    local r; r=$(role)
    echo -e "  Role: ${W}$r${N}   Service: $(systemctl is-active $SVC 2>/dev/null)"
    echo "  1) Status & tunnel test"
    if [ "$r" = iran ]; then
      echo "  2) Show pairing code"
      echo "  3) Edit settings"
      echo "  4) Speed test through tunnel"
      echo "  5) 3x-ui setup guide"
    else
      echo "  2) Iran servers (add / replace / remove)"
      echo "  3) Firewall lock / unlock"
    fi
    echo "  6) Logs"
    echo "  7) Restart tunnel"
    echo "  8) Network speed tuning (BBR)"
    echo "  9) Update Xray core"
    echo " 10) Uninstall"
    echo "  0) Exit"
    ask "Choice" ""
    case "$r:$REPLY" in
      *:1) status; pause ;;
      iran:2) show_code; pause ;;
      iran:3) edit_iran; pause ;;
      iran:4) speedtest; pause ;;
      iran:5) xui_guide; pause ;;
      foreign:2) peers_menu; pause ;;
      foreign:3) if [ "$(py get fw_lock)" = True ]; then confirm "Firewall is locked. Unlock it?" n && firewall_unlock; else firewall_lock; fi; pause ;;
      *:6) logs_menu; pause ;;
      *:7) systemctl restart $SVC && ok "Restarted."; pause ;;
      *:8) optimize; pause ;;
      *:9) update_core; pause ;;
      *:10) uninstall ;;
      *:0) exit 0 ;;
    esac
  done
}

case "${1:-}" in
  watchdog) watchdog ;;
  status) status ;;
  code) show_code ;;
  version) echo "Azar Tunnel v$AZAR_VERSION" ;;
  *) need_root; main_menu ;;
esac
