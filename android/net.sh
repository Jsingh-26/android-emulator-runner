#!/usr/bin/env bash
# Tunnel for the Android emulator on a GitHub Actions runner (Linux, root via sudo).
# Every TCP connection from the user `emu` (who runs the emulator) goes through redsocks -> chisel SOCKS5 -> the
# Vercel bom1 sandbox; its DNS (UDP 53) goes to chisel's UDP forward, resolved from Mumbai. Anything else from `emu`
# is rejected, so with no tunnel the emulator has no network at all (fails closed; QUIC falls back to TCP).
# Usage: net.sh up <tunnel-url> <user:pass>   |   net.sh down
set -euo pipefail
CHISEL_VER=1.12.0
CHISEL_SHA=f3f180f1d93aa72cce4e6386f98cc06569a0146fbd65eb4423cf83e6434bcfe6

case "${1:-}" in
up)
  url="$2"; auth="$3"
  if ! command -v chisel >/dev/null; then
    curl -sSfL -o /tmp/chisel.gz "https://github.com/jpillora/chisel/releases/download/v${CHISEL_VER}/chisel_${CHISEL_VER}_linux_amd64.gz"
    echo "${CHISEL_SHA}  /tmp/chisel.gz" | sha256sum -c -
    gunzip -f /tmp/chisel.gz && sudo install -m 755 /tmp/chisel /usr/local/bin/chisel
  fi
  command -v redsocks >/dev/null || sudo apt-get install -y -qq redsocks >/dev/null
  id emu >/dev/null 2>&1 || sudo useradd -m -G kvm emu
  # SOCKS5 on 1080, DNS on 5353/udp (resolved by 8.8.8.8 from the sandbox).
  nohup chisel client --auth "$auth" --keepalive 25s "$url" 127.0.0.1:1080:socks 127.0.0.1:5353:8.8.8.8:53/udp \
    > /tmp/chisel.log 2>&1 &
  echo $! > /tmp/chisel.pid
  printf 'base { log_debug = off; log_info = on; log = "file:/tmp/redsocks.log"; daemon = on; redirector = iptables; }\nredsocks { local_ip = 127.0.0.1; local_port = 12345; ip = 127.0.0.1; port = 1080; type = socks5; }\n' \
    | sudo tee /etc/redsocks-crex.conf >/dev/null
  sudo pkill redsocks || true
  sudo redsocks -c /etc/redsocks-crex.conf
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
  sudo pkill redsocks || true
  ;;
*) echo "usage: net.sh up <url> <user:pass> | down"; exit 2 ;;
esac
