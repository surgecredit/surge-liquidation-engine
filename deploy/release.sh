#!/usr/bin/env bash
# Deploy a commit on main to the liquidation-engine VM and record it for #surge-releases.
#
#   deploy/release.sh                          # origin/main head, mainnet then signet
#   deploy/release.sh --sha 9f7b647d6dd3fb234dfa25d766af82d6efd91913 --networks mainnet   # full 40-char sha
#
# Run from a laptop with gcloud (IAP SSH). On the VM it fast-forwards the checkout to the
# commit, runs npm ci only when the lockfile changed, restarts each unit one at a time and
# waits for a poll. Then it writes liquidation-engine-commit and -dirty to the VM metadata,
# which signer-monitor's release check reads and posts to #surge-releases.
set -euo pipefail

PROJECT="${PROJECT:-surge-dev-playground}"
ZONE="${ZONE:-us-central1-b}"
VM="${VM:-liquidation-engine}"
APP_DIR="${APP_DIR:-/var/www/surge-liquidation-engine}"
SERVICE_USER="${SERVICE_USER:-surge}"
NETWORKS="mainnet,signet"
SHA=""

while [ $# -gt 0 ]; do
  case "$1" in
    --sha)      SHA="$2";      shift 2 ;;
    --networks) NETWORKS="$2"; shift 2 ;;
    -h|--help)  sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "unknown flag: $1" >&2; exit 64 ;;
  esac
done

count=0
for n in ${NETWORKS//,/ }; do
  case "$n" in mainnet|signet) count=$((count + 1)) ;; *) echo "unknown network: $n" >&2; exit 64 ;; esac
done
[ "$count" -gt 0 ] || { echo "no networks given" >&2; exit 64; }
[[ "$SERVICE_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "bad user: $SERVICE_USER" >&2; exit 64; }
if [ -z "$SHA" ]; then
  SHA="$(git ls-remote https://github.com/surgecredit/surge-liquidation-engine.git refs/heads/main | cut -f1)"
fi
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "bad sha (need the full 40 characters): $SHA" >&2; exit 64; }

# Runs on the VM as root. Refuses a dirty checkout or a commit that is not on origin/main.
# shellcheck disable=SC2016  # expanded on the VM, not here
REMOTE='set -euo pipefail
sha="$1"; networks="$2"; dir="$3"; user="$4"
[ "${#sha}" -eq 40 ] || { echo "FAIL pass the full 40-character sha" >&2; exit 1; }
# One release at a time on this VM.
exec 9>/run/surge-engine-release.lock
flock -n 9 || { echo "FAIL another release is running" >&2; exit 1; }
cd "$dir"
g() { sudo -u "$user" git "$@"; }
old="$(g rev-parse HEAD)"
echo "WAS $old"
g fetch -q origin
g merge-base --is-ancestor "$sha" origin/main || { echo "FAIL $sha is not on origin/main" >&2; exit 1; }
[ -z "$(g status --porcelain)" ] || { echo "FAIL checkout has uncommitted changes:" >&2; g status --porcelain >&2; exit 1; }
g checkout -q main
g reset -q --hard "$sha"
new="$(g rev-parse HEAD)"
# Fetched before any unit stops, so a failed download leaves the engines running.
stage="$(mktemp -d /root/surge-engine-release.XXXXXX)"
raw="https://raw.githubusercontent.com/surgecredit/surge-liquidation-engine/$sha"
curl -fsS --max-time 30 -o "$stage/secrets" "$raw/deploy/surge-engine-secrets"
curl -fsS --max-time 30 -o "$stage/unit" "$raw/deploy/surge-engine@.service"
# node_modules records the lockfile it was installed from, so a failed install is redone on rerun.
lock="$(sha256sum package-lock.json | cut -d" " -f1)"
# Units stopped for an install, kept across a failed attempt so a retry still restarts them.
stopped=/run/surge-engine-release.stopped
if [ "$(cat node_modules/.release-lock 2>/dev/null || true)" != "$lock" ]; then
  # Every engine unit shares node_modules: stop all of them so none restarts onto a half-written
  # tree. Installed as root, then chowned, like bootstrap.sh.
  { cat "$stopped" 2>/dev/null || true
    systemctl list-units "surge-engine@*" --state=active --plain --no-legend | cut -d" " -f1; } | sort -u | grep . > "$stopped.new" || true
  mv "$stopped.new" "$stopped"
  while read -r u; do systemctl stop "$u"; done < "$stopped"
  # --ignore-scripts: this runs as root, so no dependency install script runs with it.
  npm ci --omit=dev --no-audit --no-fund --ignore-scripts >/dev/null
  printf "%s\n" "$lock" > node_modules/.release-lock
  chown -R "$user:$user" node_modules
fi
# Root runs the secret loader and the unit, so it installs them from GitHub at this exact commit,
# never from the checkout, which the service user can write.
install -o root -g root -m 755 "$stage/secrets" /usr/local/sbin/surge-engine-secrets
sed "s|^User=.*|User=$user|; s|^Group=.*|Group=$user|; s|^WorkingDirectory=.*|WorkingDirectory=$dir|; s|^ExecStart=.*|ExecStart=$dir/node_modules/.bin/tsx src/index.ts|" \
  "$stage/unit" > /etc/systemd/system/surge-engine@.service
rm -rf "$stage"
chmod 644 /etc/systemd/system/surge-engine@.service
systemctl daemon-reload
# node_modules is good now: start again any stopped unit that is not part of this release.
if [ -f "$stopped" ]; then
  while read -r u; do
    n="${u#surge-engine@}"; n="${n%.service}"
    case ",$networks," in *",$n,"*) ;; *) systemctl start "$u" ;; esac
  done < "$stopped"
fi
for n in ${networks//,/ }; do
  systemctl restart "surge-engine@$n"
  # tsx logs from a child process, so match this start by its invocation id, not by MainPID.
  inv="$(systemctl show -p InvocationID --value "surge-engine@$n")"
  [ -n "$inv" ] || { echo "FAIL surge-engine@$n has no invocation id" >&2; exit 1; }
  ok=""
  for _ in $(seq 1 24); do
    sleep 5
    systemctl is-active -q "surge-engine@$n" || { echo "FAIL surge-engine@$n not active" >&2; exit 1; }
    # Only this start counts, and the log is read whole so grep cannot cut journalctl short.
    log="$(journalctl "_SYSTEMD_INVOCATION_ID=$inv" --no-pager -o cat)"
    if grep -qE "Poll [0-9]+:" <<<"$log"; then ok=1; break; fi
  done
  [ -n "$ok" ] || { echo "FAIL surge-engine@$n did not poll within 120 s" >&2; exit 1; }
  errs="$(grep -cE "\[ERR\]" <<<"$log" || true)"
  echo "OK surge-engine@$n polling, $errs error line(s) since restart"
done
# Every unit is back up: drop the record. A failed restart above keeps it for the retry.
rm -f "$stopped"
dirty=false; [ -z "$(g status --porcelain)" ] || dirty=true
echo "RESULT old=$old new=$new dirty=$dirty"'

echo "Deploying $SHA to $VM ($NETWORKS)"
OUT="$(printf '%s' "$REMOTE" | gcloud compute ssh "$VM" --project "$PROJECT" --zone "$ZONE" --tunnel-through-iap \
  --command "sudo bash -s -- $(printf '%q ' "$SHA" "$NETWORKS" "$APP_DIR" "$SERVICE_USER")" 2>&1)" || {
  echo "$OUT" >&2
  echo "Deploy failed; metadata not written. Roll back with --sha set to the WAS commit above." >&2
  exit 1
}
echo "$OUT" | grep -E '^(WAS|OK|RESULT) '

RESULT="$(echo "$OUT" | grep -E '^RESULT ' | tail -1)"
NEW="$(echo "$RESULT" | sed -E 's/.* new=([0-9a-f]{40}).*/\1/')"
DIRTY="$(echo "$RESULT" | sed -E 's/.* dirty=(true|false).*/\1/')"
OLD="$(echo "$RESULT" | sed -E 's/.* old=([0-9a-f]{40}).*/\1/')"
[[ "$NEW" =~ ^[0-9a-f]{40}$ && "$DIRTY" =~ ^(true|false)$ ]] || { echo "could not read the deploy result" >&2; exit 1; }

gcloud compute instances add-metadata "$VM" --project "$PROJECT" --zone "$ZONE" \
  --metadata "liquidation-engine-commit=$NEW,liquidation-engine-dirty=$DIRTY" >/dev/null
echo "Recorded liquidation-engine-commit=$NEW (dirty=$DIRTY) on $VM."
echo "Rollback: deploy/release.sh --sha $OLD --networks $NETWORKS"
