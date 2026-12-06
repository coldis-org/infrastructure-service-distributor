#!/bin/sh -e

# Starts syslog.
rsyslogd &
RSYSLOG_PID=$!

# Saves the boot environment for the cron jobs: quoted (values with spaces survive being
# sourced) and readable by root only (cron runs the jobs as root; it holds tokens).
rm -f /etc/docker_env
(umask 077 && export -p > /etc/docker_env)

# Installs the cron table (cron starts after the initial update, below).
NGINX_JOBS_FILE=/etc/cron.d/nginx_jobs
envsubst < "${NGINX_JOBS_FILE}" | sponge "${NGINX_JOBS_FILE}"
crontab /etc/cron.d/nginx_jobs

# Tune Nginx opts.
. /usr/bin/nginx_tune_opts
nginx_tune_opts

# Create common config files
nginx_create_access_control_config --auth-policies "${AUTH_POLICIES}" --environment "${ENVIRONMENT}" --access-service ${ACCESS_SERVICE} || true

# Sync config.
nginx_sync_config || true
. nginx_install_all_basic_certs || true
nginx_variables || true
nginx_update_nets || true

# Checks config.
nginx_check_config --no-reload || true

# Starts cron only now: its nginx_update_all_config would otherwise run while the initial
# update above (200 DNS lookups per network in nginx_update_nets) is still writing the same files.
service cron start

# Runs original command.
exec "$@"

# Stops syslog.
kill -s SIGTERM $RSYSLOG_PID
