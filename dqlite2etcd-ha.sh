#!/bin/bash
# Unsupported in-place conversion of a Canonical Kubernetes 1.35 control plane
# (1..n control-plane nodes, no workers) from k8s-dqlite to snap-managed etcd.
# Run as root. MEMBERS must list every control-plane node: "name1=ip1,name2=ip2,..."
# The FIRST node in MEMBERS is the "seed" (holds the dump and loads it).
#
# Order (phase -> where):
#   backup    all nodes
#   tools     seed            (download etcdutl matching the snap's etcd version)
#   pki-ca    seed            (CA + apiserver client cert, stored in k8sd's replicated config)
#   pki-node  all nodes       (server/peer certs from that CA; etcd args file on the seed)
#   --- downtime starts ---
#   stop-cp   all nodes       (records the current revision, stops kube-apiserver, controller-manager, scheduler)
#   dump      seed            (all keys out of k8s-dqlite)
#   stop-dq   all nodes       (stop+disable k8s-dqlite, cold backup, move its dir away)
#   load      seed            (throwaway local etcd -> restore keys -> etcdutl restore with bumped revision -> etcd service)
#   join      other nodes, ONE AT A TIME (add as learner, start etcd, promote)
#   flip      seed            (k8sd datastore type -> etcd)
#   start-cp  all nodes       (apiserver args, restart k8sd, start control plane)
#   --- downtime ends ---
#   verify    any node
set -euo pipefail
: "${MEMBERS:?set MEMBERS=name1=ip1,name2=ip2,...}"
W=/root/dqlite2etcd
SC=/var/snap/k8s/common
S=/snap/k8s/current
ARGS=$SC/args
PKI=/etc/kubernetes/pki
STATE=$SC/var/lib/k8sd/state
DQ=$SC/var/lib/k8s-dqlite
ETCD_DIR=$SC/var/lib/etcd
NODE=$(hostname)
IP=$(echo "$MEMBERS" | tr ',' '\n' | sed -n "s/^$NODE=//p")
[ -n "$IP" ] || { echo "$NODE not in MEMBERS"; exit 1; }
SEED=$(echo "$MEMBERS" | cut -d, -f1 | cut -d= -f1)
SEED_IP=$(echo "$MEMBERS" | cut -d, -f1 | cut -d= -f2)
T=$(uname -m)-linux-gnu
SNAPLIBS="$S/lib:$S/usr/lib:$S/lib/$T:$S/usr/lib/$T"
sn() { LD_LIBRARY_PATH="$SNAPLIBS" "$@"; }   # snap binaries need snap libs; system tools must not see them
ksql() { $S/bin/k8sd sql --state-dir $STATE "$1"; }
ecurl() { curl -s --cacert $PKI/etcd/ca.crt --cert $PKI/etcd/server.crt --key $PKI/etcd/server.key "$@"; }
b64() { printf '%s' "$1" | base64 -w0; }
COUNT='{"key":"AA==","range_end":"AA==","count_only":true}'
write_etcd_args() { # $1 initial-cluster  $2 new|existing
  cat > $ARGS/etcd <<EOF
--advertise-client-urls="https://$IP:2379"
--auto-tls="false"
--cert-file="$PKI/etcd/server.crt"
--client-cert-auth="true"
--data-dir="$ETCD_DIR/data"
--initial-advertise-peer-urls="https://$IP:2380"
--initial-cluster="$1"
--initial-cluster-state="$2"
--key-file="$PKI/etcd/server.key"
--listen-client-urls="https://$IP:2379,https://127.0.0.1:2379"
--listen-peer-urls="https://$IP:2380"
--name="$NODE"
--peer-auto-tls="false"
--peer-cert-file="$PKI/etcd/peer.crt"
--peer-client-cert-auth="true"
--peer-key-file="$PKI/etcd/peer.key"
--peer-trusted-ca-file="$PKI/etcd/ca.crt"
--trusted-ca-file="$PKI/etcd/ca.crt"
EOF
  chmod 600 $ARGS/etcd; grep -E "initial-cluster|name=" $ARGS/etcd
}
members_py='import sys,json; print([(m.get("name"), m.get("isLearner", False)) for m in json.load(sys.stdin)["members"]])'
seed_only() { [ "$NODE" = "$SEED" ] || { echo "phase $1 runs on the seed ($SEED) only"; exit 1; }; }
mkdir -p $W; chmod 700 $W
echo "== node=$NODE ip=$IP seed=$SEED phase=${1:-}"

case "${1:-}" in
backup)
  mkdir -p $W/backup
  tar -C $SC -czf $W/backup/args.tgz args
  tar -C /etc -czf $W/backup/etc-kubernetes.tgz kubernetes
  tar -C $SC/var/lib --warning=no-file-ignored -czf $W/backup/k8sd.tgz k8sd 2>/dev/null || true
  ls -la $W/backup | tail -n +2
  ;;

pki-ca)
  seed_only pki-ca
  [ "$(ksql "SELECT json_extract(value, '\$.datastore.type') FROM cluster_configs WHERE key = 'v1alpha2'")" = "[[k8s-dqlite]]" ] || { echo "datastore type is not k8s-dqlite"; exit 1; }
  mkdir -p $W/pki; cd $W/pki
  openssl genrsa -traditional -out ca.key 2048 2>/dev/null
  openssl req -x509 -new -key ca.key -out ca.crt -days 7300 -subj "/CN=etcd-ca" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign"
  openssl genrsa -traditional -out apiserver-etcd-client.key 2048 2>/dev/null
  openssl req -new -key apiserver-etcd-client.key -subj "/CN=kube-apiserver-etcd-client" -out c.csr
  printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=clientAuth\n' > c.ext
  openssl x509 -req -in c.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 7300 -extfile c.ext -out apiserver-etcd-client.crt 2>/dev/null
  python3 - > $W/pki.sql <<EOF
def q(p): return open("$W/pki/"+p).read().replace("'", "''")
print("UPDATE cluster_configs SET value = json_set(value, "
      "'\$.datastore.\"etcd-port\"', 2379, '\$.datastore.\"etcd-peer-port\"', 2380, "
      "'\$.datastore.\"etcd-ca-crt\"', '%s', '\$.datastore.\"etcd-ca-key\"', '%s', "
      "'\$.datastore.\"etcd-apiserver-client-crt\"', '%s', '\$.datastore.\"etcd-apiserver-client-key\"', '%s') WHERE key = 'v1alpha2'"
      % (q("ca.crt"), q("ca.key"), q("apiserver-etcd-client.crt"), q("apiserver-etcd-client.key")), end="")
EOF
  chmod 600 $W/pki.sql
  grep -q ';' $W/pki.sql && { echo "semicolon in SQL, refusing"; exit 1; }
  ksql "$(cat $W/pki.sql)" >/dev/null
  ksql "SELECT json_extract(value, '\$.datastore.type'), length(json_extract(value, '\$.datastore.\"etcd-ca-key\"')) FROM cluster_configs WHERE key = 'v1alpha2'"
  ;;

pki-node)
  mkdir -p $W/pki; cd $W/pki
  get() { ksql "SELECT json_extract(value, '\$.datastore.\"$1\"') FROM cluster_configs WHERE key = 'v1alpha2'" | python3 -c 'import sys; s=sys.stdin.read().strip(); assert s.startswith("[[") and s.endswith("]]"); sys.stdout.write(s[2:-2].strip()+"\n")'; }
  get etcd-ca-crt > ca.crt; get etcd-ca-key > ca.key
  get etcd-apiserver-client-crt > apiserver-etcd-client.crt; get etcd-apiserver-client-key > apiserver-etcd-client.key
  chmod 600 *.key
  [ "$(openssl x509 -in ca.crt -noout -pubkey | sha256sum)" = "$(openssl pkey -in ca.key -pubout | sha256sum)" ] || { echo "CA cert/key mismatch"; exit 1; }
  for n in server:kube-etcd peer:kube-etcd-peer; do
    f=${n%%:*}; cn=${n##*:}
    openssl genrsa -traditional -out $f.key 2048 2>/dev/null
    openssl req -new -key $f.key -subj "/CN=$cn" -out $f.csr
    printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=DNS:%s,IP:%s,IP:127.0.0.1,IP:::1\n' "$NODE" "$IP" > $f.ext
    openssl x509 -req -in $f.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 7300 -extfile $f.ext -out $f.crt 2>/dev/null
  done
  openssl verify -CAfile ca.crt server.crt peer.crt apiserver-etcd-client.crt
  mkdir -p $PKI/etcd; chmod 700 $PKI/etcd
  install -m 600 ca.crt server.crt server.key peer.crt peer.key $PKI/etcd/
  install -m 600 apiserver-etcd-client.crt apiserver-etcd-client.key $PKI/
  [ "$NODE" != "$SEED" ] || write_etcd_args "$NODE=https://$IP:2380" new   # other nodes get theirs in the join phase
  ;;

tools)
  seed_only tools
  V=$(sn $S/bin/etcd --version | sed -n 's/^etcd Version: //p')
  mkdir -p $W/bin $W/dl; cd $W/dl
  U=https://github.com/etcd-io/etcd/releases/download/v$V
  curl -fsSL -O $U/etcd-v$V-linux-amd64.tar.gz -O $U/SHA256SUMS
  grep " etcd-v$V-linux-amd64.tar.gz\$" SHA256SUMS | sha256sum -c -
  tar -xzf etcd-v$V-linux-amd64.tar.gz --strip-components=1 -C $W/bin etcd-v$V-linux-amd64/etcdutl
  $W/bin/etcdutl version
  ;;

stop-cp)
  if systemctl is-active --quiet snap.k8s.kube-apiserver; then
    # highest revision any client may have seen; the new etcd must start above it
    $S/bin/kubectl --kubeconfig /etc/kubernetes/admin.conf get --raw '/api/v1/namespaces?limit=1' | python3 -c 'import sys,json; print(int(json.load(sys.stdin)["metadata"]["resourceVersion"]))' > $W/old-rev.tmp && mv $W/old-rev.tmp $W/old-rev
  fi
  [ "$(cat $W/old-rev 2>/dev/null || echo 0)" -gt 0 ] || { echo "could not record the current revision, refusing to stop"; exit 1; }
  echo "revision before stop: $(cat $W/old-rev)"
  snap stop k8s.kube-apiserver k8s.kube-controller-manager k8s.kube-scheduler
  ;;

dump)
  seed_only dump
  rm -rf $W/dump; mkdir -p $W/dump
  sn $S/bin/k8s-dqlite migrator --mode backup-dqlite --endpoint "unix://$DQ/k8s-dqlite.sock" --db-dir $W/dump > $W/dump.log 2>&1 || { tail -5 $W/dump.log; exit 1; }
  echo "dumped keys: $(ls $W/dump | grep -c '\.key$')  data files: $(ls $W/dump | grep -c '\.data$')  size: $(du -sh $W/dump | cut -f1)"
  echo "largest value: $(ls -S -l $W/dump | sed -n 2p | awk '{print $5, $9}')"
  ;;

stop-dq)
  [ "$NODE" != "$SEED" ] || [ -n "$(ls $W/dump 2>/dev/null | head -1)" ] || { echo "no dump on seed yet, refusing"; exit 1; }
  systemctl is-active --quiet snap.k8s.kube-apiserver && { echo "apiserver is running, refusing"; exit 1; }
  snap stop --disable k8s.k8s-dqlite
  mkdir -p $W/backup
  tar -C $SC/var/lib -czf $W/backup/k8s-dqlite-cold.tgz k8s-dqlite
  mv $DQ $W/k8s-dqlite.old
  ls -la $W/backup/k8s-dqlite-cold.tgz
  ;;

load)
  seed_only load
  systemctl is-active --quiet snap.k8s.etcd && { echo "etcd service is running, refusing"; exit 1; }
  systemctl is-active --quiet snap.k8s.kube-apiserver && { echo "apiserver is running, refusing"; exit 1; }
  [ -x $W/bin/etcdutl ] || { echo "run the tools phase first"; exit 1; }
  OLDREV=$(cat $W/old-rev); [ "$OLDREV" -gt 0 ]
  # 1. throwaway single-member etcd on localhost, plaintext: the migrator cannot do TLS
  TMP=$W/tmp-etcd; rm -rf $TMP
  LD_LIBRARY_PATH="$SNAPLIBS" $S/bin/etcd --name tmp --data-dir $TMP \
    --listen-client-urls http://127.0.0.1:12379 --advertise-client-urls http://127.0.0.1:12379 \
    --listen-peer-urls http://127.0.0.1:12380 --initial-advertise-peer-urls http://127.0.0.1:12380 \
    --initial-cluster tmp=http://127.0.0.1:12380 --max-request-bytes 16777216 > $W/etcd-load.log 2>&1 &
  EP=$!
  trap 'kill $EP 2>/dev/null; wait $EP 2>/dev/null || true' EXIT
  for i in $(seq 1 60); do curl -s http://127.0.0.1:12379/health | grep -q '"true"' && break; sleep 1; done
  curl -s http://127.0.0.1:12379/health | grep -q '"true"' || { echo "temporary etcd not healthy"; tail -5 $W/etcd-load.log | cut -c1-300; exit 1; }
  sn $S/bin/k8s-dqlite migrator --mode restore-etcd --endpoint http://127.0.0.1:12379 --db-dir $W/dump > $W/restore.log 2>&1 || { tail $W/restore.log; exit 1; }
  ERRS=$(grep -c -i -E 'fail|error' $W/restore.log || true)
  GOT=$(curl -s http://127.0.0.1:12379/v3/kv/range -d "$COUNT" | sed -E 's/.*"count":"([0-9]+)".*/\1/')
  WANT=$(ls $W/dump | grep -c '\.key$')
  echo "restored keys: $GOT of $WANT, restore log errors: $ERRS"
  [ "$GOT" = "$WANT" ] && [ "$ERRS" = 0 ] || { echo "restore incomplete, refusing"; exit 1; }
  # events carried a TTL in dqlite; the copy drops leases, so remove them instead of keeping them forever
  echo "events deleted: $(curl -s http://127.0.0.1:12379/v3/kv/deleterange -d "{\"key\":\"$(b64 /registry/events/)\",\"range_end\":\"$(b64 /registry/events0)\"}" | sed -E 's/.*"deleted":"([0-9]+)".*/\1/')"
  kill $EP; wait $EP 2>/dev/null || true; trap - EXIT
  for i in $(seq 1 20); do ss -ltn | grep -q ':12380 ' || break; sleep 1; done
  # 2. rebuild the real data dir from that db with the revision bumped above anything clients saw
  #    on dqlite, and everything below marked compacted, so stale watches get "410 Gone" and relist
  rm -rf $ETCD_DIR/data; mkdir -p $ETCD_DIR; chmod 700 $ETCD_DIR
  $W/bin/etcdutl snapshot restore $TMP/member/snap/db --skip-hash-check --data-dir $ETCD_DIR/data \
    --name "$NODE" --initial-cluster "$NODE=https://$IP:2380" --initial-advertise-peer-urls "https://$IP:2380" \
    --bump-revision $((OLDREV + 100000)) --mark-compacted > $W/etcdutl-restore.log 2>&1 || { tail -5 $W/etcdutl-restore.log; exit 1; }
  chmod 700 $ETCD_DIR/data; rm -rf $TMP
  snap start --enable k8s.etcd
  for i in $(seq 1 60); do ecurl https://127.0.0.1:2379/health | grep -q '"true"' && break; sleep 1; done
  ecurl https://127.0.0.1:2379/health; echo
  R=$(ecurl https://127.0.0.1:2379/v3/kv/range -d "$COUNT")
  echo "old dqlite revision: $OLDREV   new etcd revision: $(echo "$R" | sed -E 's/.*"revision":"([0-9]+)".*/\1/')   keys: $(echo "$R" | sed -E 's/.*"count":"([0-9]+)".*/\1/')"
  ;;

join)
  [ "$NODE" != "$SEED" ] || { echo "the seed uses the load phase"; exit 1; }
  systemctl is-active --quiet snap.k8s.kube-apiserver && { echo "apiserver is running, refusing"; exit 1; }
  SE=https://$SEED_IP:2379
  ecurl $SE/health | grep -q '"true"' || { echo "seed etcd not healthy"; exit 1; }
  ML() { ecurl $SE/v3/cluster/member/list -d '{}'; }
  myid() { ML | python3 -c 'import sys,json; print("".join(m["ID"] for m in json.load(sys.stdin)["members"] if "https://'$IP':2380" in m.get("peerURLs",[])))'; }
  if [ -z "$(myid)" ]; then
    snap stop --disable k8s.etcd 2>/dev/null || true
    ecurl $SE/v3/cluster/member/add -d "{\"peerURLs\":[\"https://$IP:2380\"],\"isLearner\":true}" | grep -q '"member"' || { echo "member add failed"; exit 1; }
    rm -rf $ETCD_DIR/data; mkdir -p $ETCD_DIR; chmod 700 $ETCD_DIR
  fi
  IC=$(ML | python3 -c 'import sys,json; print(",".join("%s=%s" % (m.get("name") or "'$NODE'", m["peerURLs"][0]) for m in json.load(sys.stdin)["members"]))')
  write_etcd_args "$IC" existing
  snap start --enable k8s.etcd
  ID=$(myid)
  for i in $(seq 1 90); do
    ML | python3 -c 'import sys,json; sys.exit(0 if any(m["ID"]=="'$ID'" and not m.get("isLearner") for m in json.load(sys.stdin)["members"]) else 1)' && break
    ecurl $SE/v3/cluster/member/promote -d "{\"ID\":\"$ID\"}" > $W/promote.log 2>&1 || true
    sleep 2
  done
  for i in $(seq 1 30); do ecurl https://127.0.0.1:2379/health | grep -q '"true"' && break; sleep 1; done
  ecurl https://127.0.0.1:2379/health; echo
  echo "members: $(ML | python3 -c "$members_py")"
  ML | python3 -c 'import sys,json; sys.exit(0 if any(m["ID"]=="'$ID'" and not m.get("isLearner") for m in json.load(sys.stdin)["members"]) else 1)' || { echo "still a learner: $(cut -c1-200 $W/promote.log)"; exit 1; }
  ;;

flip)
  seed_only flip
  ecurl https://127.0.0.1:2379/health | grep -q '"true"' || { echo "etcd not healthy, refusing"; exit 1; }
  ksql "UPDATE cluster_configs SET value = json_remove(json_set(value, '\$.datastore.type', 'etcd'), '\$.datastore.\"k8s-dqlite-port\"', '\$.datastore.\"k8s-dqlite-crt\"', '\$.datastore.\"k8s-dqlite-key\"') WHERE key = 'v1alpha2'" >/dev/null
  ksql "SELECT json_extract(value, '\$.datastore.type'), length(json_extract(value, '\$.datastore.\"etcd-ca-key\"')), json_extract(value, '\$.datastore.\"k8s-dqlite-port\"') FROM cluster_configs WHERE key = 'v1alpha2'"
  ;;

start-cp)
  ecurl https://127.0.0.1:2379/health | grep -q '"true"' || { echo "local etcd not healthy, refusing"; exit 1; }
  [ "$(ksql "SELECT json_extract(value, '\$.datastore.type') FROM cluster_configs WHERE key = 'v1alpha2'")" = "[[etcd]]" ] || { echo "k8sd datastore type not flipped yet"; exit 1; }
  A=$ARGS/kube-apiserver
  sed -i -e '/^--etcd-servers=/d' -e '/^--etcd-healthcheck-timeout=/d' -e '/^--etcd-cafile=/d' -e '/^--etcd-certfile=/d' -e '/^--etcd-keyfile=/d' $A
  FG=$(sed -n 's/^--feature-gates="\(.*\)"$/\1/p' $A | tr ',' '\n' | grep -v -E '^(DetectCacheInconsistency|ListFromCacheSnapshot|SizeBasedListCostEstimate)=false$' | paste -sd, || true)
  sed -i '/^--feature-gates=/d' $A
  [ -n "$FG" ] && echo "--feature-gates=\"$FG\"" >> $A
  cat >> $A <<EOF
--etcd-cafile="$PKI/etcd/ca.crt"
--etcd-certfile="$PKI/apiserver-etcd-client.crt"
--etcd-keyfile="$PKI/apiserver-etcd-client.key"
--etcd-servers="https://127.0.0.1:2379"
EOF
  sort -o $A $A
  snap restart k8s.k8sd
  # k8sd starts the control plane itself on start; only step in if it has not after a while
  for i in $(seq 1 12); do
    sleep 5
    systemctl is-active --quiet snap.k8s.kube-apiserver snap.k8s.kube-controller-manager snap.k8s.kube-scheduler && break
    [ $i -ge 4 ] && { snap start k8s.kube-apiserver k8s.kube-controller-manager k8s.kube-scheduler 2>&1 || true; }
  done
  systemctl is-active snap.k8s.kube-apiserver snap.k8s.kube-controller-manager snap.k8s.kube-scheduler | paste -sd' '
  ;;

verify)
  K="$S/bin/kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=20s"
  snap services k8s | grep -E "etcd|dqlite|apiserver |k8sd"
  /snap/bin/k8s status | head -5 || true
  $K get nodes || true
  $K get pods -A --no-headers | grep -v -E 'Running|Completed' || echo "all pods Running/Completed"
  ls $SC/var/lib/
  echo "members: $(ecurl https://127.0.0.1:2379/v3/cluster/member/list -d '{}' | python3 -c "$members_py")"
  echo "etcd keys: $(ecurl https://127.0.0.1:2379/v3/kv/range -d "$COUNT" | sed -E 's/.*"count":"([0-9]+)".*/\1/')"
  ;;
*) echo "usage: MEMBERS=... $0 backup|tools|pki-ca|pki-node|stop-cp|dump|stop-dq|load|join|flip|start-cp|verify"; exit 1;;
esac
