#!/bin/bash
# Nimbus must never start at the very beginning of the chain (weeks of syncing) because
# the download of its starting point did not work or was cut off.
#   test/checkpoint-sync.sh <image> [start script to test instead of the one in the image]
# The client is a stand-in that behaves like Nimbus: it makes its database folder before
# the download, and without a complete one it starts from genesis. The containers cannot
# reach a real AVADO or the internet.
IMAGE=$1; SCRIPT=$2; CLIENT=/home/user/nimbus-eth2/build/nimbus_beacon_node; N=checkpoint-$$; FAILED=0
[ -n "$IMAGE" ] || { sed -n 2,7p "$0"; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/checkpoint.XXXXXX"); chmod 755 "$T"
cat >"$T/client" <<'STUB'
#!/bin/bash
for a in "$@"; do case $a in --data-dir=*) D=${a#*=} ;; --trusted-node-url=*) URL=${a#*=} ;; esac; done
if [ "$1" = trustedNodeSync ]; then
  echo "ASKED [$URL]"; mkdir -p "$D/db"; echo half >"$D/db/nbc.sqlite3"
  case "$(cat /data/internet)" in
  off) echo "ERR Unable to download checkpoint state"; exit 1 ;;
  slow) sleep 1000 ;;
  only:*) [ "only:$URL" = "$(cat /data/internet)" ] || exit 1 ;;
  esac
  echo recent >"$D/db/nbc.sqlite3"; exit 0
fi
if grep -q "recent\|old" "$D/db/nbc.sqlite3" 2>/dev/null; then echo "CLIENT starts with a $(cat "$D/db/nbc.sqlite3") database"
else mkdir -p "$D/db"; echo genesis >"$D/db/nbc.sqlite3"; echo "CLIENT starts from genesis"; fi
exec sleep 1000000
STUB
chmod 755 "$T/client"
cleanup() { docker rm -fv $N-box $(docker ps -aq --filter "name=$N-") >/dev/null 2>&1; docker volume rm $(docker volume ls -q --filter "name=$N-") >/dev/null 2>&1; docker network rm $N >/dev/null 2>&1; rm -f "$T/client" "$T"/out.*; rmdir "$T"; }
trap cleanup EXIT
docker network create $N >/dev/null
# Stands in for the DAPPMANAGER (the token) and for Geth (any answer will do)
docker run -d --dns 127.0.0.1 --platform linux/amd64 --name $N-box --network $N --network-alias dappmanager.my.ava.do --network-alias ethchain-geth.my.ava.do \
  --entrypoint sh "$IMAGE" -c 'mkdir /www; echo 0xabc123 >/www/jwttoken.txt; python3 -m http.server -d /www 8551 & exec python3 -m http.server -d /www 80' >/dev/null 2>&1

# Each case runs in its own container and volume, all at the same time. C is its name.
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: wanted [$3], got [$2]"; fi; }
volume() { docker volume create $N-$C >/dev/null; docker run --rm --dns 127.0.0.1 --platform linux/amd64 -v $N-$C:/data --entrypoint sh "$IMAGE" -c "
  cp /opt/nimbus/defaultsettings.json /data/settings.json; D=/data/data-mainnet; mkdir -p \$D/validators/0xaa \$D/secrets; echo key >\$D/validators/0xaa/keystore.json; echo protection >\$D/validators/slashing_protection.sqlite3; echo pw >\$D/secrets/0xaa
  $1
  chown -R user:user /data" 2>/dev/null; }
start() { docker run -d --dns 127.0.0.1 --platform linux/amd64 --name $N-$C --network $N -v $N-$C:/data -v "$T/client:$CLIENT:ro" ${SCRIPT:+-v "$SCRIPT:/opt/nimbus/startNimbus.sh:ro"} "$IMAGE" >/dev/null 2>&1; }
inside() { docker exec $N-$C sh -c "$1" 2>&1; }
lines() { docker logs $N-$C 2>&1 | grep -v '^+'; }
# waits for a line in the log: <text> <how many times> <seconds>
log() { local end=$((SECONDS + $3)); while [ $SECONDS -lt $end ]; do [ "$(lines | grep -c "$1")" -ge "$2" ] && { echo yes; return; }; sleep 0.5; done; echo no; }
keys() { ok "the keys and the slashing protection are untouched" "$(inside 'cd /data/data-mainnet; cat validators/0xaa/keystore.json validators/slashing_protection.sqlite3 secrets/0xaa' | tr '\n' ' ')" "key protection pw "; }
asked() { lines | grep -o 'ASKED .*'; }

new_box() { volume 'echo on >/data/internet'; start
  ok "a normal first start: the client gets a recent database" "$(log 'CLIENT starts with a recent database' 1 60)" yes
  ok "it asked the server from the settings, once" "$(asked)" "ASKED [https://sync-mainnet.beaconcha.in]"
  ok "nothing is left behind" "$(inside 'ls /data/data-mainnet | tr "\n" " "')" "db jwttoken keymanagertoken secrets validators "; keys; }
no_internet() { volume 'echo off >/data/internet'; start
  ok "without internet the log says what is wrong" "$(log 'Is the AVADO connected to the internet' 2 60)" yes
  ok "the client does not start from genesis" "$(lines | grep -c CLIENT)" 0
  ok "no half-made database is left" "$(inside 'ls -d /data/data-mainnet/db' | grep -c 'No such file')" 1
  inside 'echo on >/data/internet' >/dev/null
  ok "internet back: it starts by itself with a recent database" "$(log 'CLIENT starts with a recent database' 1 60)" yes; keys; }
cut_off() { volume 'echo slow >/data/internet'; start
  ok "the download runs" "$(log 'ASKED' 1 60)" yes; docker kill $N-$C >/dev/null
  docker run --rm --dns 127.0.0.1 --platform linux/amd64 -v $N-$C:/data --entrypoint sh "$IMAGE" -c 'echo on >/data/internet' 2>/dev/null; docker start $N-$C >/dev/null
  ok "power cut during the download: the next start downloads again" "$(log 'CLIENT starts' 1 60; lines | grep -o 'CLIENT .*')" "yes
CLIENT starts with a recent database"; keys; }
restart_while_waiting() { volume 'echo slow >/data/internet'; start
  log 'ASKED' 1 60 >/dev/null; inside 'echo on >/data/internet' >/dev/null
  local t=$SECONDS; inside 'supervisorctl -c /etc/supervisord.conf restart nimbus' >/dev/null
  ok "Restart during the download: quick, and with a recent database" "$([ $((SECONDS - t)) -lt 30 ] && echo quick) $(log 'CLIENT starts with a recent database' 1 60)" "quick yes"
  ok "no old download keeps running" "$(inside 'ps ax' | grep -c '[t]rustedNodeSync')" 0; keys; }
running_box() { volume 'echo off >/data/internet; mkdir $D/db; echo old >$D/db/nbc.sqlite3; touch -d 2020-01-01 $D/db/nbc.sqlite3 $D/db'; start
  ok "a box with a database starts right away, also without internet" "$(log 'CLIENT starts with a old database' 1 60)" yes
  ok "its database is not touched" "$(inside 'stat -c %y /data/data-mainnet/db/nbc.sqlite3 /data/data-mainnet/db' | cut -c1-10 | tr '\n' ' ')" "2020-01-01 2020-01-01 "
  ok "it downloads nothing" "$(asked | wc -l | tr -d ' ')" 0; keys; }
dead_server() { volume 'echo only:https://sync-mainnet.beaconcha.in >/data/internet; sed -i "s#https://sync-mainnet.beaconcha.in#https://snapshots.ava.do/state.ssz#" /data/settings.json; cp /data/settings.json /data/before'; start
  ok "the saved server does not work any more: another one is used" "$(log 'CLIENT starts with a recent database' 1 90)" yes
  ok "the saved one was asked first" "$(asked | head -1)" "ASKED [https://snapshots.ava.do/state.ssz]"
  ok "the settings are not changed" "$(inside 'cmp /data/settings.json /data/before && echo same')" same; keys; }
no_address() { volume 'echo on >/data/internet; jq ".initial_state = \"\"" /opt/nimbus/defaultsettings.json >/data/settings.json'; start
  ok "no address in the settings: the normal server is used" "$(log 'CLIENT starts with a recent database' 1 60; asked)" "yes
ASKED [https://sync-mainnet.beaconcha.in]"; keys; }
stubborn() { volume 'echo on >/data/internet; mkdir -p $D/db; echo half >$D/db/nbc.sqlite3; touch $D/checkpoint-sync-unfinished'; start
  ok "an unfinished download from before is thrown away" "$(log 'CLIENT starts with a recent database' 1 60)" yes
  docker restart -t 20 $N-$C >/dev/null
  ok "the next start keeps the database and downloads nothing" "$(log 'CLIENT starts with a recent database' 2 60) $(asked | wc -l | tr -d ' ')" "yes 1"; keys; }

CASES="new_box no_internet cut_off restart_while_waiting running_box dead_server no_address stubborn"
for C in $CASES; do ($C >"$T/out.$C" 2>&1) & done; wait $(jobs -p)
for C in $CASES; do echo "-- $C"; cat "$T/out.$C"; done
FAILED=$(cat "$T"/out.* | grep -c '^FAIL'); [ "$FAILED" = 0 ] && echo "all passed" || { echo "$FAILED FAILED"; exit 1; }
