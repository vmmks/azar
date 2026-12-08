# Azar Tunnel

Encrypted reverse tunnel between an Iran server and foreign server(s), built on
Xray **VLESS Reverse Proxy + REALITY**. The foreign server opens no ports: it
connects to the Iran server, and users' traffic exits abroad.

## Install / open the menu

Run on each server (Ubuntu, as root):

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vmmks/azar/main/azar.sh)
```

1. On the **Iran** server choose *Iran server*. Copy the `azar://` pairing code.
2. On the **foreign** server choose *Foreign server* and paste the code.
3. In 3x-ui add a `socks` outbound to `127.0.0.1:10808` and make it the default.

After installing, type `azar` any time to open the menu, or `azar update` to
update from GitHub.

## Layouts

- 1 Iran ↔ 1 foreign
- 1 Iran → many foreign: *Tunnels › Add a foreign server* (one code per server).
  Port 10808 balances across all of them with instant failover; each tunnel also
  has its own pinned SOCKS port.
- many Iran → 1 foreign: paste each Iran server's code on the foreign server.

## Features

REALITY camouflage with a real Iranian site · RAW+Vision or XHTTP transport ·
parallel connections and multiple Iran IPs · 3x-ui panel reachable from the
foreign server through the tunnel (for bots) · watchdog · BBR tuning · firewall
lock on the foreign server · per-tunnel delete · self-update from GitHub.
