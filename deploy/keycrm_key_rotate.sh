#!/usr/bin/env bash
# Rotate the KeyCRM API key on the production box.
#
# Installed on the server as /root/keycrm_key_rotate.sh. The new key arrives on
# stdin, never as an argument, so it shows up neither in `ps` nor in shell
# history on either machine. From the laptop (zsh):
#
#   read -rs "K?New KeyCRM key: "; echo; printf '%s' "$K" | ssh -i ~/.ssh/id_ed25519_vps root@89.167.20.30 /root/keycrm_key_rotate.sh; unset K
#
# Nothing is written unless KeyCRM accepts the new key. Each .env is backed up
# to /root/env-backups/<project>/ first, then only the services that carry
# KEYCRM_API_KEY are recreated.
set -euo pipefail
umask 077

# project dir | compose services that read KEYCRM_API_KEY | backup folder name
TARGETS=(
  "/opt/ks-tg-bot|bot|ks-tg-bot"
  "/opt/key-api-bot|bot web|key-api-bot"
)
PROBE="https://openapi.keycrm.app/v1/order?limit=1"
TS=$(date -u +%Y%m%d-%H%M%S)

die() { echo "ERROR: $*" >&2; exit 1; }

NEW=""
IFS= read -r NEW || true            # printf '%s' sends no trailing newline
NEW="${NEW//[[:space:]]/}"
[[ -n $NEW ]] || die "no key on stdin"
[[ $NEW =~ ^[A-Za-z0-9+/=._-]+$ ]] || die "the key has characters a KeyCRM key does not; nothing changed"

# The header goes to curl through its config on stdin, not through argv.
code=$(printf 'header = "Authorization: Bearer %s"\n' "$NEW" \
  | curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -K - "$PROBE") \
  || die "could not reach KeyCRM; nothing changed"
[[ $code == 200 ]] || die "KeyCRM answered $code to the new key; nothing changed"
echo "KeyCRM accepts the new key (HTTP 200)"

for t in "${TARGETS[@]}"; do
  IFS='|' read -r dir services name <<<"$t"
  env="$dir/.env"
  [[ -f $env ]] || { echo "$name: $env missing, skipped"; continue; }

  cur=$(grep -m1 '^KEYCRM_API_KEY=' "$env" | cut -d= -f2-) \
    || { echo "$name: no KEYCRM_API_KEY in $env, skipped"; continue; }
  if [[ $cur == "$NEW" ]]; then
    echo "$name: already on the new key"
    continue
  fi

  # Recreating a container whose :latest tag was rebuilt since it started
  # would also roll out new code. Refuse that and leave it to a human.
  drift=""
  for s in $services; do
    cid=$(cd "$dir" && docker compose ps -q "$s")
    [[ -n $cid ]] || continue
    running=$(docker inspect "$cid" --format '{{.Image}}')
    tag=$(docker inspect "$cid" --format '{{.Config.Image}}')
    current=$(docker image inspect "$tag" --format '{{.Id}}' 2>/dev/null || true)
    [[ $running == "$current" ]] || drift+=" $s"
  done
  if [[ -n $drift ]]; then
    echo "$name: image changed under running service(s):$drift — .env NOT touched, rotate by hand"
    continue
  fi

  mkdir -p "/root/env-backups/$name"
  cp -p "$env" "/root/env-backups/$name/.env.bak-keycrm-rotate-$TS"

  tmp=$(mktemp "$dir/.env.rotate.XXXXXX")
  NEW="$NEW" awk 'index($0, "KEYCRM_API_KEY=") == 1 { print "KEYCRM_API_KEY=" ENVIRON["NEW"]; next } { print }' \
    "$env" > "$tmp"
  changed=$(diff "$env" "$tmp" | grep -c '^>' || true)
  if [[ $changed != 1 ]]; then
    rm -f "$tmp"
    die "$name: expected one changed line, got $changed; $env left as it was"
  fi
  chmod --reference="$env" "$tmp"
  chown --reference="$env" "$tmp"
  mv "$tmp" "$env"

  # shellcheck disable=SC2086  # $services is a word list on purpose
  (cd "$dir" && docker compose up -d --no-deps --no-build --pull never $services) 2>&1 \
    | sed "s/^/$name: /"
  echo "$name: key updated, recreated: $services"
done
