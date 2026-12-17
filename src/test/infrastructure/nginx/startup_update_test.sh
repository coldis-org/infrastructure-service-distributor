#!/bin/bash

# Behavioural tests for the boot sequence of nginx_entrypoint and for nginx_update_nets: cron
# starts only after the initial update, the cron jobs get the boot environment back whole (values
# with spaces, quotes, line breaks) from a root-only /etc/docker_env, and concurrent
# nginx_update_nets runs neither share temporary files nor leave any behind. They run inside the
# nginx image, with a stand-in for dig (no network):
#
#   docker build -t distributor-nginx-test src/main/infrastructure/nginx
#   docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
#     distributor-nginx-test /test/startup_update_test.sh
#
# Exits non-zero when any test fails.

set -u
command -v nginx_update_nets >/dev/null || { echo "nginx_update_nets is not installed in this image"; exit 2; }

pass=0; fail=0
# Records the exit status of the condition run just before it: <condition>; record "<description>"
record() { CONDITION_STATUS=$?; if [ "${CONDITION_STATUS}" = 0 ]; then pass=$((pass+1)); echo "PASS: ${1}"; else fail=$((fail+1)); echo "FAIL: ${1}"; fi; }

# A dig stand-in, ahead of /usr/bin in PATH: answers siteN.<subdomain>.<host> with 10.9.0.N after
# DIG_DELAY seconds, and records whether cron was running at the time. With DIG_TXT set, site7 has
# no address, only a TXT record with that value.
CRON_SEEN_FILE=/tmp/cron_seen_during_update
cat > /usr/local/bin/dig <<'EOF'
#!/bin/sh
if [ -f /var/run/crond.pid ] && kill -0 "$(cat /var/run/crond.pid)" 2>/dev/null
then
	echo running >> /tmp/cron_seen_during_update
fi
sleep "${DIG_DELAY:-0}"
HOST_NUMBER=$(echo "${2}" | sed 's/^site\([0-9]*\)\..*/\1/')
if [ -n "${DIG_TXT}" ] && [ "${HOST_NUMBER}" = 7 ]
then
	[ "${3}" = TXT ] && printf '"%s"\n' "${DIG_TXT}"
	exit 0
fi
echo "10.9.0.${HOST_NUMBER}"
EOF
chmod 755 /usr/local/bin/dig
export HOST_NAME=example.test

NETWORKS_CONF_FILE=/etc/nginx/conf.d/general.d/networks.conf
REQLIMITZONE_CONF_FILE=/etc/nginx/conf.d/http.d/reqlimitzone.conf
NET_CONF_FILE=/etc/nginx/conf.d/include.d/access-intranet.conf

# Leftovers: the sed backup copies (.newe), work directories and temporary copies beside the live files.
leftovers() {
	find /tmp /etc/nginx \( -name '*.newe' -o -name 'nginx_update_nets.*' -o -name '.*.conf.*' \) 2>/dev/null
}

# A single run is the reference for what the files hold.
nginx_update_nets >/tmp/out_single 2>&1
cp "${NETWORKS_CONF_FILE}" /tmp/networks.expected
cp "${REQLIMITZONE_CONF_FILE}" /tmp/reqlimitzone.expected
cp "${NET_CONF_FILE}" /tmp/access-intranet.expected
[ "$(grep -c "\"intranet\";" /tmp/networks.expected)" = 200 ]; record "a run adds every resolved host to networks.conf"
[ "$(grep -c "^allow 10\.9\.0\." /tmp/access-intranet.expected)" = 200 ]; record "a run allows every resolved host in access-intranet.conf"
[ -z "$(leftovers)" ]; record "a run leaves no sed backup, work directory or temporary copy"

# A block in a TXT record goes in both files. Anything else leaves both files as if the entry did
# not exist: a range too wide, public, misaligned or invalid, and text made to pass the check (the
# echo of dash turns the \012 that dig prints into a line break) or to end the sed command.
DIG_TXT=10.8.0.32/28 nginx_update_nets >/tmp/out_block 2>&1
grep -qx "allow 10\.8\.0\.32/28;" "${NET_CONF_FILE}"; record "a block in a TXT record is allowed in access-intranet.conf"
grep -q "10\.8\.0\.32/28.*\"intranet\";" "${NETWORKS_CONF_FILE}"; record "a block in a TXT record is added to networks.conf"
for VALID_BLOCK in 10.8.0.0/24 10.8.0.37/32
do
	DIG_TXT=${VALID_BLOCK} nginx_update_nets >/tmp/out_block 2>&1
	grep -qxF "allow ${VALID_BLOCK};" "${NET_CONF_FILE}"; record "a TXT record with ${VALID_BLOCK} is allowed"
done
DIG_TXT=none nginx_update_nets >/tmp/out_block 2>&1
grep -qF "[WARN] Ignored TXT record of entry 7 (intranet): none" /tmp/out_block; record "an ignored TXT record is logged"
grep -qx "allow 127\.1\.0\.7;" "${NET_CONF_FILE}"; record "an ignored TXT record leaves the placeholder of the entry"
cp "${NET_CONF_FILE}" /tmp/access-intranet.without_entry
cp "${NETWORKS_CONF_FILE}" /tmp/networks.without_entry
for INVALID_BLOCK in 0.0.0.0/0 10.8.0.0/16 10.8.0.0/23 10.8.0.32/33 999.8.0.32/28 10.8.0.32 999.8.0.32 100.8.0.0/24 172.32.0.0/24 \
	10.8.0.37/28 10.8.0.08/29 '0.0.0.0/0; #\0129.8.0.0/24' '10.8.0.32/28\n0.0.0.0/0' \
	'10.8.0.32/28|e#' '10.8.0.32/28; allow all'
do
	DIG_TXT=${INVALID_BLOCK} nginx_update_nets >/tmp/out_block 2>&1
	cmp -s "${NET_CONF_FILE}" /tmp/access-intranet.without_entry && cmp -s "${NETWORKS_CONF_FILE}" /tmp/networks.without_entry
	record "a TXT record with ${INVALID_BLOCK} is ignored"
done
nginx_update_nets >/tmp/out_block 2>&1

# A changed file is replaced by a rename (a new inode), not rewritten in place, and keeps the
# owner and mode it had.
chown nginx:nginx "${NETWORKS_CONF_FILE}"
chmod 664 "${NETWORKS_CONF_FILE}"
INODE_BEFORE=$(stat -c %i "${NETWORKS_CONF_FILE}")
echo "# stale" >> "${NETWORKS_CONF_FILE}"
nginx_update_nets >/tmp/out_replace 2>&1
[ $? = 0 ]; record "a run that changes a file asks for a reload (status 0)"
nginx_update_nets >/tmp/out_unchanged 2>&1
[ $? = 1 ]; record "a run with nothing to change does not ask for a reload (status 1)"
[ "$(stat -c %i "${NETWORKS_CONF_FILE}")" != "${INODE_BEFORE}" ] && cmp -s "${NETWORKS_CONF_FILE}" /tmp/networks.expected; record "a changed file is replaced by a rename"
[ "$(stat -c "%U:%G %a" "${NETWORKS_CONF_FILE}")" = "nginx:nginx 664" ]; record "a replaced file keeps its owner and mode"

# Two overlapping runs (as the entrypoint's and cron's used to) each work on their own files.
DIG_DELAY=0.02 nginx_update_nets >/tmp/out_first 2>&1 &
FIRST_PID=$!
sleep 1
kill -0 "${FIRST_PID}" 2>/dev/null; record "the first run is still running when the second starts"
echo "# stale" >> "${NETWORKS_CONF_FILE}"
DIG_DELAY=0.02 nginx_update_nets >/tmp/out_second 2>&1 &
SECOND_PID=$!
wait "${FIRST_PID}" "${SECOND_PID}"
cmp -s "${NETWORKS_CONF_FILE}" /tmp/networks.expected; record "overlapping runs write complete networks.conf"
cmp -s "${REQLIMITZONE_CONF_FILE}" /tmp/reqlimitzone.expected; record "overlapping runs write complete reqlimitzone.conf"
cmp -s "${NET_CONF_FILE}" /tmp/access-intranet.expected; record "overlapping runs write complete access-intranet.conf"
! grep -qi "no such file\|cannot" /tmp/out_first /tmp/out_second; record "overlapping runs report no file errors"
[ -z "$(leftovers)" ]; record "overlapping runs leave no sed backup, work directory or temporary copy"

# The boot sequence, with values cron jobs used to lose, and a stale world-readable docker_env
# from an earlier start of the same container.
echo "STALE=1" > /etc/docker_env
chmod 644 /etc/docker_env
rm -f "${CRON_SEEN_FILE}"
export PROXY_NEXT_UPSTREAM="error timeout http_502"
export QUOTED_VALUE="it's \"quoted\" \$HOME \`id\`"
export MULTILINE_VALUE="first line
second line"
DIG_DELAY=0 nginx_entrypoint sh -c 'cp /etc/docker_env /tmp/docker_env.copy; stat -c "%U %a" /etc/docker_env > /tmp/docker_env.stat' >/tmp/out_entrypoint 2>&1
[ ! -s "${CRON_SEEN_FILE}" ] && grep -q "No changes detected in network files\|Changes detected in network files" /tmp/out_entrypoint; record "cron is not running during the entrypoint's initial update"
[ -f /var/run/crond.pid ] && kill -0 "$(cat /var/run/crond.pid)" 2>/dev/null; record "cron is running once the entrypoint is done"
[ "$(cat /tmp/docker_env.stat)" = "root 600" ]; record "docker_env is owned by root, mode 600, even over a stale world-readable one"
! grep -q "STALE" /tmp/docker_env.copy; record "docker_env keeps nothing of the stale file"

# What a cron job sees: the line of nginx_jobs, in a clean environment, under /bin/sh.
env -i /bin/sh -c 'set -a; . /etc/docker_env; set +a; printf "%s|%s|%s|%s" "${PROXY_NEXT_UPSTREAM}" "${QUOTED_VALUE}" "${MULTILINE_VALUE}" "${AUTH_POLICIES}"' >/tmp/cron_values 2>/tmp/cron_errors
EXPECTED_VALUES="error timeout http_502|it's \"quoted\" \$HOME \`id\`|first line
second line|developers:developers"
[ ! -s /tmp/cron_errors ]; record "a cron job loads the environment without errors"
[ "$(cat /tmp/cron_values)" = "${EXPECTED_VALUES}" ]; record "a cron job sees values with spaces, quotes and line breaks unchanged"

service cron stop >/dev/null 2>&1
echo "passed=${pass} failed=${fail}"
[ "${fail}" = 0 ]
