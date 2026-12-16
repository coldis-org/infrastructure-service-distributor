#!/bin/bash

# Behavioural tests for nginx_update_threat_blocklist_modsecurity and the rules
# it installs. They run inside the nginx image, against the scripts and the
# ModSecurity configuration it installs (CRS included), with a throwaway nginx
# serving the rules and lists, and a test server whose client address comes
# from X-Forwarded-For (realip), as behind a CDN. The lists are served over TLS
# signed by a throwaway CA, and over plain http:
#
#   docker build -t distributor-nginx-test src/main/infrastructure/nginx
#   docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
#     distributor-nginx-test /test/threat_blocklist_modsecurity_test.sh
#
# The container's nginx.conf is replaced with a minimal one. Needs network
# access once, to install openssl if the image lacks it.
# Exits non-zero when any test fails.

# Setup stops on the first failure; the checks run without -e, each recording
# its own status (ok reads the status of the command before it).
set -euo pipefail
command -v nginx_update_threat_blocklist_modsecurity >/dev/null \
	|| { echo "nginx_update_threat_blocklist_modsecurity is not installed in this image"; exit 2; }
if ! command -v openssl >/dev/null || [ ! -d /usr/local/share/ca-certificates ]
then
	apt-get -qq update >/dev/null 2>&1 && apt-get -qq install -y openssl ca-certificates >/dev/null 2>&1 \
		|| { echo "cannot install openssl/ca-certificates"; exit 2; }
fi
WORK=$(mktemp -d)

# A throwaway CA trusted by the system store, and a server cert for 127.0.0.1.
mkdir -p "${WORK}/tls" && cd "${WORK}/tls" || exit 2
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 1 -subj "/CN=test-ca" >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout srv.key -out srv.csr -subj "/CN=127.0.0.1" >/dev/null 2>&1
printf 'subjectAltName=IP:127.0.0.1\n' > ext.cnf
openssl x509 -req -in srv.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out srv.crt -days 1 -extfile ext.cnf >/dev/null 2>&1
cp ca.crt /usr/local/share/ca-certificates/test-ca.crt && update-ca-certificates >/dev/null 2>&1
cd / || exit 2

# The boot renders these files with envsubst; render the variables they use here.
export MODSEC_AUDIT_LOG=Off REQLIMIT_STATUS=429 REQLIMIT_BAN_TIME=300
# shellcheck disable=SC2016
RENDERED_VARIABLES='${MODSEC_AUDIT_LOG} ${REQLIMIT_STATUS} ${REQLIMIT_BAN_TIME}'
for FILE in /etc/modsecurity.d/modsecurity.conf /etc/modsecurity.d/crs-setup.conf
do
	envsubst "${RENDERED_VARIABLES}" < "${FILE}" > "${WORK}/rendered" && cat "${WORK}/rendered" > "${FILE}" \
		|| { echo "cannot render ${FILE}"; exit 2; }
done

D=/etc/modsecurity.d/threat-blocklist
E1=$(printf one | sha256sum | cut -c1-64)
E2=$(printf two | sha256sum | cut -c1-64)
HIGH="198.51.100.7"; LOW="203.0.113.9"; CRIT="192.0.2.77"; OTHER="198.18.0.1"

# Fixtures: /srv/f/<case>/rules is served at /<case>/m, /srv/f/<case>/<tier> at /<case>/m/<tier>.
rule() { # tier id action
	local msg="threat blocklist $1" act="deny,status:403"
	[ "$3" = pass ] && { act=pass; msg="$msg (log only)"; }
	printf 'SecRule REMOTE_ADDR "@ipMatchFromFile threat-blocklist-%s.txt" "id:%s,phase:1,%s,log,msg:\047%s\047,tag:\047threat-blocklist/%s\047"\n' "$1" "$2" "$act" "$msg" "$1"
}
fixture() { # case etag rules-body; then tier=body pairs
	local c=$1 etag=$2 body=$3; shift 3
	mkdir -p "/srv/f/$c"
	printf '# threat-blocklist etag=%s generated=now size=0\n%s' "$etag" "$body" > "/srv/f/$c/rules"
	local pair
	for pair in "$@"
	do
		printf '# threat-blocklist etag=%s tier=%s\n%b' "$etag" "${pair%%=*}" "${pair#*=}" > "/srv/f/$c/${pair%%=*}"
	done
}
VALID_RULES="$(rule high 51402 deny)
$(rule low 51400 pass)
"
fixture valid "$E1" "$VALID_RULES" "high=${HIGH}\n2001:db8::/32\n" "low=${LOW}\n"
mkdir -p /srv/f/restamped; cp /srv/f/valid/* /srv/f/restamped/
sed -i '1s/generated=now/generated=later/' /srv/f/restamped/rules
fixture critical "$E2" "$(rule critical 51403 deny)
$(rule high 51402 deny)
" "critical=${CRIT}\n" "high=${HIGH}\n"
fixture emptytier "$E1" "$(rule high 51402 deny)
" "high="
fixture none "$E1" ""
fixture engineoff "$E1" "${VALID_RULES}SecRuleEngine Off
" "high=${HIGH}\n" "low=${LOW}\n"
fixture ctl "$E1" "SecRule REMOTE_ADDR \"@ipMatchFromFile threat-blocklist-high.txt\" \"id:51402,phase:1,pass,log,ctl:ruleEngine=Off,msg:'threat blocklist high',tag:'threat-blocklist/high'\"
" "high=${HIGH}\n"
fixture idrange "$E1" "$(rule high 50220 deny)
" "high=${HIGH}\n"
fixture url "$E1" "SecRule REMOTE_ADDR \"@ipMatchFromFile https://203.0.113.1/x.txt\" \"id:51402,phase:1,deny,status:403,log,msg:'threat blocklist high',tag:'threat-blocklist/high'\"
" "high=${HIGH}\n"
fixture traversal "$E1" "SecRule REMOTE_ADDR \"@ipMatchFromFile threat-blocklist-../../etc/passwd.txt\" \"id:51402,phase:1,deny,status:403,log,msg:'threat blocklist high',tag:'threat-blocklist/high'\"
"
fixture mismatch "$E1" "SecRule REMOTE_ADDR \"@ipMatchFromFile threat-blocklist-high.txt\" \"id:51402,phase:1,deny,status:403,log,msg:'threat blocklist high',tag:'threat-blocklist/low'\"
" "high=${HIGH}\n"
fixture dupid "$E1" "$(rule high 51402 deny)
$(rule low 51402 deny)
" "high=${HIGH}\n" "low=${LOW}\n"
fixture dupline "$E1" "$(rule high 51402 deny)
$(rule high 51402 deny)
" "high=${HIGH}\n"
fixture noetag "$E1" "$(rule high 51402 deny)
" "high=${HIGH}\n"
sed -i '1s/.*/# threat-blocklist/' /srv/f/noetag/rules
fixture staleetag "$E1" "$(rule high 51402 deny)
" "high=${HIGH}\n"
sed -i "1s/${E1}/${E2}/" /srv/f/staleetag/high
fixture private "$E1" "$(rule high 51402 deny)
" "high=10.1.2.3\n"
fixture blanket "$E1" "$(rule high 51402 deny)
" "high=0.0.0.0/0\n"
fixture garbagelist "$E1" "$(rule high 51402 deny)
" "high=${HIGH}\nSecRuleEngine Off\n"
fixture missinglist "$E1" "$(rule high 51402 deny)
"
mkdir -p /srv/f/zerobyte; : > /srv/f/zerobyte/rules
# A NUL hides the lines after the header from grep, while ModSecurity parses up to it.
fixture nul "$E1" "SecRuleEngine Off
SecRuleRemoveById 1-99999999
"
printf '\000\n' >> /srv/f/nul/rules
# Only the byte is wrong: a valid rules file with a NUL after it.
fixture nulonly "$E1" "$VALID_RULES" "high=${HIGH}\n" "low=${LOW}\n"
printf '\000\n' >> /srv/f/nulonly/rules
fixture crrules "$E1" "$(rule high 51402 deny)"$'\r\n' "high=${HIGH}\n"
fixture crlist "$E1" "$(rule high 51402 deny)
" "high=${HIGH}\r\n"
# Lists that trickle: the whole pull is cut off, not each file.
fixture slow "$E1" "$VALID_RULES" "high=${HIGH}\n" "low=${LOW}\n"
head -c 4096 /dev/zero | tr '\0' '#' >> /srv/f/slow/high
head -c 4096 /dev/zero | tr '\0' '#' >> /srv/f/slow/low

cat > /etc/nginx/nginx.conf <<'EOF'
load_module modules/ngx_http_modsecurity_module.so;
events {}
http {
  # Non-disruptive (log-only) matches are logged at info; denies at error.
  error_log WORK_DIR/error.log info;
  include /etc/nginx/conf.d/http.d/modsecurity.conf;
  set_real_ip_from 127.0.0.1;
  real_ip_header X-Forwarded-For;
  server { listen 127.0.0.1:8443 ssl; modsecurity off; root /srv/f;
    ssl_certificate WORK_DIR/tls/srv.crt; ssl_certificate_key WORK_DIR/tls/srv.key;
    location ~ ^/slow/m/ { limit_rate 1; rewrite ^/slow/m/(.*)$ /slow/$1 break; }
    location ~ ^/down/m { return 503; }
    location ~ ^/(?<c>[^/]+)/m$ { try_files /$c/rules =404; }
    location ~ ^/(?<c>[^/]+)/m/(?<t>[^/]+)$ { try_files /$c/$t =404; }
  }
  server { listen 127.0.0.1:8081; modsecurity off; root /srv/f;
    location ~ ^/(?<c>[^/]+)/m$ { try_files /$c/rules =404; }
    location ~ ^/(?<c>[^/]+)/m/(?<t>[^/]+)$ { try_files /$c/$t =404; }
  }
  # A virtual host with its own inline rules, which the http-level rules merge into.
  server { listen 8082; include conf.d/include.d/security-internet.conf;
    #INLINE
    location / { return 200 "internet\n"; }
  }
  server { listen 8080;
    location / { return 200 "public\n"; }
    location /intranet { allow 203.0.113.0/24; allow 198.51.100.0/24; allow 192.0.2.0/24; deny all; return 200 "intranet\n"; }
    location /wafoff { modsecurity off; return 200 "wafoff\n"; }
  }
}
EOF
sed -i "s#WORK_DIR#${WORK}#g" /etc/nginx/nginx.conf
nginx -t -q && nginx || { echo "test nginx failed to start"; exit 2; }

set +e
pass=0; fail=0
# Records the exit status of the command just before it.
ok() { local status=$?; if [ ${status} -eq 0 ]; then pass=$((pass+1)); echo "PASS: $1"; else fail=$((fail+1)); echo "FAIL: $1"; cat "${WORK}/out"; fi; }
pull() { THREAT_BLOCKLIST_MODSECURITY_URL="https://127.0.0.1:8443/$1/m" nginx_update_threat_blocklist_modsecurity >"${WORK}/out" 2>&1; RC=$?; }
run() { env "$@" nginx_update_threat_blocklist_modsecurity >"${WORK}/out" 2>&1; RC=$?; }
reload() { nginx -s reload && sleep 1; }
as() { wget -q -O /dev/null -S --header "X-Forwarded-For: $1" "http://127.0.0.1:${3:-8080}$2" 2>&1 | awk '/HTTP\//{print $2}' | tail -1; }
logged() { grep -q "id \"$1\"" "${WORK}/error.log"; }
snapshot() { (cd "$D" && for f in *; do printf '== %s\n' "$f"; cat "$f"; done) 2>/dev/null; }

[ -f "$D/rules.conf" ] && ! grep -q SecRule "$D/rules.conf"; ok "the image ships an empty rules file that nginx loads"

# A valid update, enforced on public and intranet locations.
pull valid
[ $RC = 0 ] && [ -f "$D/threat-blocklist-high.txt" ] && [ -f "$D/threat-blocklist-low.txt" ]; ok "a valid rules file and its lists are written (rc 0)"
nginx -t -q 2>/dev/null; ok "nginx -t accepts the installed rules"
reload
[ "$(as $HIGH /)" = 403 ]; ok "a denied tier gets 403 on a public location"
[ "$(as $HIGH /intranet)" = 403 ]; ok "a denied tier gets 403 on an intranet location that allows its address"
grep -q "2001:db8::/32" "$D/threat-blocklist-high.txt"; ok "an IPv6 CIDR is loaded from the list"
[ "$(as $LOW /)" = 200 ]; ok "a log-only tier passes"
logged 51400 && grep -q "threat-blocklist/low" "${WORK}/error.log"; ok "a log-only match is logged with its rule id and tag"
logged 51402; ok "the deny is logged with its rule id"
[ "$(as $OTHER /)" = 200 ]; ok "an address in no list passes"
[ "$(as $HIGH /wafoff)" = 200 ]; ok "a location with ModSecurity off is not covered"
[ "$(as $HIGH / 8082)" = 403 ]; ok "a virtual host with its own inline rules is covered too"
[ "$(grep -c '^SecRule' "$D/rules.conf")" = 2 ] && ! grep -q 'generated=' "$D/rules.conf"; ok "rules.conf is written from the template, not copied from the download"
grep -q "@ipMatchFromFile $D/threat-blocklist-high.txt" "$D/rules.conf"; ok "lists are referenced by absolute path, whatever nginx's working directory"

# What counts as a change.
pull valid
[ $RC = 1 ]; ok "an unchanged update does not ask for a reload (rc 1)"
pull restamped
[ $RC = 1 ]; ok "a new generation comment alone does not reload"

# A tier the image never heard of.
pull critical
[ $RC = 0 ] && [ -f "$D/threat-blocklist-critical.txt" ] && [ ! -e "$D/threat-blocklist-low.txt" ]; ok "a new tier is installed without an image change"
reload
[ "$(as $CRIT /)" = 403 ] && logged 51403; ok "the new tier is enforced"
pull valid
reload
[ "$(as $CRIT /)" = 200 ]; ok "a denying tier dropped by the service is no longer enforced"

# A rule id a virtual host already uses is refused before the swap.
pull valid; BEFORE=$(snapshot)
cp /etc/nginx/nginx.conf "${WORK}/nginx.conf.saved"
sed -i "s|#INLINE|modsecurity_rules 'SecRule ARGS:x \"@streq y\" \"id:51403,phase:1,pass,nolog\"';|" /etc/nginx/nginx.conf
grep -q "id:51403" /etc/nginx/nginx.conf && nginx -t -q 2>/dev/null; ok "a virtual host with inline rule 51403 loads before the update"
pull critical
[ $RC = 1 ] && [ "$(snapshot)" = "$BEFORE" ] && grep -q "rule id 51403 is already used" "${WORK}/out"; ok "a rule id already used in the nginx configuration is refused before the swap"
# The same clash from a rules file outside the scanned directories: the full check rolls back.
cp "${WORK}/nginx.conf.saved" /etc/nginx/nginx.conf
printf 'SecRule ARGS:x "@streq y" "id:51403,phase:1,pass,nolog"\n' > "${WORK}/clash.conf"
sed -i "s|#INLINE|modsecurity_rules_file ${WORK}/clash.conf;|" /etc/nginx/nginx.conf
nginx -t -q 2>/dev/null; ok "a virtual host loading rule 51403 from an outside file loads before the update"
pull critical
[ $RC = 1 ] && [ "$(snapshot)" = "$BEFORE" ] && nginx -t -q 2>/dev/null && grep -q "does not load with the new rules" "${WORK}/out"; ok "rules that break the full configuration are rolled back (rc 1)"
cp "${WORK}/nginx.conf.saved" /etc/nginx/nginx.conf

# Refused updates keep the previous rules and lists.
pull valid; BEFORE=$(snapshot)
for c in engineoff ctl idrange url traversal mismatch dupid dupline noetag staleetag private blanket \
	garbagelist missinglist zerobyte absent nul nulonly crrules crlist
do
	pull "$c"
	[ $RC = 1 ] && [ "$(snapshot)" = "$BEFORE" ]; ok "update '$c' is refused and the previous rules kept"
done
# The service is down: nothing listening, or answering 503.
run THREAT_BLOCKLIST_MODSECURITY_URL="https://127.0.0.1:8444/valid/m"
[ $RC = 1 ] && [ "$(snapshot)" = "$BEFORE" ] && grep -q "failed; keeping previous rules" "${WORK}/out"; ok "a refused connection keeps the previous rules (rc 1)"
pull down
[ $RC = 1 ] && [ "$(snapshot)" = "$BEFORE" ] && grep -q "failed; keeping previous rules" "${WORK}/out"; ok "a 503 from the service keeps the previous rules (rc 1)"
nginx -t -q 2>/dev/null && [ "$(as $HIGH /)" = 403 ]; ok "with the service down, nginx still loads and the previous rules still deny"
LEFT=$(find "$(dirname "$D")" -maxdepth 1 \( -name "$(basename "$D").new.*" -o -name "$(basename "$D").old" \) | wc -l)
[ "$LEFT" = 0 ]; ok "no staging directory is left behind"

# Empty forms.
pull emptytier
[ $RC = 0 ] && nginx -t -q 2>/dev/null; ok "a referenced tier with an empty list is accepted"
pull none
[ $RC = 0 ] && ! grep -q SecRule "$D/rules.conf"; ok "rules with no tier are accepted and clear the rules"
grep -q "^WARN: .*every threat blocklist rule is removed" "${WORK}/out"; ok "dropping from some rules to none is logged as a warning"
reload
[ "$(as $HIGH /)" = 200 ]; ok "with no rule, a formerly denied address passes"

pull valid; BEFORE=$(snapshot)
START=$(date +%s); run THREAT_BLOCKLIST_TIMEOUT=2 THREAT_BLOCKLIST_MODSECURITY_URL="https://127.0.0.1:8443/slow/m"; ELAPSED=$(( $(date +%s) - START ))
[ $RC = 1 ] && [ $ELAPSED -le 8 ] && [ "$(snapshot)" = "$BEFORE" ]; ok "trickling lists are cut off by one deadline for the whole pull"

# Transport: http or https, nothing else; the token is never left on disk.
pull none
run THREAT_BLOCKLIST_MODSECURITY_URL="http://127.0.0.1:8081/valid/m"
[ $RC = 0 ] && [ -f "$D/threat-blocklist-high.txt" ]; ok "a plain http URL is pulled"
run THREAT_BLOCKLIST_MODSECURITY_URL="ftp://127.0.0.1/valid/m"
[ $RC = 1 ] && grep -q "not http or https" "${WORK}/out"; ok "a scheme other than http or https is refused"
pull none
run THREAT_BLOCKLIST_TOKEN=FAKE_test_token THREAT_BLOCKLIST_MODSECURITY_URL="https://127.0.0.1:8443/valid/m"
[ $RC = 0 ] && ! grep -rqs FAKE_test_token /tmp "${D}"; ok "the token is not left in any file after a pull"
run THREAT_BLOCKLIST_TOKEN="$(printf 'abc\ncheck_certificate = off')" THREAT_BLOCKLIST_MODSECURITY_URL="https://127.0.0.1:8443/valid/m"
[ $RC = 1 ] && grep -q "THREAT_BLOCKLIST_TOKEN holds characters" "${WORK}/out"; ok "a token that could add wget directives is refused"
THREAT_BLOCKLIST_TOKEN=FAKE_signal_token THREAT_BLOCKLIST_TIMEOUT=2 THREAT_BLOCKLIST_MODSECURITY_URL="https://127.0.0.1:8443/slow/m" \
	nginx_update_threat_blocklist_modsecurity >"${WORK}/out" 2>&1 &
sleep 1; kill -TERM $!; wait $!
! grep -rqs FAKE_signal_token /tmp "${D}"; ok "the token is not left in any file when the pull is killed"

# A run killed between the two renames of the swap.
pull valid; BEFORE=$(snapshot)
mv "$D" "$D.old"
# A refused pull: only the restore can bring the previous rules back.
pull absent
[ -d "$D" ] && [ ! -e "$D.old" ] && [ "$(snapshot)" = "$BEFORE" ] && nginx -t -q 2>/dev/null \
	&& grep -q "was missing; restored the previous rules" "${WORK}/out"; ok "a directory left only as .old is restored on the next run"
rm -rf "$D" "$D.old"
run THREAT_BLOCKLIST_MODSECURITY_URL=
[ -f "$D/rules.conf" ] && ! grep -q SecRule "$D/rules.conf" && nginx -t -q 2>/dev/null; ok "a missing rules directory is recreated empty, so nginx still loads"

# The address from the scheduler-rendered file, read again on every run.
pull none
mkdir -p /local
printf 'THREAT_BLOCKLIST_MODSECURITY_URL=http://127.0.0.1:8081/valid/m\n' > /local/threat-blocklist.env
run
[ $RC = 0 ] && [ -f "$D/threat-blocklist-high.txt" ]; ok "the URL is read from /local/threat-blocklist.env"
printf 'THREAT_BLOCKLIST_MODSECURITY_URL=http://127.0.0.1:8081/critical/m\n' > /local/threat-blocklist.env
run
[ $RC = 0 ] && [ -f "$D/threat-blocklist-critical.txt" ]; ok "a new address in the file applies on the next run, without a restart"
# A job value the updater does not use, with a `$` in it, must not stop it.
pull none
printf 'OTHER_SECRET=pa$sword\n' > /local/application.env
printf 'THREAT_BLOCKLIST_MODSECURITY_URL=http://127.0.0.1:8081/valid/m\n' > /local/threat-blocklist.env
run
[ $RC = 0 ] && [ -f "$D/threat-blocklist-high.txt" ]; ok "a \$ in another value of application.env does not stop the update"
rm -f /local/threat-blocklist.env /local/application.env

# Switched off.
pull valid
run THREAT_BLOCKLIST_MODSECURITY_URL=
[ $RC = 0 ] && ! grep -q SecRule "$D/rules.conf"; ok "clearing the URL clears the rules (rc 0)"
run THREAT_BLOCKLIST_MODSECURITY_URL=
[ $RC = 1 ]; ok "an unset URL with no rules does nothing (rc 1)"
nginx -t -q 2>/dev/null; ok "nginx still loads after the clear"

echo "passed=${pass} failed=${fail}"
[ "${fail}" -eq 0 ]
