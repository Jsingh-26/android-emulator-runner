#!/usr/bin/env bash
# Tunnel for the Android emulator on a GitHub Actions runner (Linux, root via sudo).
# Every TCP connection from the user `emu` (who runs the emulator) is redirected to sing-box, which reads the host
# name (TLS SNI / HTTP Host) and sends it either through chisel SOCKS5 to the Vercel bom1 sandbox (Mumbai, the
# default) or, for static files in android/direct-hosts.txt, straight from the runner; hosts in
# android/block-hosts.txt (Google Play update downloads) are refused.
# DNS (UDP 53) goes to chisel's UDP forward, resolved from Mumbai. Anything else from `emu` is rejected, so with no
# tunnel the emulator has no network at all (fails closed; QUIC falls back to TCP).
# sing-box's local API (127.0.0.1:9090) lists live connections with bytes, for measuring (android/hosts.py).
# Usage: net.sh up <tunnel-url> <user:pass>   |   net.sh down
set -euo pipefail
CHISEL_VER=1.12.0
CHISEL_SHA=f3f180f1d93aa72cce4e6386f98cc06569a0146fbd65eb4423cf83e6434bcfe6
SB_VER=1.14.9
SB_SHA=24cadd90f6907ea0c5786a7dd61a3bfc1aa6b6fd0c4455fcf8737b57f6018f33
HERE="$(cd "$(dirname "$0")" && pwd)"

case "${1:-}" in
up)
  url="$2"; auth="$3"
  if ! command -v chisel >/dev/null; then
    curl -sSfL -o /tmp/chisel.gz "https://github.com/jpillora/chisel/releases/download/v${CHISEL_VER}/chisel_${CHISEL_VER}_linux_amd64.gz"
    echo "${CHISEL_SHA}  /tmp/chisel.gz" | sha256sum -c -
    gunzip -f /tmp/chisel.gz && sudo install -m 755 /tmp/chisel /usr/local/bin/chisel
  fi
  if ! command -v sing-box >/dev/null; then
    curl -sSfL -o /tmp/sb.tgz "https://github.com/SagerNet/sing-box/releases/download/v${SB_VER}/sing-box-${SB_VER}-linux-amd64.tar.gz"
    echo "${SB_SHA}  /tmp/sb.tgz" | sha256sum -c -
    tar -xzf /tmp/sb.tgz -C /tmp && sudo install -m 755 /tmp/sing-box-${SB_VER}-linux-amd64/sing-box /usr/local/bin/sing-box
  fi
  id emu >/dev/null 2>&1 || sudo useradd -m -G kvm emu
  # SOCKS5 on 1080, DNS on 5353/udp (resolved by 8.8.8.8 from the sandbox).
  nohup chisel client --auth "$auth" --keepalive 25s "$url" 127.0.0.1:1080:socks 127.0.0.1:5353:8.8.8.8:53/udp \
    > /tmp/chisel.log 2>&1 &
  echo $! > /tmp/chisel.pid
  hostlist() { python3 -c 'import json,sys,os; p=sys.argv[1]; L=[l.split("#")[0].strip() for l in open(p)] if os.path.exists(p) else []; print(json.dumps([h for h in L if h] or ["none.invalid"]))' "$1"; }
  direct=$(hostlist "$HERE/direct-hosts.txt"); block=$(hostlist "$HERE/block-hosts.txt")
  cat > /tmp/sb.json <<JSON
{ "log": { "level": "warn", "output": "/tmp/singbox.log" },
  "experimental": { "clash_api": { "external_controller": "127.0.0.1:9090" } },
  "inbounds": [ { "type": "redirect", "tag": "redir", "listen": "127.0.0.1", "listen_port": 12345 } ],
  "outbounds": [ { "type": "socks", "tag": "mumbai", "server": "127.0.0.1", "server_port": 1080, "version": "5" },
                 { "type": "direct", "tag": "direct" } ],
  "route": { "rules": [ { "action": "sniff", "timeout": "500ms" },
                        { "domain_suffix": $block, "action": "reject" },
                        { "domain_suffix": $direct, "outbound": "direct" } ],
             "final": "mumbai" } }
JSON
  sing-box check -c /tmp/sb.json
  sudo pkill -x sing-box || true
  sudo nohup sing-box run -c /tmp/sb.json > /tmp/singbox.out 2>&1 &
  sleep 1
  sudo iptables -t nat -A OUTPUT -m owner --uid-owner emu -p tcp ! -d 127.0.0.0/8 -j REDIRECT --to-ports 12345
  sudo iptables -t nat -A OUTPUT -m owner --uid-owner emu -p udp --dport 53 -j REDIRECT --to-ports 5353
  sudo sysctl -qw net.ipv4.conf.all.route_localnet=1
  sudo iptables -A OUTPUT -m owner --uid-owner emu -o lo -j ACCEPT
  sudo iptables -A OUTPUT -m owner --uid-owner emu -d 127.0.0.0/8 -j ACCEPT
  sudo iptables -A OUTPUT -m owner --uid-owner emu -j REJECT
  sudo ip6tables -A OUTPUT -m owner --uid-owner emu ! -o lo -j REJECT
  for i in $(seq 1 30); do
    curl -s --max-time 5 --socks5-hostname 127.0.0.1:1080 http://ip-api.com/json >/dev/null && { echo "tunnel up after ${i}s"; exit 0; }
    sleep 1
  done
  echo "tunnel did not come up"; cat /tmp/chisel.log; exit 1
  ;;
down)
  [ -f /tmp/chisel.pid ] && kill "$(cat /tmp/chisel.pid)" 2>/dev/null || true
  sudo pkill -x sing-box || true
  ;;
*) echo "usage: net.sh up <url> <user:pass> | down"; exit 2 ;;
esac
