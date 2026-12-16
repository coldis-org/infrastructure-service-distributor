#!/bin/bash

# Behavioural tests for nginx_update_threat_blocklist_modsecurity and the rules
# it installs. They run inside the nginx image, against the scripts and the
# ModSecurity configuration it installs (CRS included), with a throwaway nginx
# serving the rules and lists, and a test server whose client address comes
# from X-Forwarded-For (realip), as behind a CDN:
#
#   docker build -t distributor-nginx-test src/main/infrastructure/nginx
#   docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
#     distributor-nginx-test /test/threat_blocklist_modsecurity_test.sh
#
# The container's nginx.conf is replaced with a minimal one. No network needed.
# Exits non-zero when any test fails.

set -u
command -v nginx_update_threat_blocklist_modsecurity >/dev/null \
	|| { echo "nginx_update_threat_blocklist_modsecurity is not installed in this image"; exit 2; }

# The boot renders these files with envsubst; render the variables they use here.
export MODSEC_AUDIT_LOG=Off REQLIMIT_STATUS=429 REQLIMIT_BAN_TIME=300
# shellcheck disable=SC2016
RENDERED_VARIABLES='${MODSEC_AUDIT_LOG} ${REQLIMIT_STATUS} ${REQLIMIT_BAN_TIME}'
for FILE in /etc/modsecurity.d/modsecurity.conf /etc/modsecurity.d/crs-setup.conf
do
	envsubst "${RENDERED_VARIABLES}" < "${FILE}" > /tmp/rendered && cat /tmp/rendered > "${FILE}" \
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

cat > /etc/nginx/nginx.conf <<'EOF'
load_module modules/ngx_http_modsecurity_module.so;
events {}
http {
  # Non-disruptive (log-only) matches are logged at info; denies at error.
  error_log /tmp/error.log info;
  include /etc/nginx/conf.d/http.d/modsecurity.conf;
  set_real_ip_from 127.0.0.1;
  real_ip_header X-Forwarded-For;
  server { listen 127.0.0.1:8081; modsecurity off; root /srv/f;
    location ~ ^/(?<c>[^/]+)/m$ { try_files /$c/rules =404; }
    location ~ ^/(?<c>[^/]+)/m/(?<t>[^/]+)$ { try_files /$c/$t =404; }
  }
  server { listen 8080;
    location / { return 200 "public\n"; }
    location /intranet { allow 203.0.113.0/24; allow 198.51.100.0/24; allow 192.0.2.0/24; deny all; return 200 "intranet\n"; }
    location /wafoff { modsecurity off; return 200 "wafoff\n"; }
  }
}
EOF
nginx -t -q && nginx || { echo "test nginx failed to start"; exit 2; }

pass=0; fail=0
# Records the exit status of the command just before it.
ok() { local status=$?; if [ ${status} -eq 0 ]; then pass=$((pass+1)); echo "PASS: $1"; else fail=$((fail+1)); echo "FAIL: $1"; cat /tmp/out; fi; }
pull() { THREAT_BLOCKLIST_MODSECURITY_URL="http://127.0.0.1:8081/$1/m" nginx_update_threat_blocklist_modsecurity >/tmp/out 2>&1; RC=$?; }
run() { env "$@" nginx_update_threat_blocklist_modsecurity >/tmp/out 2>&1; RC=$?; }
reload() { nginx -s reload && sleep 1; }
as() { wget -q -O /dev/null -S --header "X-Forwarded-For: $1" "http://127.0.0.1:8080$2" 2>&1 | awk '/HTTP\//{print $2}' | tail -1; }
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
grep -q "id \"51400\"" /tmp/error.log && grep -q "threat-blocklist/low" /tmp/error.log; ok "a log-only match is logged with its rule id and tag"
grep -q "id \"51402\"" /tmp/error.log; ok "the deny is logged with its rule id"
[ "$(as $OTHER /)" = 200 ]; ok "an address in no list passes"
[ "$(as $HIGH /wafoff)" = 200 ]; ok "a location with ModSecurity off is not covered"

# What counts as a change.
pull valid
[ $RC = 1 ]; ok "an unchanged update does not ask for a reload (rc 1)"
pull restamped
[ $RC = 1 ]; ok "a new generation comment alone does not reload"

# A tier the image never heard of.
pull critical
[ $RC = 0 ] && [ -f "$D/threat-blocklist-critical.txt" ] && [ ! -e "$D/threat-blocklist-low.txt" ]; ok "a new tier is installed without an image change"
reload
[ "$(as $CRIT /)" = 403 ] && grep -q "id \"51403\"" /tmp/error.log; ok "the new tier is enforced"
[ "$(as $LOW /)" = 200 ]; ok "a tier dropped by the service is no longer enforced"

# Refused updates keep the previous rules and lists.
pull valid; BEFORE=$(snapshot)
for c in engineoff ctl idrange url traversal mismatch dupid dupline noetag staleetag private blanket \
	garbagelist missinglist zerobyte absent
do
	pull "$c"
	[ $RC = 1 ] && [ "$(snapshot)" = "$BEFORE" ]; ok "update '$c' is refused and the previous rules kept"
done
LEFT=$(find "$(dirname "$D")" -maxdepth 1 \( -name "$(basename "$D").new.*" -o -name "$(basename "$D").old" \) | wc -l)
[ "$LEFT" = 0 ]; ok "no staging directory is left behind"

# Empty forms.
pull emptytier
[ $RC = 0 ] && nginx -t -q 2>/dev/null; ok "a referenced tier with an empty list is accepted"
pull none
[ $RC = 0 ] && ! grep -q SecRule "$D/rules.conf"; ok "rules with no tier are accepted and clear the rules"
reload
[ "$(as $HIGH /)" = 200 ]; ok "with no rule, a formerly denied address passes"

# The token: https only.
run THREAT_BLOCKLIST_TOKEN=t0k3n THREAT_BLOCKLIST_MODSECURITY_URL="http://127.0.0.1:8081/valid/m"
[ $RC = 1 ] && grep -q "not https" /tmp/out && ! grep -rq t0k3n /tmp/wget* 2>/dev/null; ok "a token with a non-https URL stops the pull"

# Switched off.
pull valid
run THREAT_BLOCKLIST_MODSECURITY_URL=
[ $RC = 0 ] && ! grep -q SecRule "$D/rules.conf"; ok "clearing the URL clears the rules (rc 0)"
run THREAT_BLOCKLIST_MODSECURITY_URL=
[ $RC = 1 ]; ok "an unset URL with no rules does nothing (rc 1)"
nginx -t -q 2>/dev/null; ok "nginx still loads after the clear"

echo "passed=${pass} failed=${fail}"
[ "${fail}" -eq 0 ]
