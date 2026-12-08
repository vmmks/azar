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

AZAR_VERSION="1.2.0"
AZAR_REPO_RAW="${AZAR_REPO_RAW:-https://raw.githubusercontent.com/vmmks/azar/main/azar.sh}"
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
export LC_ALL=C.UTF-8
c256() { printf '\033[38;5;%sm' "$1"; }
R=$(c256 203); G=$(c256 114); Y=$(c256 221); B=$(c256 117); W='\033[1m'; N='\033[0m'
ACC=$(c256 208); ACC2=$(c256 214); GR=$(c256 245); DIM='\033[2m'
BOXW=$(( $(tput cols 2>/dev/null || echo 80) - 6 )); [ "$BOXW" -gt 46 ] && BOXW=46; [ "$BOXW" -lt 30 ] && BOXW=30

info() { echo -e "  ${B}›${N} $*"; }
ok()   { echo -e "  ${G}✔${N} $*"; }
warn() { echo -e "  ${Y}▲${N} $*"; }
err()  { echo -e "  ${R}✖${N} $*"; }
rep()  { local s="" i; for ((i = 0; i < $2; i++)); do s+="$1"; done; printf '%s' "$s"; }
line() { echo -e "  ${GR}$(rep ─ $BOXW)${N}"; }
pause(){ echo; read -rp "$(echo -e "  ${GR}Press Enter to continue…${N}")" _; }

banner() {
  local cols=(196 202 208 214 220 226) i=0 l
  echo
  while IFS= read -r l; do printf '  %s%s%b\n' "$(c256 "${cols[$i]}")" "$l" "$N"; i=$((i + 1)); done <<'EOF'
 █████╗ ███████╗ █████╗ ██████╗
██╔══██╗╚══███╔╝██╔══██╗██╔══██╗
███████║  ███╔╝ ███████║██████╔╝
██╔══██║ ███╔╝  ██╔══██║██╔══██╗
██║  ██║███████╗██║  ██║██║  ██║
╚═╝  ╚═╝╚══════╝╚═╝  ╚═╝╚═╝  ╚═╝
EOF
  echo -e "  ${GR}encrypted reverse tunnel  ·  REALITY  ·  v$AZAR_VERSION${N}"
}

vlen() { local p; p=$(printf '%b' "$1" | sed 's/\x1b\[[0-9;]*m//g'); echo "${#p}"; }
box_top() { echo -e "  ${GR}╭$(rep ─ $BOXW)╮${N}"; }
box_bot() { echo -e "  ${GR}╰$(rep ─ $BOXW)╯${N}"; }
box_row() { # box_row "text with colors"
  local pad=$((BOXW - 2 - $(vlen "$1"))); [ $pad -lt 0 ] && pad=0
  printf '  %b│%b %b%*s %b│%b\n' "$GR" "$N" "$1" "$pad" "" "$GR" "$N"
}
section() { echo; echo -e "  ${ACC}▍${N}${W}$1${N}"; }
item() { printf '    %b%3s%b  %b\n' "$ACC2" "$1" "$N" "$2"; }
kv() { printf '    %b%-16s%b %b\n' "$GR" "$1" "$N" "$2"; }
dot() { [ "$1" = active ] && echo -e "${G}●${N} active" || echo -e "${R}●${N} ${1:-stopped}"; }

STEP=0; STEPS=0
step() { STEP=$((STEP + 1)); echo; echo -e "  ${ACC}[$STEP/$STEPS]${N} ${W}$1${N}"; [ -n "$2" ] && echo -e "        ${GR}$2${N}"; }

spin() { # spin "message" command...   (runs command, shows a spinner)
  local msg="$1"; shift
  "$@" & local pid=$! f='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' i=0
  while kill -0 "$pid" 2>/dev/null; do
    printf '\r  %b%s%b %s' "$ACC" "${f:$((i % 10)):1}" "$N" "$msg" >&2; i=$((i + 1)); sleep 0.1
  done
  wait "$pid"; local rc=$?
  printf '\r\033[K' >&2; return $rc
}

ask() { # ask "Question" default -> REPLY
  local q="$1" d="$2" a
  if [ -n "$d" ]; then read -rp "$(echo -e "  ${ACC}❯${N} ${W}$q${N} ${GR}[$d]${N} ")" a || { echo; exit 0; }; REPLY="${a:-$d}"
  else read -rp "$(echo -e "  ${ACC}❯${N} ${W}$q${N} ")" a || { echo; exit 0; }; REPLY="$a"; fi
}
confirm() { # confirm "Question" y|n
  local d="${2:-y}" a
  read -rp "$(echo -e "  ${ACC}❯${N} ${W}$1${N} ${GR}[$( [ "$d" = y ] && echo Y/n || echo y/N)]${N} ")" a || { echo; exit 0; }
  a="${a:-$d}"; [[ "$a" =~ ^[Yy] ]]
}

ensure_user() { id -u azar >/dev/null 2>&1 || useradd -r -M -d /nonexistent -s /usr/sbin/nologin azar 2>/dev/null; }
fix_perms() { ensure_user; chown root:azar "$ETC" 2>/dev/null; chmod 750 "$ETC"; [ -f "$STATE" ] && chmod 600 "$STATE"; }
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

def migrate(s):
    # v1.0/v1.1 Iran state had one tunnel at top level -> move it into "tunnels" (same IDs, old code stays valid)
    if s.get("role") == "iran" and "tunnels" not in s:
        s["tunnels"] = [{"tid": s.pop("tid", secrets.token_hex(3)), "name": "foreign1",
                         "uuids": s.pop("uuids", []), "fwd": s.pop("fwd", str(uuid.uuid4())),
                         "pin": int(s.get("socks", 10808)) + 1}]
    return s
def load():
    try:
        with open(STATE) as f: return migrate(json.load(f))
    except Exception: return {}
def save(s):
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f: json.dump(s, f, indent=1)
    os.chmod(tmp, 0o600); os.replace(tmp, STATE)
def env(k, d=""): return os.environ.get(k, d)

def ensure_uuids(s):
    need = len(s["ips"]) * int(s["conns"])
    for t in s.get("tunnels", []):
        u = t.get("uuids", [])
        while len(u) < need: u.append(str(uuid.uuid4()))
        t["uuids"] = u[:need]

def new_tunnel(s, name, pin):
    t = {"tid": secrets.token_hex(3), "name": name, "uuids": [], "fwd": str(uuid.uuid4()), "pin": int(pin)}
    s.setdefault("tunnels", []).append(t); ensure_uuids(s); return t

def find(s, key):
    ts = s.get("tunnels", [])
    if str(key).isdigit() and 1 <= int(key) <= len(ts): return ts[int(key) - 1]
    for t in ts:
        if t["tid"] == key: return t
    raise SystemExit("no such tunnel")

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
    panel = int(s.get("panel") or 0)
    clients, fwd_emails = [], []
    inbounds, rules = [], []
    for t in s.get("tunnels", []):
        for i, u in enumerate(t["uuids"]):
            c = {"id": u, "email": "%s-r%d@azar" % (t["tid"], i + 1), "reverse": {"tag": "rev-" + t["tid"]}}
            if vision: c["flow"] = "xtls-rprx-vision"
            clients.append(c)
        if panel:
            e = "%s-fwd@azar" % t["tid"]; fwd_emails.append(e)
            c = {"id": t["fwd"], "email": e}
            if vision: c["flow"] = "xtls-rprx-vision"
            clients.append(c)
        if int(t.get("pin") or 0):
            inbounds.append({"tag": "pin-" + t["tid"], "listen": "127.0.0.1", "port": int(t["pin"]),
                             "protocol": "socks", "settings": {"udp": True, "ip": "127.0.0.1"}})
            rules.append({"type": "field", "inboundTag": ["pin-" + t["tid"]], "outboundTag": "rev-" + t["tid"]})
    inbounds = [
        {"tag": "azar-in", "listen": "0.0.0.0", "port": int(s["port"]), "protocol": "vless",
         "settings": {"clients": clients, "decryption": "none"}, "streamSettings": server_stream(s)},
        {"tag": "azar-socks", "listen": "127.0.0.1", "port": int(s["socks"]), "protocol": "socks",
         "settings": {"udp": True, "ip": "127.0.0.1"}},
    ] + inbounds
    outbounds = [{"tag": "block", "protocol": "blackhole"}]
    head = []
    if panel and fwd_emails:
        outbounds.append({"tag": "panel", "protocol": "freedom", "settings": {"finalRules": [
            {"action": "allow", "network": "tcp", "ip": ["127.0.0.1"], "port": str(panel)},
            {"action": "block"}]}})
        head.append({"type": "field", "inboundTag": ["azar-in"], "user": fwd_emails, "outboundTag": "panel"})
    rules = head + [{"type": "field", "inboundTag": ["azar-in"], "outboundTag": "block"},
                    {"type": "field", "inboundTag": ["azar-socks"], "balancerTag": "pool"}] + rules
    return {"log": {"loglevel": "warning", "access": "none"}, "inbounds": inbounds, "outbounds": outbounds,
            "routing": {"balancers": [{"tag": "pool", "selector": ["rev-"], "strategy": {"type": "random"}}],
                        "rules": rules}}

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
        if int(p.get("panel") or 0) and int(p.get("local_panel") or 0) and p.get("fwd"):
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

def make_code(s, t):
    d = {"v": 2, "tid": t["tid"], "name": "%s/%s" % (s.get("name", "iran"), t["name"]), "ips": s["ips"],
         "port": int(s["port"]), "net": s["net"], "path": s.get("path", ""), "sni": s["sni"], "pbk": s["pub"],
         "sid": s["sid"], "conns": int(s["conns"]), "uuids": t["uuids"], "fwd": t["fwd"],
         "panel": int(s.get("panel") or 0)}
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
elif cmd == "migrate":
    save(s)
elif cmd == "new-iran":
    s = {"role": "iran", "name": env("NAME", "iran"),
         "ips": [x.strip() for x in env("IPS").split(",") if x.strip()], "port": int(env("PORT")),
         "net": env("NET"), "path": "/" + secrets.token_hex(6), "sni": env("SNI"),
         "priv": env("PRIV"), "pub": env("PUB"), "sid": env("SID"), "conns": int(env("CONNS")),
         "socks": int(env("SOCKS")), "panel": int(env("PANEL") or 0), "tunnels": []}
    new_tunnel(s, env("TNAME", "foreign1"), env("PIN", int(env("SOCKS")) + 1)); save(s)
elif cmd == "new-foreign":
    save({"role": "foreign", "peers": [], "fw_lock": False})
elif cmd == "set":
    try: val = json.loads(a[1])
    except Exception: val = a[1]
    if a[0] == "ips": val = [x.strip() for x in str(a[1]).split(",") if x.strip()]
    s[a[0]] = val
    if a[0] == "regen":
        s.pop("regen")
        for t in s.get("tunnels", []): t["uuids"] = []; t["fwd"] = str(uuid.uuid4())
    if s.get("role") == "iran": ensure_uuids(s)
    save(s)
elif cmd == "tunnels":   # n|tid|name|pin
    for i, t in enumerate(s.get("tunnels", [])): print("%d|%s|%s|%s" % (i + 1, t["tid"], t["name"], t.get("pin", 0)))
elif cmd == "pins":
    print(" ".join(str(t.get("pin", 0)) for t in s.get("tunnels", [])))
elif cmd == "add-tunnel":
    t = new_tunnel(s, a[0], a[1]); save(s); print(t["tid"])
elif cmd == "del-tunnel":
    t = find(s, a[0]); s["tunnels"].remove(t); save(s)
elif cmd == "rename-tunnel":
    find(s, a[0])["name"] = a[1]; save(s)
elif cmd == "code":
    if s.get("role") != "iran": sys.exit(1)
    ts = [find(s, a[0])] if a else s.get("tunnels", [])
    for t in ts: print("%s|%s" % (t["name"], make_code(s, t)))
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
  if spin "Downloading Xray core…" curl -fsL --connect-timeout 15 -m 600 -o "$tmp/x.zip" "$url" && unzip -oq "$tmp/x.zip" -d "$tmp/x" 2>/dev/null \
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
      echo "    Upload Xray-linux-$a.zip (from github.com/XTLS/Xray-core/releases) to this server,"
      echo "    for example: scp Xray-linux-$a.zip root@THIS_SERVER:/root/"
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
    curl -fsSL --connect-timeout 15 "$AZAR_REPO_RAW?t=$(date +%s)" -o "$BIN.tmp" 2>/dev/null && grep -q AZAR_VERSION "$BIN.tmp" \
      && install -m 755 "$BIN.tmp" "$BIN"; rm -f "$BIN.tmp"
  fi
  [ -x "$BIN" ] && ok "Menu command installed — type ${W}azar${N} any time to open this menu" || warn "Could not install the 'azar' command (run the script again to open the menu)."
}

write_units() {
  cat > /etc/systemd/system/$SVC.service <<EOF
[Unit]
Description=Azar Tunnel ($(role))
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=azar
Group=azar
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
  local nc="$ETC/config.next.json"
  py gen "$nc" || { err "Config generation failed."; return 1; }
  local out; out=$("$XRAY" run -test -c "$nc" 2>&1)
  if ! echo "$out" | grep -q "Configuration OK"; then
    err "Xray rejected the config:"; echo "$out" | tail -5; rm -f "$nc"; return 1
  fi
  mv -f "$nc" "$CONF"; chown root:azar "$CONF"; chmod 640 "$CONF"
  systemctl enable "$SVC" >/dev/null 2>&1
  systemctl restart "$SVC"; sleep 2
  if systemctl is-active --quiet "$SVC"; then ok "Azar service is running."; echo "$AZAR_VERSION" > "$ETC/version"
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
  local good=() d ms
  for d in $SNI_CANDIDATES; do
    printf '    %b·%b %s' "$GR" "$N" "$d"
    if ms=$(sni_ok "$d"); then good+=("$ms $d"); printf '\r\033[K    %b✔%b %-22s %b%sms%b\n' "$G" "$N" "$d" "$GR" "$ms" "$N"
    else printf '\r\033[K    %b✖ %-22s unavailable%b\n' "$GR" "$d" "$N"; fi
  done
  local sorted=(); [ ${#good[@]} -gt 0 ] && mapfile -t sorted < <(printf '%s\n' "${good[@]}" | sort -n | awk '{print $2}')
  echo
  if [ ${#sorted[@]} -gt 0 ]; then
    echo; local i=1; for d in "${sorted[@]:0:6}"; do item "$i" "$d"; i=$((i+1)); done
    item c "Enter my own domain"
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
  item 1 "RAW + REALITY + Vision   ${G}fastest · recommended${N}"
  item 2 "XHTTP + REALITY          ${GR}harder to throttle · a bit slower${N}"
  ask "Transport" "${1:-1}"
  [ "$REPLY" = 2 ] && NET=xhttp || NET=raw
}

ask_conns() {
  while true; do
    ask "Connections per Iran IP (1-8)" "${1:-2}"
    [[ "$REPLY" =~ ^[1-8]$ ]] && { CONNS=$REPLY; return; }; warn "Enter 1-8."
  done
}

ask_ips() {
  while true; do
    ask "Iran IP(s), comma separated" "$1"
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

show_code() { # show_code [tunnel-number]
  section "PAIRING CODE"
  echo -e "    ${GR}Paste on the FOREIGN server. Keep private: it holds the tunnel keys.${N}"
  local name code
  while IFS='|' read -r name code; do
    [ -z "$code" ] && continue
    echo; echo -e "  ${ACC2}▸${N} ${W}$name${N}"; echo "$code"
  done < <(py code $1)
  echo
}

next_pin() { # first free local port after the pool SOCKS port
  local p; p=$(( $(py get socks) + 1 )); local used; used=" $(py pins) "
  while [[ "$used" == *" $p "* ]] || port_busy "$p"; do p=$((p + 1)); done; echo "$p"
}

tunnel_ok() { # tunnel_ok PORT -> 0 if traffic passes through that local SOCKS port
  [ "$(curl -s --noproxy '' -m 6 -o /dev/null -w '%{http_code}' -x socks5h://127.0.0.1:"$1" http://www.gstatic.com/generate_204)" = 204 ]
}

tunnels_list() { # Iran: list tunnels with live state
  local n tid name pin
  while IFS='|' read -r n tid name pin; do
    [ -z "$n" ] && continue
    printf '  %b⠿%b checking %s…' "$ACC" "$N" "$name" >&2
    if tunnel_ok "$pin"; then st="${G}● connected${N}"; else st="${R}● no foreign link${N}"; fi
    printf '\r\033[K' >&2
    echo -e "    ${ACC2}$n${N}  ${W}$name${N}  $st"
    echo -e "       ${GR}id $tid · pinned SOCKS 127.0.0.1:$pin${N}"
  done < <(py tunnels)
}

tunnels_menu() { # Iran: foreign servers (tunnels)
  section "TUNNELS · FOREIGN SERVERS"
  echo -e "    ${GR}All tunnels share the pool SOCKS port $(py get socks) (balanced + auto failover).${N}"
  echo; tunnels_list
  section "MANAGE"
  item 1 "Add a foreign server  ${GR}(new tunnel + code)${N}"
  item 2 "Show a tunnel's code"
  item 3 "Delete a tunnel"
  item 4 "Rename a tunnel"
  item 0 "Back"
  echo; ask "Choice" 0
  case "$REPLY" in
    1) local cnt; cnt=$(py tunnels | grep -c .)
       ask "Name for the new foreign server" "foreign$((cnt + 1))"; local nm="${REPLY// /_}"
       py add-tunnel "$nm" "$(next_pin)" >/dev/null && apply_config && { ok "Tunnel ${W}$nm${N} added."; show_code "$((cnt + 1))"; } ;;
    2) ask "Tunnel number" 1; py code "$REPLY" >/dev/null 2>&1 && show_code "$REPLY" || err "No such tunnel." ;;
    3) ask "Tunnel number to delete" ""; local d="$REPLY"
       local nm; nm=$(py tunnels | awk -F'|' -v n="$d" '$1==n{print $3}')
       [ -z "$nm" ] && { err "No such tunnel."; return; }
       confirm "Delete tunnel ${nm}? That foreign server loses access immediately." n || return
       py del-tunnel "$d" && apply_config && ok "Tunnel ${W}$nm${N} deleted."
       [ "$(py tunnels | grep -c .)" = 0 ] && warn "No tunnels left: add a foreign server to carry traffic again." ;;
    4) ask "Tunnel number" 1; local r="$REPLY"; ask "New name" ""; [ -n "$REPLY" ] && py rename-tunnel "$r" "${REPLY// /_}" && ok "Renamed. (Shows on the foreign side after you re-paste its code.)" ;;
  esac
}

xui_guide() {
  local sp; sp=$(py get socks)
  section "CONNECT 3X-UI TO THE TUNNEL"
  item 1 "Panel › Xray Configs › Outbounds › Add Outbound"
  echo -e "         ${GR}Protocol${N} socks  ${GR}Tag${N} azar  ${GR}Address${N} 127.0.0.1  ${GR}Port${N} $sp"
  item 2 "Make ${W}azar${N} the FIRST outbound (default route)"
  item 3 "Rule: geoip:ir + geosite:ir → direct  ${GR}(recommended)${N}"
  item 4 "Save, then Restart Xray in the panel"
  echo
  echo -e "    ${GR}Outbound JSON:${N}"
  echo "    {\"tag\":\"azar\",\"protocol\":\"socks\",\"settings\":{\"servers\":[{\"address\":\"127.0.0.1\",\"port\":$sp}]}}"
  echo
  echo -e "    ${W}Port $sp${N} = pool: all foreign servers, balanced, auto failover."
  echo -e "    ${GR}To send some inbounds through ONE foreign server only, add another socks"
  echo -e "    outbound with that tunnel's pinned port and route those inbounds to it:${N}"
  local n tid name pin
  while IFS='|' read -r n tid name pin; do [ -n "$n" ] && echo -e "      ${ACC2}·${N} $name  ${GR}→${N} 127.0.0.1:${W}$pin${N}"; done < <(py tunnels)
}

# ----------------------------------------------------------- install --
install_iran() {
  need_root; install_deps; install_xray || return 1
  section "INSTALL · IRAN SERVER"
  STEP=0; STEPS=8
  local dip; dip=$(detect_ip)
  step "Iran IP(s)" "The foreign server connects to these. 2+ IPs = automatic failover."
  ask_ips "$dip"
  local dp=443; port_busy 443 && dp=8443
  step "Tunnel port" "443 looks the most like normal HTTPS."
  ask_port "Port" "$dp"; local TPORT=$PORT_OUT
  step "Transport"
  ask_transport 1
  step "Parallel connections" "Per Iran IP. More = smoother under load."
  ask_conns 2
  step "Camouflage domain" "Testing Iranian sites from this server (TLS 1.3 required)…"
  choose_sni
  step "Local SOCKS port" "3x-ui sends user traffic into the tunnel through this (127.0.0.1 only)."
  ask_port "Port" 10808; local SOCKS=$PORT_OUT
  local PANEL
  step "3x-ui web panel port" "The port you open your 3x-ui panel with in the browser. Your bots on the foreign server reach the panel through the tunnel. 0 = skip."
  ask "Panel port" "$(detect_xui_port)"; PANEL="$REPLY"
  is_port "$PANEL" || PANEL=0
  step "Name"
  ask "Name for this Iran server" "iran1"; local NAME="$REPLY"
  echo

  local kp; kp=$("$XRAY" x25519)
  local PRIV PUB
  PRIV=$(echo "$kp" | awk -F': ' 'NR==1{print $2}'); PUB=$(echo "$kp" | awk -F': ' 'NR==2{print $2}')
  [ -n "$PRIV" ] && [ -n "$PUB" ] || { err "Key generation failed."; return 1; }
  mkdir -p "$ETC"; fix_perms
  IPS="$IPS" PORT="$TPORT" NET="$NET" SNI="$SNI" PRIV="$PRIV" PUB="$PUB" SID="$(openssl rand -hex 8)" \
    CONNS="$CONNS" SOCKS="$SOCKS" PANEL="$PANEL" NAME="$NAME" TNAME=foreign1 PIN=$((SOCKS + 1)) py new-iran || { err "Saving settings failed."; return 1; }

  self_install; write_units
  finish_iran
}

finish_iran() {
  apply_config || return 1
  confirm "Enable BBR + network speed tuning?" y && optimize
  enable_watchdog
  local TPORT; TPORT=$(py get port)
  echo; ok "${W}Iran side is ready.${N}"
  show_code
  xui_guide
  echo; warn "If a firewall is active here, allow TCP port $TPORT."
  echo -e "  ${GR}Open the menu any time:${N} ${W}azar${N}"
}

read_code() {
  while true; do
    echo -e "  ${ACC}❯${N} ${W}Paste the pairing code from the Iran server${N} ${GR}(azar://…)${N}"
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
  ok "Iran server ${W}$name${N}  ${GR}·${N} $ips:$port ${GR}·${N} $net"
  local LP=0
  if [ "$panel" != 0 ]; then
    local existing; existing=$(py peers | awk -F'|' -v t="$tid" '$2==t{print $8}')
    KEEP_PORT="$existing"
    echo -e "    ${GR}Local port on THIS server that leads to the Iran 3x-ui panel (bots use 127.0.0.1:PORT).${N}"
    ask_port "Panel port here" "${existing:-$panel}"
    LP=$PORT_OUT; KEEP_PORT=""
  fi
  py add-peer "$CODE" "$LP" || { err "Could not save."; return 1; }
  apply_config || return 1
  wait_connected "$ips" "$port"
  [ "$LP" != 0 ] && echo -e "Bots on this server can reach the Iran panel at: ${W}127.0.0.1:$LP${N}"
}

wait_connected() { # ips port
  local i n f='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  for i in $(seq 1 100); do
    n=$(conn_count_to "$1" "$2"); [ "$n" -gt 0 ] && { printf '\r\033[K'; ok "Connected — ${W}$n${N} tunnel connection(s) up"; return 0; }
    printf '\r  %b%s%b Waiting for the tunnel to connect… %ss' "$ACC" "${f:$((i % 10)):1}" "$N" "$((i / 5))"; sleep 0.2
  done; printf '\r\033[K'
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
  section "FIREWALL LOCK"
  echo -e "    Block ALL incoming connections except SSH ${W}($sshp)${N}."
  echo -e "    ${GR}Azar needs no open port here: it connects out to Iran.${N}"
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
  section "INSTALL · FOREIGN SERVER"
  mkdir -p "$ETC"; fix_perms
  [ -f "$STATE" ] && [ "$(role)" = foreign ] || py new-foreign
  self_install; write_units
  add_peer_flow || return 1
  confirm "Enable BBR + network speed tuning?" y && optimize
  enable_watchdog
  firewall_lock
  echo; ok "${W}Foreign side is ready.${N}"
  echo -e "  ${GR}Open the menu any time:${N} ${W}azar${N}"
}

# -------------------------------------------------------------- menu --
status() {
  local st; st=$(systemctl is-active $SVC 2>/dev/null)
  section "STATUS"
  kv "Role" "${W}$(role)${N}"
  kv "Service" "$(dot "$st")"
  kv "Xray core" "$(xray_ver "$XRAY")"
  if [ "$(role)" = iran ]; then
    local port socks; port=$(py get port); socks=$(py get socks)
    kv "Iran IP(s)" "$(py get ips)"
    kv "Port" "$port"
    kv "Transport" "$(py get net)  ${GR}·${N}  $(py get conns) per IP"
    kv "Camouflage" "$(py get sni)"
    kv "Connections" "${W}$(ss -tnH state established "( sport = :$port )" 2>/dev/null | wc -l)${N} established"
    spin "Testing through the tunnel…" curl -s --noproxy '' -m 10 -o /tmp/azar.t -w '%{http_code} %{time_total}' \
      -x socks5h://127.0.0.1:$socks http://www.gstatic.com/generate_204 > /tmp/azar.r
    local r; r=$(cat /tmp/azar.r 2>/dev/null); rm -f /tmp/azar.r /tmp/azar.t
    if [ "${r%% *}" = 204 ]; then
      kv "Pool" "${G}● working${N}  ${GR}latency ${r##* }s${N}"
      local eip; eip=$(curl -s --noproxy '' -m 10 -x socks5h://127.0.0.1:$socks https://api.ipify.org)
      kv "Exit IP" "${eip:-?}"
    else kv "Pool" "${R}● not working${N}  ${GR}(no foreign server linked)${N}"; fi
    section "TUNNELS"
    tunnels_list
  else
    kv "Firewall lock" "$( [ "$(py get fw_lock)" = True ] && echo -e "${G}on${N}" || echo -e "${GR}off${N}")"
    section "TUNNELS · IRAN SERVERS"
    local p tid name ips port net conns lp up
    while IFS='|' read -r p tid name ips port net conns lp; do
      [ -z "$p" ] && continue
      up=$(conn_count_to "$ips" "$port")
      echo -e "    ${ACC2}$p${N}  ${W}$name${N}  $( [ "$up" -gt 0 ] && echo -e "${G}● $up TCP link(s)${N}" || echo -e "${R}● no link${N}")"
      echo -e "       ${GR}$ips:$port · $net · x$conns$( [ "$lp" != 0 ] && echo " · panel 127.0.0.1:$lp")${N}"
    done < <(py peers)
  fi
}

speedtest() {
  [ "$(role)" = iran ] || { warn "Run the speed test on the Iran server."; return; }
  local socks; socks=$(py get socks)
  section "SPEED TEST"
  spin "Downloading 25 MB through the tunnel…" curl -s --noproxy '' -m 120 -o /dev/null -w '%{speed_download}' \
    -x socks5h://127.0.0.1:$socks "https://speed.cloudflare.com/__down?bytes=25000000" > /tmp/azar.s
  local r; r=$(cat /tmp/azar.s 2>/dev/null); rm -f /tmp/azar.s
  awk -v b="${r:-0}" -v g="$G" -v w="$W" -v n="$N" -v rr="$R" 'BEGIN{
    if (b>0) printf "    %s%s%.1f Mbit/s%s\n", g, w, b*8/1000000, n; else printf "    %sSpeed test failed.%s\n", rr, n }'
}

logs_menu() {
  section "LOGS"
  item 1 "Last 80 lines"; item 2 "Live  ${GR}(Ctrl+C to stop)${N}"; item 3 "Watchdog log"
  echo; ask "Choice" 1
  case "$REPLY" in
    2) journalctl -u $SVC -f ;;
    3) tail -n 50 "$LOGDIR/watchdog.log" 2>/dev/null || echo "    (empty)" ;;
    *) journalctl -u $SVC -n 80 --no-pager ;;
  esac
}

edit_iran() {
  section "EDIT SETTINGS"
  item 1 "Iran IPs              ${GR}$(py get ips)${N}"
  item 2 "Tunnel port           ${GR}$(py get port)${N}"
  item 3 "Transport             ${GR}$(py get net)${N}"
  item 4 "Connections per IP    ${GR}$(py get conns)${N}"
  item 5 "Camouflage domain     ${GR}$(py get sni)${N}"
  item 6 "3x-ui panel port      ${GR}$(py get panel)${N}"
  item 7 "Local SOCKS port      ${GR}$(py get socks)${N}"
  item 8 "New keys + IDs        ${GR}new code${N}"
  item 0 "Back"
  echo; ask "Choice" 0
  local ch="$REPLY"
  case "$ch" in
    1) ask_ips "$(py get ips)"; py set ips "$IPS" ;;
    2) KEEP_PORT=$(py get port); ask_port "Tunnel port" "$KEEP_PORT"; KEEP_PORT=""; py set port "$PORT_OUT" ;;
    3) ask_transport "$( [ "$(py get net)" = xhttp ] && echo 2 || echo 1)"; py set net "$NET" ;;
    4) ask_conns "$(py get conns)"; py set conns "$CONNS" ;;
    5) choose_sni; py set sni "$SNI" ;;
    6) ask "3x-ui web panel port (0 = none)" "$(py get panel)"; is_port "$REPLY" || REPLY=0; py set panel "$REPLY" ;;
    7) KEEP_PORT=$(py get socks); ask_port "Local SOCKS port" "$KEEP_PORT"; KEEP_PORT=""; py set socks "$PORT_OUT"; warn "Update the 3x-ui outbound port too." ;;
    8) local kp; kp=$("$XRAY" x25519)
       py set priv "$(echo "$kp" | awk -F': ' 'NR==1{print $2}')"; py set pub "$(echo "$kp" | awk -F': ' 'NR==2{print $2}')"
       py set sid "$(openssl rand -hex 8)"; py set regen 1 ;;
    *) return ;;
  esac
  apply_config && { [ "$ch" = 7 ] && return 0
    warn "Shared settings changed: EVERY foreign server needs its NEW code (foreign menu › 2 › 1)."; show_code; }
}

peers_menu() {
  status
  section "MANAGE"
  item 1 "Add / update a tunnel  ${GR}(paste an Iran code)${N}"
  item 2 "Delete a tunnel"
  item 0 "Back"
  echo; ask "Choice" 0
  case "$REPLY" in
    1) add_peer_flow ;;
    2) ask "Tunnel number to delete" ""; local d="$REPLY"
       local nm; nm=$(py peers | awk -F'|' -v n="$d" '$1==n{print $3}')
       [ -z "$nm" ] && { err "No such tunnel."; return; }
       confirm "Delete tunnel to ${nm}?" n && py del-peer "$d" && apply_config && ok "Tunnel ${W}$nm${N} deleted." ;;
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
  rm -f "$BIN"; userdel azar 2>/dev/null
  ok "Azar Tunnel removed."; exit 0
}

update_core() { install_xray force && systemctl restart $SVC && ok "Restarted with Xray $(xray_ver "$XRAY")."; }

header() {
  local r st t; r=$(role); st=$(systemctl is-active $SVC 2>/dev/null)
  box_top
  if [ "$r" = iran ]; then
    box_row "$(dot "$st")   ${W}IRAN${N} ${GR}· portal${N}"
    t="$(py tunnels | grep -c .) tunnel(s) · $(py get ips):$(py get port) · $(py get net) · $(py get sni)"
  else
    box_row "$(dot "$st")   ${W}FOREIGN${N} ${GR}· exit${N}"
    t="$(py peers | grep -c .) tunnel(s) · firewall $( [ "$(py get fw_lock)" = True ] && echo on || echo off)"
  fi
  box_row "${GR}${t:0:$((BOXW - 2))}${N}"
  box_bot
}

upgrade_existing() { # bring an older install up to this version (state, service, config)
  installed && [ -f "$CONF" ] || return 0
  [ "$(cat "$ETC/version" 2>/dev/null)" = "$AZAR_VERSION" ] && return 0
  info "Upgrading this install to v$AZAR_VERSION…"
  local src; src=$(readlink -f "$0" 2>/dev/null); [ "$src" = "$BIN" ] || self_install >/dev/null
  py migrate; write_units; fix_perms
  apply_config >/dev/null && ok "Upgraded to v$AZAR_VERSION."
  sleep 1
}

update_self() { # download the newest azar.sh from GitHub and apply it
  section "UPDATE FROM GITHUB"
  local tmp; tmp=$(mktemp)
  spin "Checking GitHub…" curl -fsSL --connect-timeout 15 -m 90 "$AZAR_REPO_RAW?t=$(date +%s)" -o "$tmp" \
    || { err "Could not reach GitHub from this server."; rm -f "$tmp"; return 1; }
  if ! grep -q '^AZAR_VERSION=' "$tmp" || ! bash -n "$tmp" 2>/dev/null; then err "Downloaded file is not a valid Azar script."; rm -f "$tmp"; return 1; fi
  local nv; nv=$(grep -m1 '^AZAR_VERSION=' "$tmp" | cut -d'"' -f2)
  kv "Installed" "v$AZAR_VERSION"; kv "On GitHub" "v$nv"
  if [ "$nv" = "$AZAR_VERSION" ]; then ok "Already up to date."; rm -f "$tmp"; return 0; fi
  confirm "Update to v$nv now?" y || { rm -f "$tmp"; return 0; }
  install -m 755 "$tmp" "$BIN"; rm -f "$tmp"
  ok "Downloaded v$nv. Applying…"; sleep 1
  exec "$BIN"
}

main_menu() {
  upgrade_existing
  while true; do
    clear; banner; echo
    if installed && [ ! -f "$CONF" ]; then
      warn "The previous install did not finish. Finishing it now with the saved settings…"
      self_install; write_units
      if [ "$(role)" = iran ]; then finish_iran
      elif [ -n "$(py peers)" ]; then
        apply_config && { confirm "Enable BBR + network speed tuning?" y && optimize; enable_watchdog; firewall_lock; }
      else rm -f "$STATE"; fi
      pause; continue
    fi
    if ! installed; then
      section "INSTALL"
      item 1 "Iran server      ${GR}users + 3x-ui live here${N}"
      item 2 "Foreign server   ${GR}traffic exits here${N}"
      item 0 "Exit"
      echo; ask "Choice" ""
      case "$REPLY" in 1) install_iran; pause ;; 2) install_foreign; pause ;; 0) echo; exit 0 ;; esac
      continue
    fi
    local r; r=$(role)
    header
    section "TUNNEL"
    item 1 "Status & tunnel test"
    if [ "$r" = iran ]; then
      item 2 "Tunnels  ${GR}foreign servers · add · delete · codes${N}"
      item 3 "Edit settings"
      item 4 "Speed test"
      item 5 "3x-ui setup guide"
    else
      item 2 "Tunnels  ${GR}Iran servers · add · delete${N}"
      item 3 "Firewall lock / unlock"
    fi
    section "SYSTEM"
    item 6 "Logs"
    item 7 "Restart tunnel"
    item 8 "Network speed tuning  ${GR}BBR${N}"
    item 9 "Update Azar  ${GR}from GitHub${N}"
    item 10 "Update Xray core"
    item 11 "Uninstall everything"
    item 0 "Exit"
    echo; ask "Choice" ""
    case "$r:$REPLY" in
      *:1) status; pause ;;
      iran:2) tunnels_menu; pause ;;
      iran:3) edit_iran; pause ;;
      iran:4) speedtest; pause ;;
      iran:5) xui_guide; pause ;;
      foreign:2) peers_menu; pause ;;
      foreign:3) if [ "$(py get fw_lock)" = True ]; then confirm "Firewall is locked. Unlock it?" n && firewall_unlock; else firewall_lock; fi; pause ;;
      *:6) logs_menu; pause ;;
      *:7) spin "Restarting…" systemctl restart $SVC && ok "Restarted."; pause ;;
      *:8) optimize; pause ;;
      *:9) update_self; pause ;;
      *:10) update_core; pause ;;
      *:11) uninstall ;;
      *:0) echo; exit 0 ;;
    esac
  done
}

case "${1:-}" in
  watchdog) watchdog ;;
  status) need_root; status ;;
  code) need_root; show_code "$2" ;;
  update) need_root; update_self ;;
  version|-v) echo "Azar Tunnel v$AZAR_VERSION" ;;
  *) need_root; main_menu ;;
esac
