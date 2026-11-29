#!/bin/bash

# Behavioural tests for the multipart request body rules of the nginx image's
# modsecurity.conf (200002 body error, 200003 strict multipart, 200004
# unmatched boundary). They run inside the nginx image, with the image's own
# /etc/modsecurity.d (CRS included) in front of a throwaway backend that
# answers 200:
#
#   docker build -t distributor-nginx-test src/main/infrastructure/nginx
#   docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
#     distributor-nginx-test /test/modsecurity_multipart_test.sh
#
# To test a changed modsecurity.conf in an already released image, mount it and
# point MODSEC_CONF at it:
#
#   docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
#     -v "$PWD/src/main/infrastructure/nginx/config/modsecurity/modsecurity.conf:/msc/modsecurity.conf:ro" \
#     -e MODSEC_CONF=/msc/modsecurity.conf \
#     coldis/infrastructure-service-distributor-nginx:1.9.12 /test/modsecurity_multipart_test.sh
#
# The container's nginx.conf is not used. No network needed. Exits non-zero
# when any test fails.

set -u
MODSEC_CONF=${MODSEC_CONF:-/etc/modsecurity.d/modsecurity.conf}
WORK=/tmp/modsecurity-test
rm -rf "${WORK}" && cp -r /etc/modsecurity.d "${WORK}" || { echo "cannot copy /etc/modsecurity.d"; exit 2; }
cp "${MODSEC_CONF}" "${WORK}/modsecurity.conf" || { echo "cannot copy ${MODSEC_CONF}"; exit 2; }
# Rendered the way nginx_variables does at boot: every environment variable
# (the image's ENV defaults) in every top-level file.
ENV_VARIABLES=$(awk 'BEGIN{for(v in ENVIRON) print "$"v}')
for FILE in "${WORK}"/*
do
	if [ -f "${FILE}" ]
	then
		envsubst "${ENV_VARIABLES}" < "${FILE}" > "${FILE}.rendered" && mv "${FILE}.rendered" "${FILE}"
	fi
done

cat > /tmp/modsecurity-test-nginx.conf <<EOF
load_module modules/ngx_http_modsecurity_module.so;
error_log /tmp/modsecurity-test-error.log info;
pid /tmp/modsecurity-test-nginx.pid;
events {}
http {
	access_log off;
	server { listen 127.0.0.1:8081; location / { return 200 "ok"; } }
	server {
		listen 127.0.0.1:8080;
		client_max_body_size 30m;
		modsecurity on;
		modsecurity_rules_file ${WORK}/modsecurity.conf;
		location / { proxy_pass http://127.0.0.1:8081; }
	}
}
EOF
nginx -t -q -c /tmp/modsecurity-test-nginx.conf && nginx -c /tmp/modsecurity-test-nginx.conf \
	|| { echo "test nginx failed to start"; cat /tmp/modsecurity-test-error.log; exit 2; }

pass=0
fail=0
BODY=/tmp/modsecurity-test-body
LOG=/tmp/modsecurity-test-error.log

# Sends BODY with the given boundary; prints "<status> <ids of the 2000xx rules that denied>".
send() {
	: > "${LOG}"
	STATUS=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: upload.test' \
		-H "Content-Type: multipart/form-data; boundary=${1}" --data-binary "@${BODY}" http://127.0.0.1:8080/upload)
	sleep 0.2
	IDS=$(grep 'Access denied' "${LOG}" | grep -o 'id "2000[0-9][0-9]"' | grep -o '[0-9]*' | sort -u | tr '\n' ' ')
	echo "${STATUS} ${IDS}" | sed 's/ *$//'
}

# check <name> <boundary> <expected "status ids">; the body is in BODY.
check() {
	RESULT=$(send "${2}")
	if [ "${RESULT}" = "${3}" ]
	then
		pass=$((pass+1)); echo "PASS: ${1} (${RESULT})"
	else
		fail=$((fail+1)); echo "FAIL: ${1} (got '${RESULT}', expected '${3}')"
	fi
}

# body <printf %b format>: writes BODY.
body() { printf '%b' "${1}" > "${BODY}"; }

CHROME=----WebKitFormBoundary7MA4YWxkTrZu0gW
FIREFOX=---------------------------31415926535897932384626433
CD='Content-Disposition: form-data; name='
# A JPEG-like binary: JFIF header, NUL, CR, LF, a bare "--" and high bytes.
JPEG='\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xdb\x00C\x00\x08\r\n--\x06\x06\x07\x06\x05\x08\x07\x07\x07\t\t\x08\n\x0c\x14\r\x0c\x0b\x0b\x0c\x19\x12\x13\x0f\x14\x1d\x1a\x1f\x1e\x1d\x1a\x1c\x1c $.\x27 ",#\x1c\x1c(7),01444\x1f\x279=82<.342\xff\xd9'
PDF='%PDF-1.4\r\n%\xe2\xe3\xcf\xd3\r\n1 0 obj\r\n<< /Type /Catalog /Pages 2 0 R >>\r\nendobj\r\n----------\r\nstream\r\n\x00\x01\x02--\r\nendstream\r\ntrailer\r\n<< /Root 1 0 R >>\r\n%%EOF\r\n'

echo "== well-formed browser bodies (closing boundary followed by CRLF)"
body "--${CHROME}\r\n${CD}\"name\"\r\n\r\nMaria da Silva\r\n--${CHROME}--\r\n"
check "text field only" "${CHROME}" "200"
body "--${CHROME}\r\n${CD}\"id\"\r\n\r\n42\r\n--${CHROME}\r\n${CD}\"file\"; filename=\"statement.csv\"\r\nContent-Type: text/csv\r\n\r\ndate,amount\r\n2026-11-01,10.50\r\n2026-11-02,-3.20\r\n--${CHROME}--\r\n"
check "text field and CSV file" "${CHROME}" "200"
body "--${CHROME}\r\n${CD}\"document\"; filename=\"identity.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n${JPEG}\r\n--${CHROME}--\r\n"
check "JPEG file" "${CHROME}" "200"
body "--${FIREFOX}\r\n${CD}\"type\"\r\n\r\nbank-statement\r\n--${FIREFOX}\r\n${CD}\"file\"; filename=\"statement.pdf\"\r\nContent-Type: application/pdf\r\n\r\n${PDF}\r\n--${FIREFOX}--\r\n"
check "text field and PDF file (Firefox boundary)" "${FIREFOX}" "200"
body "--${CHROME}\r\n${CD}\"key\"; filename=\"key.pem\"\r\nContent-Type: application/x-pem-file\r\n\r\n-----BEGIN PUBLIC KEY-----\r\nMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE\r\n-----END PUBLIC KEY-----\r\n--${CHROME}--\r\n"
check "file with dash lines (PEM)" "${CHROME}" "200"
body "--${CHROME}\r\n${CD}\"name\"\r\n\r\nMaria da Silva\r\n--${CHROME}--"
check "closing boundary without trailing CRLF" "${CHROME}" "200"
printf 'a,b\r\n1,2\r\n' > /tmp/modsecurity-test.csv
: > "${LOG}"
CURL_STATUS=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: upload.test' -F "id=42" \
	-F "file=@/tmp/modsecurity-test.csv;type=text/csv" http://127.0.0.1:8080/upload)
if [ "${CURL_STATUS}" = 200 ]
then
	pass=$((pass+1)); echo "PASS: curl -F text field and CSV file (${CURL_STATUS})"
else
	fail=$((fail+1)); echo "FAIL: curl -F text field and CSV file (got ${CURL_STATUS}, expected 200)"
fi

echo "== unmatched boundary (200004)"
body "--${CHROME}\r\n${CD}\"a\"\r\n\r\nhello\r\n--other\r\n${CD}\"b\"\r\n\r\nx\r\n--${CHROME}--"
check "a foreign boundary line is denied" "${CHROME}" "403 200004"
body "--${CHROME}\r\n${CD}\"a\"\r\n\r\nhello --${CHROME} inside\r\n--${CHROME}--"
check "our boundary inside a line is denied" "${CHROME}" "403 200004"
# Known limit of libmodsecurity 3.0.17: a matched boundary after the unmatched
# line resets MULTIPART_UNMATCHED_BOUNDARY from 1 to 2, the value every
# well-formed browser body has, so no value of it tells the two apart.
# When a libmodsecurity release tells them apart, expect "403 200004" here
# instead of deleting the case.
body "--${CHROME}\r\n${CD}\"a\"\r\n\r\nhello\r\n--other\r\n${CD}\"b\"\r\n\r\nx\r\n--${CHROME}--\r\n"
check "known limit: a foreign boundary line before a CRLF-closed boundary passes" "${CHROME}" "200"

echo "== broken bodies (200002, 200003)"
body "--${CHROME}\r\n${CD}\"a\"\r\n\r\nhello\r\n"
check "missing closing boundary" "${CHROME}" "400 200002"
body "--${CHROME}\r\n${CD}\"a\"\r\n\r\nhello\r\n--${CHROME}-evil\r\n\r\nx\r\n--${CHROME}--\r\n"
check "boundary followed by garbage" "${CHROME}" "400 200002"
body "preamble\r\n--${CHROME}\r\n${CD}\"a\"\r\n\r\nhello\r\n--${CHROME}--\r\n"
check "data before the first boundary" "${CHROME}" "400 200003"
body "--${CHROME}\r\n${CD}\"a\"\r\n\r\nhello\r\n--${CHROME}--\r\nsmuggled\r\n"
check "data after the closing boundary" "${CHROME}" "400 200003"
body "--${CHROME}\n${CD}\"a\"\n\nhello\n--${CHROME}--\n"
check "LF-only line endings" "${CHROME}" "400 200003"
body "--${CHROME}\r\n${CD}\"a\"\r\n\r\n--${CHROME}--\r\n"
check "part without data" "${CHROME}" "400 200002"

nginx -s quit -c /tmp/modsecurity-test-nginx.conf 2>/dev/null
echo "== ${pass} passed, ${fail} failed"
[ "${fail}" = 0 ]
