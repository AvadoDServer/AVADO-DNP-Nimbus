ARG NIMBUS_VERSION

# Build the shared AVADO Client UI (https://github.com/AvadoDServer/AVADO-Client-UI)
# Exact Node patch tag so a rebuild of this release uses the same toolchain;
# the UI source is pinned below.
FROM node:24.22.2-bookworm-slim AS ui
# A commit or a tag. This commit is v0.1.1 plus "the page works on https too" and
# "no Waiting for deposit while the node is still syncing" (branch waiting-for-sync-0.1).
ARG CLIENT_UI_VERSION=616cbccfc32ba24e2e04e64abccb2505d2d61b5e
ARG CLIENT_UI_REPO=https://github.com/AvadoDServer/AVADO-Client-UI
RUN apt-get -y update && apt-get -y install --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/*
RUN git init -q /ui && cd /ui \
    && git fetch -q --depth 1 ${CLIENT_UI_REPO} ${CLIENT_UI_VERSION} \
    && git checkout -q FETCH_HEAD
WORKDIR /ui
RUN yarn install --frozen-lockfile && yarn build

FROM --platform=linux/amd64 statusim/nimbus-eth2:amd64-${NIMBUS_VERSION}
ARG NETWORK

USER root
RUN apt-get -y update && apt-get -y upgrade && apt-get -y install \
    curl \
    jq \
    nginx-light \
    openssl \
    procps \
    unzip \
    sudo \
    supervisor \
    vim-tiny \
    && rm -rf /var/lib/apt/lists/*

RUN mkdir /data  && chown user /data
VOLUME /data

COPY --from=ui /ui/dist /usr/local/wizard

# The UI build ships no client-config.json; tell it which client and network it serves.
RUN test -n "${NETWORK}" \
    && if [ "${NETWORK}" = "mainnet" ]; then PREFIX=nimbus; else PREFIX="nimbus-${NETWORK}"; fi \
    && jq -n --arg network "${NETWORK}" --arg prefix "${PREFIX}" '{ \
        client: "nimbus", \
        network: $network, \
        packageName: ($prefix + ".avado.dnp.dappnode.eth"), \
        apiUrl: ("http://" + $prefix + ".my.ava.do:9999"), \
        backend: "deno", \
        features: { batchImport: true, backup: false, zeroSync: false } \
    }' > /usr/local/wizard/client-config.json \
    && cat /usr/local/wizard/client-config.json

# Install deno
RUN curl --fail --location --progress-bar --output /tmp/deno.zip "https://github.com/denoland/deno/releases/download/v1.40.2/deno-x86_64-unknown-linux-gnu.zip" \
  && unzip -d /usr/local/bin/ -o /tmp/deno.zip \
  && chmod +x /usr/local/bin/deno \
  && rm /tmp/deno.zip

COPY server /usr/local/server
# Retry the dependency download: one npm registry hiccup must not fail the build
RUN cd /usr/local/server || exit 1; \
  n=0; until deno cache server.ts; do n=$((n+1)); [ $n -ge 5 ] && exit 1; echo "deno cache failed, retry $n/4"; sleep $((n*10)); done; \
  deno check server.ts

COPY wizard-server /usr/local/wizard-server
# Retry the dependency download: one npm registry hiccup must not fail the build
RUN cd /usr/local/wizard-server || exit 1; \
  n=0; until deno cache wizard-server.ts; do n=$((n+1)); [ $n -ge 5 ] && exit 1; echo "deno cache failed, retry $n/4"; sleep $((n*10)); done; \
  deno check wizard-server.ts

COPY startNimbus.sh /opt/nimbus/
COPY server/settings/defaultsettings-${NETWORK}.json /opt/nimbus/defaultsettings.json
RUN chmod a+x /opt/nimbus/startNimbus.sh

COPY supervisord.conf /etc/supervisord.conf

# The page on https (port 443), see https/https-cert.sh
COPY https/nginx.conf https/page-locations.conf https/https.conf.template /etc/nginx/
COPY https/https-cert.sh entrypoint.sh /opt/
# The page's own name (from client-config.json) is the only one its https server answers to
RUN HOST=$(jq -r '.apiUrl | ltrimstr("http://") | rtrimstr(":9999")' /usr/local/wizard/client-config.json) \
    && echo "${HOST}" | grep -Eq '^[a-z0-9-]+\.my\.ava\.do$' \
    && sed -i "s/@HOST@/${HOST}/g" /etc/nginx/https.conf.template \
    && chmod a+x /opt/https-cert.sh /opt/entrypoint.sh && nginx -t -q

USER root
WORKDIR /
ENTRYPOINT ["/opt/entrypoint.sh"]


