#!/bin/bash

SETTINGSFILE=$1

if [ ! -f "${SETTINGSFILE}" ]; then
  echo "Starting with default settings"
  cp /opt/nimbus/defaultsettings.json ${SETTINGSFILE}
  FRESH_SETTINGS=true
fi

NETWORK=$(cat ${SETTINGSFILE} | jq '."network"' | tr -d '"')

# Execution engine auto-detection. The default settings name Geth, so a box running
# another execution client needed a manual pick in the wizard. On a fresh install use
# the engine that actually answers; on an existing install only switch when the
# configured engine's package is gone (its hostname stops resolving) and exactly one
# other known engine answers, so an installed engine that is slow to start is kept.
# The candidates match the execution engines the wizard offers for each network.
case ${NETWORK} in
"mainnet")
  EE_CANDIDATES="ethchain-geth.public.dappnode.eth|http://ethchain-geth.my.ava.do:8551 avado-dnp-nethermind.public.dappnode.eth|http://avado-dnp-nethermind.my.ava.do:8551"
  ;;
"prater")
  EE_CANDIDATES="goerli-geth.avado.dnp.dappnode.eth|http://goerli-geth.my.ava.do:8551 nethermind-goerli.avado.dnp.dappnode.eth|http://nethermind-goerli.my.ava.do:8551"
  ;;
"holesky")
  EE_CANDIDATES="holesky-geth.avado.dnp.dappnode.eth|http://holesky-geth.my.ava.do:8551"
  ;;
"gnosis")
  EE_CANDIDATES="nethermind-gnosis.avado.dnp.dappnode.eth|http://nethermind-gnosis.my.ava.do:8551"
  ;;
*)
  EE_CANDIDATES=""
  ;;
esac

ee_answers() {
  # the engine API answers 401 without a JWT; any HTTP response means it is up
  curl --silent --output /dev/null --max-time 3 "$1"
}

set_execution_engine() {
  jq --arg pkg "$1" --arg ee "$2" '.execution_engine = $pkg | .ee_endpoint = $ee' "${SETTINGSFILE}" >"${SETTINGSFILE}.tmp" && mv "${SETTINGSFILE}.tmp" "${SETTINGSFILE}"
  echo "Execution engine: using $1 ($2)"
}

detect_execution_engine() {
  local current_pkg current_ee current_host entry pkg ee answering count i
  [ -z "${EE_CANDIDATES}" ] && return
  current_pkg=$(jq -r '."execution_engine" // empty' "${SETTINGSFILE}")
  current_ee=$(jq -r '."ee_endpoint" // empty' "${SETTINGSFILE}")

  if [ "${FRESH_SETTINGS}" = true ]; then
    for i in $(seq 1 12); do
      answering=""
      for entry in ${EE_CANDIDATES}; do
        pkg=${entry%%|*}
        ee=${entry#*|}
        if ee_answers "${ee}"; then
          [ "${pkg}" = "${current_pkg}" ] && { set_execution_engine "${pkg}" "${ee}"; return; }
          [ -z "${answering}" ] && answering="${entry}"
        fi
      done
      if [ -n "${answering}" ]; then
        set_execution_engine "${answering%%|*}" "${answering#*|}"
        return
      fi
      echo "Execution engine: waiting for an execution client to answer"
      sleep 5
    done
    echo "Execution engine: no execution client answered, keeping ${current_pkg}. Install one and pick it in the settings."
    return
  fi

  current_host=$(echo "${current_ee}" | sed -E 's#^[a-z]+://([^:/]+).*#\1#')
  for i in $(seq 1 18); do
    getent hosts "${current_host}" >/dev/null && return
    sleep 5
  done
  answering=""
  count=0
  for entry in ${EE_CANDIDATES}; do
    [ "${entry%%|*}" = "${current_pkg}" ] && continue
    if ee_answers "${entry#*|}"; then
      answering="${entry}"
      count=$((count + 1))
    fi
  done
  if [ "${count}" -eq 1 ]; then
    echo "Execution engine: ${current_pkg} is not installed"
    set_execution_engine "${answering%%|*}" "${answering#*|}"
  else
    echo "Execution engine: ${current_pkg} (${current_host}) is not reachable. Check that it is installed and running."
  fi
}

detect_execution_engine

mkdir -p "/data/data-${NETWORK}/" && chown user:user "/data/data-${NETWORK}/"

# Get JWT Token
JWT_SECRET="/data/data-${NETWORK}/jwttoken"
until JWT_ERROR=$(curl --silent --show-error --fail "http://dappmanager.my.ava.do/jwttoken.txt" --output "${JWT_SECRET}" 2>&1); do
  # 23: the download works, but the file can't be written
  if [ $? = 23 ]; then
    JWT_DIR=$(dirname "${JWT_SECRET}")
    JWT_ERROR="cannot write ${JWT_SECRET}. The folder belongs to $(stat -c %U "${JWT_DIR}"), the client runs as $(id -un). Free space: $(df -h --output=avail "${JWT_DIR}" | tail -n 1 | tr -d ' ')"
  fi
  echo "Waiting for the JWT Token: ${JWT_ERROR}"
  sleep 5
done

KEYMANAGER_TOKEN="/data/data-${NETWORK}/keymanagertoken"
if [[ ! -e ${KEYMANAGER_TOKEN} ]]; then
  openssl rand -hex 32 >${KEYMANAGER_TOKEN}
fi

case ${NETWORK} in
"prater")
  P2P_PORT=9101
  QUIC_PORT=9104
  ;;
"holesky")
  P2P_PORT=9102
  QUIC_PORT=9105
  ;;
*)
  P2P_PORT=9100
  # QUIC gossip needs its own UDP port (discovery owns P2P_PORT/udp); Nimbus'
  # default 9001/udp clashes with the Teku package
  QUIC_PORT=9103
  ;;
esac

# Create config file
GRAFFITI=$(cat ${SETTINGSFILE} | jq -r '."validators_graffiti"')
EE_ENDPOINT=$(cat ${SETTINGSFILE} | jq -r '."ee_endpoint"')
P2P_PEER_LOWER_BOUND=$(cat ${SETTINGSFILE} | jq -r '."p2p_peer_lower_bound"')
P2P_PEER_UPPER_BOUND=$(cat ${SETTINGSFILE} | jq -r '."p2p_peer_upper_bound"')
INITIAL_STATE=$(cat ${SETTINGSFILE} | jq -r '."initial_state"')
DATA_PATH="/data/data-${NETWORK}"

# Checkpoint sync: Nimbus needs a recent starting point. Without one it starts at the very
# beginning of the chain, in 2020, and the validators are offline for weeks. So the client
# only starts once the starting point is complete. Until then this tries again and again:
# first the server from the settings, then the others (an address saved years ago may not
# work any more). The marker file is there while a download runs. After a power cut or a
# restart in the middle, the half-made database is not mistaken for a real one.
# Only the chain database in db/ is ever deleted here, the keys are in other folders.
CHECKPOINT_DB="${DATA_PATH}/db"
CHECKPOINT_MARKER="${DATA_PATH}/checkpoint-sync-unfinished"

checkpoint_servers() {
  echo "${INITIAL_STATE}"
  jq -r '."initial_state" // empty' /opt/nimbus/defaultsettings.json
  if [ "${NETWORK}" = "mainnet" ]; then
    echo "https://mainnet-checkpoint-sync.attestant.io"
    echo "https://mainnet.checkpoint.sigp.io"
  fi
}

checkpoint_sync() {
  local server wait=10
  while true; do
    for server in $(checkpoint_servers | grep -v '^null$' | awk 'NF && !seen[$1]++ {print $1}'); do
      echo "[INFO - entrypoint] Running checkpoint sync from ${server}"
      touch "${CHECKPOINT_MARKER}"
      rm -rf "${CHECKPOINT_DB}"
      if /home/user/nimbus-eth2/build/nimbus_beacon_node trustedNodeSync \
        --network="${NETWORK}" \
        --trusted-node-url="${server}" \
        --backfill=false \
        --data-dir="${DATA_PATH}"; then
        sync -f "${CHECKPOINT_DB}"
        rm -f "${CHECKPOINT_MARKER}"
        echo "[INFO - entrypoint] Checkpoint sync completed"
        return
      fi
      rm -rf "${CHECKPOINT_DB}"
      echo "[WARN - entrypoint] Checkpoint sync from ${server} did not work"
      sleep 2
    done
    echo "[WARN - entrypoint] Nimbus has no starting point yet. Is the AVADO connected to the internet? Trying again in ${wait} seconds, there is nothing else to do."
    sleep "${wait}"
    wait=$((wait < 150 ? wait * 2 : 300))
  done
}

if [ ! -d "${CHECKPOINT_DB}" ] || [ -e "${CHECKPOINT_MARKER}" ]; then
  checkpoint_sync
fi

# Start Nimbus
VALIDATORS_PROPOSER_DEFAULT_FEE_RECIPIENT=$(cat ${SETTINGSFILE} | jq -r '."validators_proposer_default_fee_recipient" // empty')
MEV_BOOST_ENABLED=$(cat ${SETTINGSFILE} | jq -r '."mev_boost" // empty')
exec /home/user/nimbus-eth2/build/nimbus_beacon_node \
  --non-interactive \
  --jwt-secret="${JWT_SECRET}" \
  --el="${EE_ENDPOINT}" \
  --keymanager \
  ${INITIAL_STATE_FILE:+--finalized-checkpoint-state="${INITIAL_STATE_FILE}"} \
  --keymanager-token-file="${KEYMANAGER_TOKEN}" \
  --keymanager-port=5052 \
  --keymanager-address=0.0.0.0 \
  --tcp-port=${P2P_PORT} \
  --udp-port=${P2P_PORT} \
  --quic-port=${QUIC_PORT} \
  --enr-auto-update \
  --rest \
  --rest-port=5052 \
  --rest-address=0.0.0.0 \
  --metrics \
  --metrics-address=0.0.0.0 \
  --metrics-port=8008 \
  --network=${NETWORK} \
  --data-dir="${DATA_PATH}" \
  --hard-max-peers="${P2P_PEER_UPPER_BOUND}" \
  --graffiti="${GRAFFITI}" \
  ${VALIDATORS_PROPOSER_DEFAULT_FEE_RECIPIENT:+--suggested-fee-recipient=${VALIDATORS_PROPOSER_DEFAULT_FEE_RECIPIENT}} \
  ${MEV_BOOST_ENABLED:+--payload-builder-url="http://mevboost.my.ava.do:18550"} \
  ${MEV_BOOST_ENABLED:+--payload-builder=${MEV_BOOST_ENABLED}} \
  ${EXTRA_OPTS}
