#!/usr/bin/env bash
# /usr/local/bin/warmbly — compose stack wrapper for ClickFuzz production VPS.
#
# Install (manual, run as root):
#   sudo install -o root -g root -m 755 \
#     deploy/clickfuzz/warmbly-wrapper.sh /usr/local/bin/warmbly
#
# This two-file stack is the permanent configuration once seed-override.sh has
# been run and the migration image overrides have been retired.
# docker-compose.override.yml carries both the site-specific networking config
# and the active image pins; warmbly-deploy.sh keeps it current on each deploy.
exec docker compose -p warmbly \
  -f /opt/warmbly/docker-compose.yml \
  -f /opt/warmbly/docker-compose.override.yml \
  "$@"
