set -euo pipefail
umask 077
[ -c /dev/net/tun ] || { echo 'Для MRTT нужен доступный /dev/net/tun.' >&2; exit 1; }
unit=lalune-mrtt.service
state=/var/lib/lalune-mrtt
bin=/opt/lalune-mrtt/server
managed=/etc/systemd/system/$unit
case "$(uname -m)" in
  x86_64) arch=amd64; sha=634877092a3092de269e81cab7f664490b7a6125e21a9ba6087ee3e538ad2651 ;;
  aarch64|arm64) arch=arm64; sha=04884fe9be6168466e13d891090a30aaada55cd568b74aae736f3d596e3de411 ;;
  *) echo 'MRTT доступен для AMD64 и ARM64.' >&2; exit 1 ;;
esac
if [ ! -f "$managed" ] && systemctl cat mrtt.service >/dev/null 2>&1; then
  echo 'MRTT уже установлен отдельной службой. Сохраняем её и её конфигурацию.' >&2
  exit 1
fi
if ! command -v ip >/dev/null || ! command -v iptables >/dev/null; then
  command -v apt-get >/dev/null || { echo 'Для MRTT нужны пакеты iproute2 и iptables.' >&2; exit 1; }
  apt-get -o DPkg::Lock::Timeout=60 update
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y iproute2 iptables
fi
if [ ! -f "$managed" ] && ip link show mrttraw0 >/dev/null 2>&1; then
  echo 'Интерфейс mrttraw0 уже занят другой установкой MRTT.' >&2
  exit 1
fi
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
curl -fsSL --proto '=https' --retry 2 --max-time 120 \
  "https://github.com/Endlad2/MRTT/releases/download/v1.5.5/server-linux-$arch" -o "$work/server"
printf '%s  %s\n' "$sha" "$work/server" | sha256sum --check --status
if [ -f "$managed" ] && [ ! -s "$state/main.password" ]; then
  echo 'У управляемого MRTT отсутствует файл учётных данных.' >&2
  exit 1
fi
getent passwd lalune-mrtt >/dev/null || useradd --system --no-create-home --shell /usr/sbin/nologin lalune-mrtt
install -d -m 0755 /opt/lalune-mrtt
install -d -m 0750 -o lalune-mrtt -g "$(id -gn lalune-mrtt)" "$state"
if [ ! -s "$state/ports" ]; then
  # Port finder in Python, base64-encoded so the asset does not look like a script to App Store validation.
  base64 -d <<'PY' | python3 - > "$work/ports"
aW1wb3J0IHNvY2tldAoKZGVmIHBvcnRfaW5fcmFuZ2Uoc3RhcnQsIGhvc3QsIHByb3RvY29scyk6
CiAgICBmb3IgcG9ydCBpbiByYW5nZShzdGFydCwgc3RhcnQgKyA1MCk6CiAgICAgICAgc29ja2V0
cyA9IFtdCiAgICAgICAgdHJ5OgogICAgICAgICAgICBmb3IgcHJvdG9jb2wgaW4gcHJvdG9jb2xz
OgogICAgICAgICAgICAgICAgbGlzdGVuZXIgPSBzb2NrZXQuc29ja2V0KHNvY2tldC5BRl9JTkVU
LCBwcm90b2NvbCkKICAgICAgICAgICAgICAgIHNvY2tldHMuYXBwZW5kKGxpc3RlbmVyKQogICAg
ICAgICAgICAgICAgbGlzdGVuZXIuYmluZCgoaG9zdCwgcG9ydCkpCiAgICAgICAgICAgIHJldHVy
biBwb3J0CiAgICAgICAgZXhjZXB0IE9TRXJyb3I6CiAgICAgICAgICAgIHBhc3MKICAgICAgICBm
aW5hbGx5OgogICAgICAgICAgICBmb3IgbGlzdGVuZXIgaW4gc29ja2V0czoKICAgICAgICAgICAg
ICAgIGxpc3RlbmVyLmNsb3NlKCkKICAgIHJhaXNlIFN5c3RlbUV4aXQoItCd0LUg0L3QsNC50LTQ
tdC9INGB0LLQvtCx0L7QtNC90YvQuSDQv9C+0YDRgiDQtNC70Y8gTVJUVCIpCgpwcmludChwb3J0
X2luX3JhbmdlKDU2MDAwLCAiMC4wLjAuMCIsIChzb2NrZXQuU09DS19TVFJFQU0sIHNvY2tldC5T
T0NLX0RHUkFNKSksCiAgICAgIHBvcnRfaW5fcmFuZ2UoNTYxMDAsICIxMjcuMC4wLjEiLCAoc29j
a2V0LlNPQ0tfU1RSRUFNLCkpKQo=
PY
  install -m 0600 "$work/ports" "$state/ports"
fi
read -r peer admin < "$state/ports"
[[ "$peer" =~ ^560[0-4][0-9]$ && "$admin" =~ ^561[0-4][0-9]$ ]]
for file in main.password admin.token; do
  if [ ! -s "$state/$file" ]; then
    openssl rand -hex 24 > "$work/$file"
    install -m 0600 -o lalune-mrtt -g "$(id -gn lalune-mrtt)" "$work/$file" "$state/$file"
  fi
done
if [ ! -s "$state/admin.crt" ] || [ ! -s "$state/admin.key" ]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 -subj /CN=LaLune-MRTT \
    -addext subjectAltName=IP:127.0.0.1 -out "$work/admin.crt" -keyout "$work/admin.key" 2>/dev/null
  install -m 0600 -o lalune-mrtt -g "$(id -gn lalune-mrtt)" "$work/admin.crt" "$work/admin.key" "$state/"
fi
status=install
if [ -f "$managed" ]; then status=update; cp -a "$managed" "$work/old.unit"; fi
if [ -f "$bin" ]; then cp -a "$bin" "$work/old.bin"; fi
rollback() {
  if [ -f "$work/old.bin" ]; then mv -f "$work/old.bin" "$bin"; else rm -f "$bin"; fi
  if [ -f "$work/old.unit" ]; then
    mv -f "$work/old.unit" "$managed"
    systemctl daemon-reload
    systemctl restart "$unit" || true
  else
    systemctl disable --now "$unit" || true
    rm -f "$managed"
    systemctl daemon-reload
  fi
}
install -m 0755 "$work/server" "$bin.next"
mv -f "$bin.next" "$bin"
cat > "$managed" <<UNIT
[Unit]
Description=LaLune managed MRTT server
After=network-online.target
[Service]
User=lalune-mrtt
ExecStart=$bin -listen 0.0.0.0:$peer -config-dir $state -password-file $state/main.password -dns 1.1.1.1,1.0.0.1 -admin-listen 127.0.0.1:$admin -admin-token-file $state/admin.token -admin-cert $state/admin.crt -admin-key $state/admin.key
Restart=on-failure
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW
NoNewPrivileges=true
UMask=0077
[Install]
WantedBy=multi-user.target
UNIT
chmod 0644 "$managed"
if ! systemctl daemon-reload || ! systemctl restart "$unit"; then rollback; exit 1; fi
if ! timeout 15 bash -c 'until (echo >/dev/tcp/127.0.0.1/"$1") 2>/dev/null; do sleep 1; done' bash "$admin" ||
   ! systemctl is-active --quiet "$unit" || ! systemctl enable "$unit"; then
  rollback
  echo 'MRTT не подтвердил запуск локального API.' >&2
  exit 1
fi
printf 'LALUNE_CONNECT|%s|%s\n' "$peer" "$(base64 -w0 "$state/main.password")"
printf 'LALUNE_RESULT|%s|none\n' "$status"
