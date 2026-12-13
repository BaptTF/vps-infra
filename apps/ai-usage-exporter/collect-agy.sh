#!/bin/sh
set -eu
umask 077

# Only the usage report crosses into the exporter. Publish failures too so
# the previous observation stays visible but immediately loses its OK status.
while :; do
  if timeout -k 5s 40s /opt/agy/agy usage --json </dev/null > /run/quotas/.next 2>/dev/null; then
    delay=180
  else
    printf '{}\n' > /run/quotas/.next
    delay=60
  fi
  mv /run/quotas/.next /run/quotas/usage.json
  sleep "$delay" &
  wait "$!"
done
