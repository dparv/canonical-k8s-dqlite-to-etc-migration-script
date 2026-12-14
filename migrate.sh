#!/bin/bash
# Driver: runs dqlite2etcd-ha.sh across all units of a Juju k8s application.
#   migrate.sh <app> push|prep|migrate|verify|run <unit|all|seed|others> <phase>
# JUJU_MODEL must be set. The leader unit is used as the seed.
set -euo pipefail
APP=${1:?app}; CMD=${2:?command}
HERE=$(cd "$(dirname "$0")" && pwd)
jx() { juju exec --unit "$1" --wait=20m -- "$2" 2>&1 | grep -v "snap warn" || true; return ${PIPESTATUS[0]}; }
UNITS=$(juju status "$APP" --format json | python3 -c 'import sys,json; a=json.load(sys.stdin)["applications"]["'$APP'"]["units"]; l=[u for u in a if a[u].get("leader")]; print(" ".join(l+sorted(u for u in a if u not in l)))')
SEED_UNIT=${UNITS%% *}; OTHERS=${UNITS#* }; [ "$OTHERS" = "$UNITS" ] && OTHERS=""
MEMBERS=""
for u in $UNITS; do
  m=$(juju exec --unit $u -- 'echo "$(hostname)=$(sed -n "s/^--advertise-address=\"\(.*\)\"$/\1/p" /var/snap/k8s/common/args/kube-apiserver)"' 2>/dev/null | grep = | tail -1)
  MEMBERS="${MEMBERS:+$MEMBERS,}$m"
done
echo "app=$APP seed=$SEED_UNIT others=[$OTHERS]"; echo "MEMBERS=$MEMBERS"
run() { # targets phase
  local t=$1 ph=$2 us
  case $t in all) us=$UNITS;; seed) us=$SEED_UNIT;; others) us=$OTHERS;; *) us=$t;; esac
  for u in $us; do
    echo "##### $(date +%T) $u $ph"
    jx $u "MEMBERS=$MEMBERS /root/dqlite2etcd-ha.sh $ph" | cut -c1-220 || { echo "FAILED: $u $ph"; exit 1; }
  done
}
case $CMD in
push)
  B=$(base64 -w0 "$HERE/dqlite2etcd-ha.sh")
  for u in $UNITS; do jx $u "echo $B | base64 -d > /root/dqlite2etcd-ha.sh; chmod 700 /root/dqlite2etcd-ha.sh; sha256sum /root/dqlite2etcd-ha.sh | cut -c1-16"; done
  ;;
prep)     # no downtime
  run all backup; run seed tools; run seed pki-ca; run all pki-node ;;
migrate)  # API downtime from stop-cp until start-cp
  run all stop-cp; run seed dump; run all stop-dq; run seed load
  for u in $OTHERS; do run $u join; done
  run seed flip; run all start-cp ;;
verify)   run all verify ;;
run)      run "${3:?target}" "${4:?phase}" ;;
*) echo "unknown command $CMD"; exit 1 ;;
esac
