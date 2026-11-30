#!/usr/bin/env bash
# Deploy a commit on main to the liquidation-engine VM and record it for #surge-releases.
#
#   deploy/release.sh                          # origin/main head, mainnet then signet
#   deploy/release.sh --sha 9f7b647 --networks mainnet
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

for n in ${NETWORKS//,/ }; do
  case "$n" in mainnet|signet) ;; *) echo "unknown network: $n" >&2; exit 64 ;; esac
done
if [ -z "$SHA" ]; then
  SHA="$(git ls-remote https://github.com/surgecredit/surge-liquidation-engine.git refs/heads/main | cut -f1)"
fi
[[ "$SHA" =~ ^[0-9a-f]{7,40}$ ]] || { echo "bad sha: $SHA" >&2; exit 64; }

# Runs on the VM as root. Refuses a dirty checkout or a commit that is not on origin/main.
# shellcheck disable=SC2016  # expanded on the VM, not here
REMOTE='set -euo pipefail
sha="$1"; networks="$2"; dir="$3"; user="$4"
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
if ! g diff --quiet "$old" "$new" -- package.json package-lock.json; then
  sudo -u "$user" npm ci --omit=dev --no-audit --no-fund >/dev/null
fi
for n in ${networks//,/ }; do
  since="$(date -u "+%Y-%m-%d %H:%M:%S")"
  systemctl restart "surge-engine@$n"
  ok=""
  for _ in $(seq 1 24); do
    sleep 5
    systemctl is-active -q "surge-engine@$n" || { echo "FAIL surge-engine@$n not active" >&2; exit 1; }
    if journalctl -u "surge-engine@$n" --since "$since UTC" --no-pager -o cat | grep -qE "Poll [0-9]+:"; then ok=1; break; fi
  done
  [ -n "$ok" ] || { echo "FAIL surge-engine@$n did not poll within 120 s" >&2; exit 1; }
  errs="$(journalctl -u "surge-engine@$n" --since "$since UTC" --no-pager -o cat | grep -cE "\[ERR\]" || true)"
  echo "OK surge-engine@$n polling, $errs error line(s) since restart"
done
dirty=false; [ -z "$(g status --porcelain)" ] || dirty=true
echo "RESULT old=$old new=$new dirty=$dirty"'

echo "Deploying $SHA to $VM ($NETWORKS)"
OUT="$(printf '%s' "$REMOTE" | gcloud compute ssh "$VM" --project "$PROJECT" --zone "$ZONE" --tunnel-through-iap \
  --command "sudo bash -s -- '$SHA' '$NETWORKS' '$APP_DIR' '$SERVICE_USER'" 2>&1)" || {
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
