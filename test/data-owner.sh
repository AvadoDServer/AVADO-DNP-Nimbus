#!/bin/bash
# A data folder that belongs to root (a backup restore made it) must not stop the client.
#   test/data-owner.sh <image> <user of the client> <client program in the image>
# The client is a stand-in; everything before it is the package's own. The containers
# cannot reach a real AVADO: they have no DNS apart from this test's own network.
IMAGE=$1; U=$2; CLIENT=$3; N=data-owner-$$; FAILED=0
[ -n "$CLIENT" ] || { sed -n 2,5p "$0"; exit 2; }
STUB=$(mktemp "${TMPDIR:-/tmp}/client.XXXXXX"); printf '#!/bin/sh\necho "STAND-IN client runs as $(id -un)"\nexec sleep 1000000\n' >"$STUB"; chmod 755 "$STUB"
R="docker run --dns 127.0.0.1 --platform linux/amd64"
cleanup() { docker rm -fv $N-box $N-pkg >/dev/null 2>&1; docker volume rm $N-data >/dev/null 2>&1; docker network rm $N >/dev/null 2>&1; rm -f "$STUB"; }
trap cleanup EXIT
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: wanted [$3], got [$2]"; FAILED=$((FAILED + 1)); fi; }

docker network create $N >/dev/null
# Stands in for the DAPPMANAGER (the token) and for Geth (any answer will do)
docker run -d --dns 127.0.0.1 --platform linux/amd64 --name $N-box --network $N --network-alias dappmanager.my.ava.do --network-alias ethchain-geth.my.ava.do \
  --entrypoint sh "$IMAGE" -c 'mkdir /www; echo 0xabc123 >/www/jwttoken.txt; python3 -m http.server -d /www 8551 & exec python3 -m http.server -d /www 80' >/dev/null 2>&1

# volume <shell commands that fill /data>: a new volume, as the package makes it
volume() { docker rm -fv $N-pkg >/dev/null 2>&1; docker volume rm $N-data >/dev/null 2>&1; docker volume create $N-data >/dev/null; $R --rm -v $N-data:/data --entrypoint sh "$IMAGE" -c "U=$U; $1" 2>/dev/null; }
start() { docker run -d --dns 127.0.0.1 --platform linux/amd64 --name $N-pkg --network $N -v $N-data:/data -v "$STUB:$CLIENT:ro" "$@" "$IMAGE" >/dev/null 2>&1; }
inside() { docker exec $N-pkg sh -c "$1" 2>&1; }
# waits for a line in the log: <text> <how many times> <seconds>
log() { local end=$((SECONDS + $3)); while [ $SECONDS -lt $end ]; do [ "$(docker logs $N-pkg 2>&1 | grep -v '^+' | grep -c "$1")" -ge "$2" ] && { echo yes; return; }; sleep 0.5; done; echo no; }
given() { docker logs $N-pkg 2>&1 | grep -c '^start: .* belonged to root'; }
SETTINGS='for f in /opt/*/defaultsettings.json; do cp $f /data/settings.json; done; chown $U:$U /data/settings.json'
RESTORED="$SETTINGS; mkdir -p /data/data-mainnet/validator /data/data-mainnet/big; echo key >/data/data-mainnet/validator/key; chown -R \$U:\$U /data/data-mainnet/validator"
OWNERS='stat -c "%n %U:%G %a" /data/data-mainnet /data/data-mainnet/validator /data/data-mainnet/validator/key /data/data-mainnet/big | sed s#/data/data-mainnet#D#'

echo "-- after a restore: the folder belongs to root, the keys in it to $U"
volume "$RESTORED"; start
ok "the client starts" "$(log 'STAND-IN client' 1 40)" yes
ok "it runs as $U" "$(docker logs $N-pkg 2>&1 | grep -v '^+' | grep -o 'STAND-IN client runs as .*' | tail -1)" "STAND-IN client runs as $U"
ok "it has its token" "$(inside 'cat /data/data-mainnet/jwttoken')" 0xabc123
ok "only the folder itself changed hands" "$(inside "$OWNERS" | tr '\n' ' ')" "D $U:$U 755 D/validator $U:$U 755 D/validator/key $U:$U 644 D/big root:root 755 "
ok "supervisord is still process 1" "$(inside 'tr "\0" " " </proc/1/cmdline' | grep -c supervisord)" 1

echo "-- the same container started again"
docker restart -t 20 $N-pkg >/dev/null
ok "the client starts again" "$(log 'STAND-IN client' 2 40)" yes
ok "the folder was given back once, not again" "$(given)" 1

echo "-- a new, empty volume"
volume true; start
ok "the client starts" "$(log 'STAND-IN client' 1 40)" yes
ok "it has its token" "$(inside 'cat /data/data-mainnet/jwttoken')" 0xabc123
ok "the folder belongs to $U" "$(inside 'stat -c %U:%G /data/data-mainnet')" "$U:$U"

echo "-- a normal volume, with things that are not the client's"
volume "$RESTORED; echo 0xold >/data/data-mainnet/jwttoken; chown \$U:\$U /data/data-mainnet /data/data-mainnet/jwttoken; chmod 700 /data/data-mainnet
  ln -s /etc /data/data-link; mkdir /data/data-other /data/backup; chown 1234:1234 /data/data-other; touch /data/data-file; sleep 1.1"
# (no change time for data-mainnet: the start script sets the owner it already has)
ALL='stat -c "%n %u:%g %a" /data/data-mainnet; stat -c "%n %u:%g %a %Z" /data/data-link /data/data-mainnet/big /data/data-other /data/data-file /data/backup'
before=$($R --rm -v $N-data:/data --entrypoint sh "$IMAGE" -c "$ALL"); start
ok "the client starts" "$(log 'STAND-IN client' 1 40)" yes
ok "it has the new token" "$(inside 'cat /data/data-mainnet/jwttoken')" 0xabc123
ok "owners, modes and change times are the same" "$(inside "$ALL")" "$before"
ok "nothing had to be given back" "$(given)" 0
ok "a link is not followed" "$(inside 'stat -c %U:%G /etc')" root:root

echo "-- the folder cannot be given back (no right to change owners)"
volume "$RESTORED"; start --cap-drop CHOWN
ok "the log says why the token does not arrive" "$(log "Waiting for the JWT Token: cannot write /data/data-mainnet/jwttoken.*belongs to root.*runs as $U" 1 40)" yes
ok "the package itself runs" "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' $N-pkg) $(inside 'supervisorctl -c /etc/supervisord.conf status' | grep -c RUNNING | sed 's/^[1-9].*/up/')" "true 0 up"

echo "-- the DAPPMANAGER does not answer yet"
docker stop -t 1 $N-box >/dev/null; volume "$RESTORED; echo '{\"network\":\"mainnet\"}' >/data/settings.json; chown \$U:\$U /data/settings.json"
start --add-host ethchain-geth.my.ava.do:127.0.0.1
ok "the log says it waits" "$(log 'Waiting for the JWT Token: curl' 1 130)" yes
docker start $N-box >/dev/null
ok "the client starts once it answers" "$(log 'STAND-IN client' 1 40)" yes

[ $FAILED = 0 ] && echo "all passed" || { echo "$FAILED FAILED"; docker logs --tail 15 $N-pkg 2>&1 | cut -c1-200; exit 1; }
