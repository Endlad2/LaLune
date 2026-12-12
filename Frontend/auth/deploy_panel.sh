# The caller supplies four validated shell variables above this script.
set -eu
command -v docker >/dev/null 2>&1 || { echo 'Docker is required on the server.' >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo 'SSH user cannot access Docker.' >&2; exit 1; }
umask 077
work=$(mktemp -d)
container=lalune-panel
previous=
locked=0
lock=lalune-panel-deploy-lock
created=0
committed=0
cleanup() {
  result=$?
  trap - EXIT HUP INT TERM
  if [ "$committed" = 0 ]; then
    if [ "$created" = 1 ]; then docker rm -f "$container" >/dev/null 2>&1 || true; fi
    if [ -n "$previous" ]; then
      docker rename "$previous" "$container" && docker start "$container" >/dev/null || true
    fi
  fi
  if [ "$locked" = 1 ]; then docker rm -v "$lock" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
docker pull "$panel_image"
docker create --name "$lock" --entrypoint /bin/true "$panel_image" >/dev/null || {
  echo 'A LaLune Panel deployment already holds the Docker lock.' >&2
  exit 1
}
locked=1
if docker container inspect "$container" >/dev/null 2>&1; then
  label=$(docker inspect -f '{{ index .Config.Labels "org.lalune.panel" }}' "$container")
  [ "$label" = managed ] || { echo 'Container lalune-panel already exists and is not managed by this installer.' >&2; exit 1; }
fi
printf 'PANEL_TOKEN=%s\nPANEL_PUBLIC_URL=%s\n' "$panel_token" "$panel_url" > "$work/panel.env"
if docker container inspect "$container" >/dev/null 2>&1; then
  previous="lalune-panel-previous-${work##*.}"
  docker rename "$container" "$previous"
  docker stop "$previous" >/dev/null
fi
# Create then start so only our new container is removed by rollback.
docker create --name "$container" --label org.lalune.panel=managed --restart unless-stopped \
  --env-file "$work/panel.env" --publish "127.0.0.1:$panel_port:8080" \
  --mount type=volume,source=lalune-panel-data,target=/data "$panel_image" >/dev/null
created=1
docker start "$container" >/dev/null
i=0
while [ "$i" -lt 30 ]; do
  status=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$container")
  if [ "$status" = healthy ]; then
    committed=1
    if [ -n "$previous" ]; then docker rm "$previous" >/dev/null || true; fi
    printf 'LaLune Panel: http://127.0.0.1:%s\n' "$panel_port"
    exit 0
  fi
  if [ "$status" = exited ] || [ "$status" = unhealthy ]; then break; fi
  i=$((i + 1))
  sleep 2
done
echo 'Panel did not pass its health check.' >&2
exit 1
