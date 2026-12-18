#!/bin/sh
# The container starts here, as root; the client itself runs as "user".
#
# A backup restore made before DAPPMANAGER 10.0.72 left /data/data-<network> with root.
# Then the client cannot save its JWT token there and waits forever. Give such a folder
# back: only the folder itself (the chain data in it can be huge), never through a link.
# Whatever happens here, the package starts.
find /data -mindepth 1 -maxdepth 1 -type d -name 'data-*' -user root \
    -exec chown -h user:user {} \; -exec echo "start: {} belonged to root, gave it back to user" \;

exec supervisord --nodaemon --configuration /etc/supervisord.conf
