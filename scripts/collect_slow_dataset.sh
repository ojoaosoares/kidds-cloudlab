#!/usr/bin/env bash
# Coleta dataset real de Slow DoS (HTTP/80, HTTPS/443 e HTTP/3 QUIC:4433) no kidds-cloudlab
# Variando vetor (headers, body, read, mixed), IAT (50ms..8s), tamanho de chunk (1..512B),
# concorrencia e trafego puro/misto.
#
# Uso (rodar da estacao de trabalho, apos /local/setup-state/done nos nos):
#   CLIENT_HOST=user@client ATTACKER_HOST=user@attacker KIDDS_HOST=user@kidds SERVER_HOST=user@server ./scripts/collect_slow_dataset.sh
#   (ATTACKER_HOST aceita lista separada por espaco para multiplos atacantes; default = CLIENT_HOST)
set -euo pipefail

CLIENT_HOST="${CLIENT_HOST:?Ex: user@ms1106.utah.cloudlab.us}"
ATTACKER_HOST="${ATTACKER_HOST:-$CLIENT_HOST}"
KIDDS_HOST="${KIDDS_HOST:?Ex: user@ms1112.utah.cloudlab.us}"
SERVER_HOST="${SERVER_HOST:?Ex: user@ms1117.utah.cloudlab.us}"

TARGET_IP="${TARGET_IP:-10.10.2.2}"
DUR_BEN="${DUR_BEN:-8}"
DUR_ATK="${DUR_ATK:-8}"
MAX_PKTS="${MAX_PKTS:-20000}"
ENABLE_QUIC="${ENABLE_QUIC:-1}"
QUIC_PORT="${QUIC_PORT:-4433}"
OUT_DIR="${OUT_DIR:-./datasets/slow_real_$(date +%Y%m%d_%H%M%S)}"
SSH_OPTS="${SSH_OPTS:--o ProxyJump=none -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=10 -o ControlMaster=auto -o ControlPersist=120 -o ControlPath=/tmp/cm-%r@%h:%p}"

mkdir -p "$OUT_DIR/pcaps"
MANIFEST="$OUT_DIR/manifest.csv"
if [ ! -f "$MANIFEST" ]; then
  echo "scenario,protocol,port,vector,iat_s,chunk_range,win_range,extra,sockets,mixed_benign,label,pcap_file" > "$MANIFEST"
fi

KIDDS_IF=$(ssh $SSH_OPTS "$KIDDS_HOST" "ip -o -4 addr show | awk '/10\.10\.1\.2/{print \$2; exit}'")
[ -n "$KIDDS_IF" ] || { echo "ERRO: interface 10.10.1.2 nao encontrada em $KIDDS_HOST"; exit 1; }
echo "[+] Middlebox iface: $KIDDS_IF"

ensure_server_ready() {
  # Configura roteamento L3 pelo middlebox kidds (10.10.1.2 <-> 10.10.2.1)
  ssh $SSH_OPTS "$KIDDS_HOST" "KIF=\$(ip -o -4 addr show | awk '/10\.10\.1\.2/{print \$2; exit}'); sudo sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.send_redirects=0; sudo ip route replace 10.10.1.0/24 dev \$KIF src 10.10.1.2; sudo ip route replace 10.10.2.0/24 dev \$KIF src 10.10.2.1"
  ssh $SSH_OPTS "$CLIENT_HOST" "IF=\$(ip -o -4 addr show | awk '/10\.10\.1\./{print \$2; exit}'); sudo ip route replace 10.10.2.0/24 via 10.10.1.2 dev \$IF"
  for ah in $ATTACKER_HOST; do
    [ "$ah" = "$CLIENT_HOST" ] && continue
    ssh $SSH_OPTS "$ah" "IF=\$(ip -o -4 addr show | awk '/10\.10\.1\./{print \$2; exit}'); sudo ip route replace 10.10.2.0/24 via 10.10.1.2 dev \$IF"
  done
  ssh $SSH_OPTS "$SERVER_HOST" "IF=\$(ip -o -4 addr show | awk '/10\.10\.2\./{print \$2; exit}'); sudo ip route replace 10.10.1.0/24 via 10.10.2.1 dev \$IF"

  ssh $SSH_OPTS "$SERVER_HOST" "
    sudo mkdir -p /var/www/html /etc/nginx/ssl
    if [ ! -f /var/www/html/index.html ]; then
      echo 'ok' | sudo tee /var/www/html/index.html >/dev/null
    fi
    if [ ! -f /var/www/html/large.bin ]; then
      sudo dd if=/dev/zero of=/var/www/html/large.bin bs=1M count=8 status=none
    fi
    if [ ! -f /etc/nginx/ssl/self.crt ]; then
      sudo openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout /etc/nginx/ssl/self.key -out /etc/nginx/ssl/self.crt \
        -subj '/CN=kidds.local' >/dev/null 2>&1
    fi
    sudo tee /etc/nginx/sites-available/kidds_tls >/dev/null <<'NGX'
server {
    listen 80 default_server;
    listen 443 ssl default_server;
    ssl_certificate /etc/nginx/ssl/self.crt;
    ssl_certificate_key /etc/nginx/ssl/self.key;
    root /var/www/html;
    client_max_body_size 16M;
    location / { try_files \$uri \$uri/ =404; }
    error_page 405 =200 \$uri;
}
NGX
    sudo ln -sf /etc/nginx/sites-available/kidds_tls /etc/nginx/sites-enabled/default
    sudo nginx -t >/dev/null 2>&1 && sudo systemctl restart nginx
  "
  if [ "$ENABLE_QUIC" = "1" ]; then
    ssh $SSH_OPTS "$CLIENT_HOST" "python3 -c 'import aioquic' 2>/dev/null || pip3 install --break-system-packages -q aioquic || true"
    for ah in $ATTACKER_HOST; do
      [ "$ah" = "$CLIENT_HOST" ] && continue
      ssh $SSH_OPTS "$ah" "python3 -c 'import aioquic' 2>/dev/null || pip3 install --break-system-packages -q aioquic || true"
    done
    ssh $SSH_OPTS "$SERVER_HOST" "python3 -c 'import aioquic' 2>/dev/null || sudo pip3 install --break-system-packages -q aioquic || true"
    ssh $SSH_OPTS "$SERVER_HOST" "sudo pkill -f '[h]3_echo_server.py' 2>/dev/null || true"
    ssh $SSH_OPTS "$SERVER_HOST" "sudo setsid -f python3 /local/repository/scripts/h3_echo_server.py --host $TARGET_IP --port $QUIC_PORT </dev/null >/tmp/h3_srv.log 2>&1; sleep 0.5"
  fi
}

run_scenario() {
  local name="$1" proto="$2" port="$3" vec="$4" iat="$5" cmin="$6" cmax="$7" wmin="$8" wmax="$9" extra="${10}" socks="${11}" mixed="${12}" label="${13}" dur="${14}"
  local pcap_remote="/tmp/slow_${name}.pcap"
  local pcap_local="$OUT_DIR/pcaps/${name}.pcap"
  local bpf_filter="tcp port ${port}"
  [ "$proto" = "quic" ] && bpf_filter="udp port ${port}"

  if grep -q "^${name}," "$MANIFEST" 2>/dev/null && [ -s "$pcap_local" ]; then
    return 0
  fi

  echo "=== [$name] proto=$proto port=$port vec=$vec iat=${iat}s chunk=${cmin}..${cmax} win=${wmin}..${wmax} extra=${extra} socks=$socks mixed=$mixed ==="

  ssh $SSH_OPTS "$CLIENT_HOST" "sudo pkill -f '[s]lowloris_suite.py|[s]low_quic_suite.py' 2>/dev/null || true; sudo pkill -x wrk 2>/dev/null || true"
  for ah in $ATTACKER_HOST; do
    [ "$ah" = "$CLIENT_HOST" ] && continue
    ssh $SSH_OPTS "$ah" "sudo pkill -f '[s]lowloris_suite.py|[s]low_quic_suite.py' 2>/dev/null || true"
  done
  ssh $SSH_OPTS "$KIDDS_HOST" "sudo pkill -x tcpdump 2>/dev/null || true; sudo rm -f $pcap_remote; sudo setsid -f tcpdump -i $KIDDS_IF -s 120 -c $MAX_PKTS -w $pcap_remote '$bpf_filter' </dev/null >/dev/null 2>&1"
  sleep 1

  # Trafego benigno (puro ou background em cenario misto)
  if [ "$label" = "0" ] || [ "$mixed" = "1" ]; then
    if [ "$proto" = "quic" ]; then
      ssh $SSH_OPTS "$CLIENT_HOST" "setsid -f python3 /local/repository/scripts/slow_quic_suite.py $TARGET_IP --port $port --mode benign --sockets 16 --interval 0.05 --duration $dur </dev/null >/dev/null 2>&1"
    else
      local scheme="http"; [ "$port" = "443" ] && scheme="https"
      if [ "$vec" = "benign_fast" ] || [ "$mixed" = "1" ]; then
        ssh $SSH_OPTS "$CLIENT_HOST" "setsid -f wrk -t4 -c64 -d${dur}s ${scheme}://${TARGET_IP}:${port}/ </dev/null >/dev/null 2>&1"
      elif [ "$vec" = "benign_close" ]; then
        ssh $SSH_OPTS "$CLIENT_HOST" "setsid -f wrk -t4 -c32 -d${dur}s -H 'Connection: close' ${scheme}://${TARGET_IP}:${port}/ </dev/null >/dev/null 2>&1"
      elif [ "$vec" = "benign_slow_mobile" ]; then
        ssh $SSH_OPTS "$CLIENT_HOST" "bash -c 'for i in \$(seq 1 8); do curl -sk --limit-rate 4k -m $dur ${scheme}://${TARGET_IP}:${port}/large.bin -o /dev/null & done; wait'" &
      elif [ "$vec" = "benign_slow_upload" ]; then
        ssh $SSH_OPTS "$CLIENT_HOST" "bash -c 'dd if=/dev/zero of=/tmp/up_256k.bin bs=1K count=256 status=none; for i in \$(seq 1 8); do curl -sk -T /tmp/up_256k.bin --limit-rate 5k -m $dur ${scheme}://${TARGET_IP}:${port}/ -o /dev/null & done; wait'" &
      elif [ "$vec" = "benign_download" ]; then
        ssh $SSH_OPTS "$CLIENT_HOST" "bash -c 'end=\$((\$(date +%s)+$dur)); for i in \$(seq 1 8); do (while [ \$(date +%s) -lt \$end ]; do curl -sk -m 4 ${scheme}://${TARGET_IP}:${port}/large.bin -o /dev/null; done) & done; wait'" &
      elif [ "$vec" = "benign_browsing" ]; then
        ssh $SSH_OPTS "$CLIENT_HOST" "python3 -c '
import time, random, urllib.request, ssl
ctx = ssl._create_unverified_context()
end = time.time() + $dur
import threading
def worker():
    while time.time() < end:
        try:
            u = f\"${scheme}://${TARGET_IP}:${port}/\" + (\"large.bin\" if random.random()<0.3 else \"\")
            urllib.request.urlopen(u, context=ctx, timeout=4).read(65536)
        except Exception: pass
        time.sleep(random.uniform(0.1, 2.0))
ts = [threading.Thread(target=worker, daemon=True) for _ in range(16)]
[t.start() for t in ts]; [t.join() for t in ts]'" &
      elif [ "$vec" = "benign_upload_normal" ]; then
        ssh $SSH_OPTS "$CLIENT_HOST" "bash -c 'dd if=/dev/zero of=/tmp/up_256k.bin bs=1K count=256 status=none; end=\$((\$(date +%s)+$dur)); for i in \$(seq 1 8); do (while [ \$(date +%s) -lt \$end ]; do curl -sk -T /tmp/up_256k.bin -m 4 ${scheme}://${TARGET_IP}:${port}/ -o /dev/null; done) & done; wait'" &
      fi
    fi
  fi

  # Ataque Slow (HTTP/HTTPS ou QUIC) nos nos atacantes configurados
  if [ "$label" = "1" ]; then
    local extra_flags=""
    [[ "$extra" == *"burst"* ]]   && extra_flags+=" --burst-stall"
    [[ "$extra" == *"chunked"* ]] && extra_flags+=" --chunked"
    [[ "$extra" == *"silent"* ]]  && extra_flags+=" --silent"
    for ah in $ATTACKER_HOST; do
      if [ "$proto" = "quic" ]; then
        ssh $SSH_OPTS "$ah" \
          "python3 /local/repository/scripts/slow_quic_suite.py $TARGET_IP --port $port --mode $vec --sockets $socks --interval $iat --chunk-min $cmin --chunk-max $cmax --win-min $wmin --win-max $wmax --duration $dur $extra_flags >/dev/null 2>&1" &
      else
        local ssl_flag=""; [ "$port" = "443" ] && ssl_flag="--ssl"
        ssh $SSH_OPTS "$ah" \
          "python3 /local/repository/scripts/slowloris_suite.py $TARGET_IP --port $port --mode $vec --sockets $socks --interval $iat --chunk-min $cmin --chunk-max $cmax --win-min $wmin --win-max $wmax --duration $dur $ssl_flag $extra_flags >/dev/null 2>&1" &
      fi
    done
  fi

  sleep "$dur"
  wait || true

  ssh $SSH_OPTS "$KIDDS_HOST" "sudo pkill -INT -x tcpdump 2>/dev/null || true; sleep 0.5"
  scp -q $SSH_OPTS "$KIDDS_HOST:$pcap_remote" "$pcap_local"
  ssh $SSH_OPTS "$KIDDS_HOST" "sudo rm -f $pcap_remote"

  echo "${name},${proto},${port},${vec},${iat},${cmin}:${cmax},${wmin}:${wmax},${extra},${socks},${mixed},${label},${pcap_local}" >> "$MANIFEST"
}

ensure_server_ready

# 1) Benignos HTTP/80 e HTTPS/443 (inclui download, navegacao think-time, upload normal e lentos)
for PORT in 80 443; do
  PROTO="http"; [ "$PORT" = "443" ] && PROTO="tls"
  run_scenario "${PROTO}_benign_fast"          "$PROTO" "$PORT" "benign_fast"          "0" "0" "0" "0" "0" "none" "64" "0" "0" "$DUR_BEN"
  run_scenario "${PROTO}_benign_close"         "$PROTO" "$PORT" "benign_close"         "0" "0" "0" "0" "0" "none" "32" "0" "0" "$DUR_BEN"
  run_scenario "${PROTO}_benign_download"      "$PROTO" "$PORT" "benign_download"      "0" "0" "0" "0" "0" "none" "8"  "0" "0" "$DUR_BEN"
  run_scenario "${PROTO}_benign_browsing"      "$PROTO" "$PORT" "benign_browsing"      "0" "0" "0" "0" "0" "none" "16" "0" "0" "$DUR_BEN"
  run_scenario "${PROTO}_benign_upload_normal" "$PROTO" "$PORT" "benign_upload_normal" "0" "0" "0" "0" "0" "none" "8"  "0" "0" "$DUR_BEN"
  run_scenario "${PROTO}_benign_slow_mobile"   "$PROTO" "$PORT" "benign_slow_mobile"   "0" "0" "0" "0" "0" "none" "8"  "0" "0" "$DUR_BEN"
  run_scenario "${PROTO}_benign_slow_upload"   "$PROTO" "$PORT" "benign_slow_upload"   "0" "0" "0" "0" "0" "none" "8"  "0" "0" "$DUR_BEN"
done

# 2) Ataques Slow HTTP/80 e HTTPS/443
for PORT in 80 443; do
  PROTO="http"; [ "$PORT" = "443" ] && PROTO="tls"
  # 2a) headers (normal e silent) + mixed variando IAT e chunk
  for VEC in headers mixed; do
    for IAT in 0.05 0.25 1.0 3.0 8.0; do
      for CRANGE in "1:32" "32:256"; do
        CMIN="${CRANGE%%:*}"; CMAX="${CRANGE##*:}"
        for SOCKS in 30 150; do
          run_scenario "${PROTO}_${VEC}_iat${IAT}_c${CMIN}-${CMAX}_s${SOCKS}_pure"  "$PROTO" "$PORT" "$VEC" "$IAT" "$CMIN" "$CMAX" "256" "2048" "none" "$SOCKS" "0" "1" "$DUR_ATK"
          run_scenario "${PROTO}_${VEC}_iat${IAT}_c${CMIN}-${CMAX}_s${SOCKS}_mixed" "$PROTO" "$PORT" "$VEC" "$IAT" "$CMIN" "$CMAX" "256" "2048" "none" "$SOCKS" "1" "1" "$DUR_ATK"
        done
      done
    done
  done
  run_scenario "${PROTO}_headers_silent_s150" "$PROTO" "$PORT" "headers" "5.0" "1" "32" "0" "0" "silent" "150" "1" "1" "$DUR_ATK"

  # 2b) body (Slow POST): varia tamanho de chunk (1..512), burst-and-stall e chunked
  for IAT in 0.05 0.25 1.0 3.0 8.0; do
    for CRANGE in "1:16" "32:128" "128:512"; do
      CMIN="${CRANGE%%:*}"; CMAX="${CRANGE##*:}"
      run_scenario "${PROTO}_body_iat${IAT}_c${CMIN}-${CMAX}_pure"  "$PROTO" "$PORT" "body" "$IAT" "$CMIN" "$CMAX" "0" "0" "none"          "100" "0" "1" "$DUR_ATK"
      run_scenario "${PROTO}_body_iat${IAT}_c${CMIN}-${CMAX}_mixed" "$PROTO" "$PORT" "body" "$IAT" "$CMIN" "$CMAX" "0" "0" "burst"         "100" "1" "1" "$DUR_ATK"
    done
  done
  run_scenario "${PROTO}_body_chunked_burst" "$PROTO" "$PORT" "body" "1.0" "1" "64" "0" "0" "burst,chunked" "100" "1" "1" "$DUR_ATK"

  # 2c) read (Slow Read): varia janela (micro, moderada, stealth) + IAT
  for WRANGE in "256:512" "1024:4096" "16384:32768"; do
    WMIN="${WRANGE%%:*}"; WMAX="${WRANGE##*:}"
    for IAT in 0.25 1.0 5.0; do
      run_scenario "${PROTO}_read_w${WMIN}-${WMAX}_iat${IAT}_pure"  "$PROTO" "$PORT" "read" "$IAT" "1" "32" "$WMIN" "$WMAX" "none" "100" "0" "1" "$DUR_ATK"
      run_scenario "${PROTO}_read_w${WMIN}-${WMAX}_iat${IAT}_mixed" "$PROTO" "$PORT" "read" "$IAT" "1" "32" "$WMIN" "$WMAX" "none" "100" "1" "1" "$DUR_ATK"
    done
  done

  # 2d) Servidor com timeout curto (3s) -> gera reconexao continua com fin==syn
  ssh $SSH_OPTS "$SERVER_HOST" "sudo tee /etc/nginx/conf.d/short_timeout.conf >/dev/null <<'TO'
client_header_timeout 3s;
client_body_timeout 3s;
send_timeout 3s;
TO
sudo systemctl reload nginx"
  for VEC in headers body read mixed; do
    for IAT in 0.25 1.0 4.0; do
      run_scenario "${PROTO}_shortto_${VEC}_iat${IAT}_pure"  "$PROTO" "$PORT" "$VEC" "$IAT" "1" "64" "256" "2048" "none" "100" "0" "1" "$DUR_ATK"
      run_scenario "${PROTO}_shortto_${VEC}_iat${IAT}_mixed" "$PROTO" "$PORT" "$VEC" "$IAT" "1" "64" "256" "2048" "none" "100" "1" "1" "$DUR_ATK"
    done
  done
  ssh $SSH_OPTS "$SERVER_HOST" "sudo rm -f /etc/nginx/conf.d/short_timeout.conf && sudo systemctl reload nginx"
done

# 3) QUIC / HTTP/3 (porta 4433) - requer servidor HTTP/3 escutando em $TARGET_IP:$QUIC_PORT
if [ "$ENABLE_QUIC" = "1" ]; then
  run_scenario "quic_benign_fast" "quic" "$QUIC_PORT" "benign" "0.05" "0" "0" "0" "0" "none" "16" "0" "0" "$DUR_BEN"
  for VEC in headers body mixed; do
    for IAT in 0.1 1.0 5.0; do
      for CRANGE in "1:32" "32:256"; do
        CMIN="${CRANGE%%:*}"; CMAX="${CRANGE##*:}"
        run_scenario "quic_${VEC}_iat${IAT}_c${CMIN}-${CMAX}_pure"  "quic" "$QUIC_PORT" "$VEC" "$IAT" "$CMIN" "$CMAX" "256" "2048" "burst" "60" "0" "1" "$DUR_ATK"
        run_scenario "quic_${VEC}_iat${IAT}_c${CMIN}-${CMAX}_mixed" "quic" "$QUIC_PORT" "$VEC" "$IAT" "$CMIN" "$CMAX" "256" "2048" "burst" "60" "1" "1" "$DUR_ATK"
      done
    done
  done
  for WRANGE in "256:512" "1024:4096" "4096:16384"; do
    WMIN="${WRANGE%%:*}"; WMAX="${WRANGE##*:}"
    run_scenario "quic_read_w${WMIN}-${WMAX}_mixed" "quic" "$QUIC_PORT" "read" "1.0" "1" "32" "$WMIN" "$WMAX" "none" "60" "1" "1" "$DUR_ATK"
  done
fi

echo "[+] Coleta finalizada! Manifesto: $MANIFEST"
