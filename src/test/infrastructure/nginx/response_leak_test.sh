#!/bin/bash

# Behavioural tests for the CRS response-body leak checks on 4xx responses (rule 50220 in
# include.d/security-internet.conf). They run inside the nginx image, against the ModSecurity
# configuration, CRS rules and include.d files it installs:
#
#   docker build -t distributor-nginx-test src/main/infrastructure/nginx
#   docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
#     distributor-nginx-test /test/response_leak_test.sh
#
# The container's nginx.conf is replaced with a minimal one: a backend without ModSecurity
# answering fixed JSON bodies, and in front of it an internet virtual host, an intranet one and an
# internet one that removes rule 50220. Needs no network. Exits non-zero when any test fails.

set -u
command -v curl >/dev/null || { echo "curl is not installed in this image"; exit 2; }

# The boot renders these files with envsubst; render the variables they use here.
export MODSEC_AUDIT_LOG=Off REQLIMIT_STATUS=429 REQLIMIT_BAN_TIME=300
# The list names the variables for envsubst; the shell must not expand them.
# shellcheck disable=SC2016
RENDERED_VARIABLES='${MODSEC_AUDIT_LOG} ${REQLIMIT_STATUS} ${REQLIMIT_BAN_TIME}'
for FILE in /etc/modsecurity.d/modsecurity.conf /etc/modsecurity.d/crs-setup.conf
do
	if ! envsubst "${RENDERED_VARIABLES}" < "${FILE}" > /tmp/rendered || ! cat /tmp/rendered > "${FILE}"
	then
		echo "cannot render ${FILE}"
		exit 2
	fi
done

# Bodies. Each validation message carries a phrase of the CRS PHP error list (php-errors.data,
# rule 953100); the server errors carry a PostgreSQL driver exception (951240) and a Java stack
# trace (952110).
VALIDATION_BETWEEN='{"message":"Installments must be between 2 and 10."}'
VALIDATION_GREATER='{"message":"Amount must be greater than 0."}'
VALIDATION_OWNER='{"message":"Quantity must be between 1 and 10."}'
SQL_ERROR='{"error":"org.postgresql.util.PSQLException: ERROR: relation does not exist"}'
JAVA_ERROR='{"error":"java.lang.IllegalStateException: closed\\n\\tat org.example.Service.run(Service.java:10)"}'
STATUS_TOKEN='{"code":"HY001","status":"ok"}'

cat > /etc/nginx/nginx.conf <<EOF
load_module modules/ngx_http_modsecurity_module.so;
events {}
http {
  error_log /tmp/error.log info;
  include /etc/nginx/conf.d/http.d/modsecurity.conf;
  server { listen 127.0.0.1:8081; modsecurity off; default_type application/json;
    location = /400/between { return 400 '${VALIDATION_BETWEEN}'; }
    location = /400/greater { return 400 '${VALIDATION_GREATER}'; }
    location = /400/owner { return 400 '${VALIDATION_OWNER}'; }
    location = /422/between { return 422 '${VALIDATION_BETWEEN}'; }
    location = /400/sql { return 400 '${SQL_ERROR}'; }
    location = /500/sql { return 500 '${SQL_ERROR}'; }
    location = /500/java { return 500 '${JAVA_ERROR}'; }
    location = /500/between { return 500 '${VALIDATION_BETWEEN}'; }
    location = /200/between { return 200 '${VALIDATION_BETWEEN}'; }
    location = /200/token { return 200 '${STATUS_TOKEN}'; }
    location = /200/plain { return 200 '{"status":"ok"}'; }
  }
  server { listen 8080; include conf.d/include.d/security-internet.conf;
    location / { proxy_pass http://127.0.0.1:8081; } }
  server { listen 8082; include conf.d/include.d/security-intranet.conf;
    location / { proxy_pass http://127.0.0.1:8081; } }
  server { listen 8083; include conf.d/include.d/security-internet.conf;
    modsecurity_rules 'SecRuleRemoveById 50220';
    location / { proxy_pass http://127.0.0.1:8081; } }
}
EOF
nginx -t -q || { echo "test configuration does not load"; exit 2; }
nginx || exit 2
trap 'nginx -s stop' EXIT
sleep 1

PASSED=0
FAILED=0
# check <description> <port> <path> <expected status, or "refused">
# A response refused in the body phase has its headers sent already: nginx drops the connection
# without the body, so a refusal is a failed transfer or an empty body, whatever status curl saw.
check() {
	rm -f /tmp/body
	STATUS=$(curl -s -o /tmp/body -w '%{http_code}' -H 'Host: test.example' "http://127.0.0.1:$2$3")
	CURL_EXIT=$?
	if [ "${CURL_EXIT}" -eq 0 ] && [ -s /tmp/body ]
	then
		RESULT=${STATUS}
	else
		RESULT=refused
	fi
	if [ "${RESULT}" = "$4" ]
	then
		PASSED=$((PASSED + 1))
		echo "ok   $1"
	else
		FAILED=$((FAILED + 1))
		echo "FAIL $1: expected $4, got ${RESULT} (status ${STATUS}, curl exit ${CURL_EXIT})"
	fi
}

# Internet virtual host: 4xx bodies pass.
check "internet: 400 validation (between) passes" 8080 /400/between 400
check "internet: 400 validation (greater) passes" 8080 /400/greater 400
check "internet: 400 validation (between 1 and 10) passes" 8080 /400/owner 400
check "internet: 422 validation passes" 8080 /422/between 422
check "internet: 400 with a SQL error passes" 8080 /400/sql 400
# Internet virtual host: 5xx and 2xx bodies are still scanned.
check "internet: 500 with a SQL error is refused" 8080 /500/sql refused
check "internet: 500 with a Java stack trace is refused" 8080 /500/java refused
check "internet: 500 with a PHP error phrase is refused" 8080 /500/between refused
check "internet: 200 with a PHP error phrase is refused" 8080 /200/between refused
check "internet: 200 with an ODBC-like status token passes" 8080 /200/token 200
check "internet: 200 plain passes" 8080 /200/plain 200
# Intranet virtual host: 4xx bodies are still scanned.
check "intranet: 400 validation is refused" 8082 /400/between refused
check "intranet: 400 with a SQL error is refused" 8082 /400/sql refused
check "intranet: 200 plain passes" 8082 /200/plain 200
# Internet virtual host without rule 50220: 4xx bodies are scanned again.
check "internet without 50220: 400 validation is refused" 8083 /400/between refused
check "internet without 50220: 400 with a SQL error is refused" 8083 /400/sql refused
check "internet without 50220: 200 plain passes" 8083 /200/plain 200

echo "${PASSED} passed, ${FAILED} failed"
[ "${FAILED}" -eq 0 ]
