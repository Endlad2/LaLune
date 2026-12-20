set -eu
umask 077
work=$(mktemp -d)
trap 'rm -f -- "$work/install.sh" "$work/rovs-upload-server" "$work/rovs-upload-web.env" "$work/rovs-upload-overrides.json"; rmdir -- "$work" 2>/dev/null || true' EXIT
echo 'LALUNE_PROGRESS|8|Загрузка установщика RoVS'
curl --disable -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 --output "$work/install.sh" --url 'https://raw.githubusercontent.com/Endlad2/RoVS/986359de826a7164ffc826657c4eadbd7f59ba36/app/src/main/assets/deploy.sh'
test -s "$work/install.sh" || { echo 'Не удалось сохранить установщик RoVS.' >&2; exit 1; }
printf '%s  %s\n' '4b85577e6c9e6a2c9e698f48c78cc7bd6517dd4158df98b0234e56f11c28aade' "$work/install.sh" | sha256sum -c
export LALUNE_ROVS_WORK="$work" ROVS_RELEASE_TAG=2026.12.11.16.18.31
sed -i 's|/tmp/\.rovs-upload-|$LALUNE_ROVS_WORK/rovs-upload-|g' "$work/install.sh"
echo 'LALUNE_PROGRESS|12|Поиск установленного RoVS и проверка портов'
inventory=$(bash "$work/install.sh" inventory)
printf '%s\n' "$inventory" | grep -Fxq 'ROVS_INV|end'
existing=$(printf '%s\n' "$inventory" | grep '^ROVS_INV|server|' || true)
action=install
role=main
runtime=systemd
if [ -n "$existing" ]; then
  [ "$(printf '%s\n' "$existing" | wc -l)" -eq 1 ] || { echo 'Найдено несколько экземпляров RoVS. Обнови нужный экземпляр в его панели.' >&2; exit 1; }
  case "$existing" in
    *'|place=standard|'*) role=main ;;
    *'|place=side|'*) role=side ;;
    *) echo 'Этот RoVS управляется другой панелью. Обнови его в этой панели.' >&2; exit 1 ;;
  esac
  case "$existing" in
    *'|runtime=systemd|'*) runtime=systemd ;;
    *'|runtime=docker|'*) runtime=docker ;;
    *) echo 'Обнаружены файлы RoVS без действующей службы.' >&2; exit 1 ;;
  esac
  peer=$(printf '%s\n' "$existing" | sed -n 's/.*|peer=\([0-9][0-9]*\)|.*/\1/p')
  web=$(printf '%s\n' "$existing" | sed -n 's/.*|web=\([0-9][0-9]*\)|.*/\1/p')
  [ -n "$peer" ] && [ -n "$web" ] || { echo 'Не удалось определить действующие порты RoVS.' >&2; exit 1; }
  action=update
else
  command -v ss >/dev/null || { echo 'На VPS нужен пакет iproute2.' >&2; exit 1; }
  free_port() {
    local listeners
    listeners=$(ss -H -l"$1"n "sport = :$2") || return 1
    [ -z "$listeners" ]
  }
  peer=46000
  web=46002
  if [ "$peer" = "$ROVS_SSH_PORT" ] || [ "$web" = "$ROVS_SSH_PORT" ] || ! free_port u "$peer" || ! free_port t "$web"; then
    role=side
    peer=46100
    while [ "$peer" -le 46296 ]; do
      web=$((peer + 2))
      if [ "$peer" != "$ROVS_SSH_PORT" ] && [ "$web" != "$ROVS_SSH_PORT" ] && free_port u "$peer" && free_port t "$web"; then break; fi
      peer=$((peer + 4))
    done
    [ "$peer" -le 46296 ] || { echo 'Свободная пара портов RoVS не найдена.' >&2; exit 1; }
  fi
  printf '%s\n' 'ROVS_WEB_USER=admin' "ROVS_WEB_PASS=$LALUNE_PANEL_PASSWORD" "ROVS_PUBLIC_IP=$ROVS_PUBLIC_IP" > "$work/rovs-upload-web.env"
  printf '{"main_password":"%s"}\n' "$LALUNE_TUNNEL_PASSWORD" > "$work/rovs-upload-overrides.json"
fi
printf 'LALUNE_PROGRESS|16|RoVS: UDP %s, панель TCP %s (%s)\n' "$peer" "$web" "$action"
export ROVS_INSTANCE="$role" ROVS_DEPLOY_MODE="$runtime" ROVS_PEER_PORT="$peer" ROVS_WEB_PORT="$web"
bash "$work/install.sh" "$action"
[ "$role" = side ] && unit=rovs25 || unit=rovs
if [ "$runtime" = docker ]; then
  [ "$(docker inspect --format '{{.State.Running}}' "$unit")" = true ]
else
  systemctl is-active --quiet "$unit.service"
fi
config="/etc/$unit/rovs.env"
read_panel_value() {
  sed -n "s/^[[:space:]]*\(export[[:space:]]\+\)\?$1=//p" "$config" |
    tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}
if [ -r "$config" ]; then
  login=$(read_panel_value ROVS_WEB_USER)
  password=$(read_panel_value ROVS_WEB_PASS)
  path=$(read_panel_value ROVS_WEB_SECRET_PATH)
  printf 'LALUNE_PANEL|%s|%s|%s\n' \
    "$(printf '%s' "$login" | base64 -w0)" \
    "$(printf '%s' "$password" | base64 -w0)" \
    "$(printf '%s' "$path" | base64 -w0)"
fi
if [ "${LALUNE_RECORD_MANAGEMENT:-}" = 1 ]; then
  printf 'LALUNE_ROVS_ENDPOINT|%s|%s|%s\n' "$unit" "$peer" "$web"
fi
printf 'LALUNE_RESULT|%s|%s\n' "$action" "$web"
