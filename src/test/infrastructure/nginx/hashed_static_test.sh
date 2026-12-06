#!/bin/bash

# Behavioural tests for the hashed static files (include.d/hashed-static.conf and
# include.d/hashed-static-location.conf): the retry on 404 across the whole upstream group, the
# HASHED cache zone, and what is never stored or forwarded. They run inside the nginx image, after
# its own boot (the image's entrypoint renders the configuration), so leave the entrypoint as is:
#
#   docker build -t distributor-nginx-test src/main/infrastructure/nginx
#   docker run --rm -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
#     distributor-nginx-test /test/hashed_static_test.sh
#
# A test virtual host is added next to the image's configuration: three backends in one upstream
# group (two answer 404 for everything, as instances of the other version during a deploy; one
# has the files), a backup answering 503, the same three primaries in a group without backup (with
# max_fails=1, so a 404 counted as a failure would take them out), and in one whose backup answers an
# fallback page with 200 for any path (HTML, plain text or no Content-Type). Each group has a zone, so failure counts are shared by every
# worker, as in the deployed upstreams.
# Needs no network. Exits non-zero when any test fails.

set -u
command -v curl >/dev/null || { echo "curl is not installed in this image"; exit 2; }

HASH=0123456789abcdef
cat > /etc/nginx/vhost.d/hashed-static-test.conf <<'EOF'
upstream hashed_test {
	zone hashed_test 64k;
	server 127.0.0.1:18081 max_fails=3 fail_timeout=5s;
	server 127.0.0.1:18082 max_fails=3 fail_timeout=5s;
	server 127.0.0.1:18083 max_fails=3 fail_timeout=5s;
	server 127.0.0.1:18089 backup;
}
upstream hashed_test_no_backup {
	zone hashed_test_no_backup 64k;
	server 127.0.0.1:18081 max_fails=1 fail_timeout=30s;
	server 127.0.0.1:18082 max_fails=1 fail_timeout=30s;
	server 127.0.0.1:18083 max_fails=1 fail_timeout=30s;
}
upstream hashed_test_html_backup {
	zone hashed_test_html_backup 64k;
	server 127.0.0.1:18081 max_fails=3 fail_timeout=5s;
	server 127.0.0.1:18082 max_fails=3 fail_timeout=5s;
	server 127.0.0.1:18083 max_fails=3 fail_timeout=5s;
	server 127.0.0.1:18088 backup;
}
log_format hashed_test_backend '$request_uri';
server { listen 127.0.0.1:18081; access_log /tmp/backend-18081.log hashed_test_backend;
	location / { return 404; } }
server { listen 127.0.0.1:18082; access_log /tmp/backend-18082.log hashed_test_backend;
	location / { return 404; } }
server { listen 127.0.0.1:18083; access_log /tmp/backend-18083.log hashed_test_backend;
	default_type application/javascript;
	location ~ /missing\. { return 404; }
	location ~ /cookie\. { add_header Set-Cookie "session=FAKE_SESSION; Path=/"; return 200 "cookie file"; }
	location / { return 200 "file=$uri cookie=[$http_cookie] authorization=[$http_authorization]"; } }
server { listen 127.0.0.1:18089; access_log /tmp/backend-18089.log hashed_test_backend;
	location / { return 503; } }
server { listen 127.0.0.1:18088; access_log /tmp/backend-18088.log hashed_test_backend;
	types { }
	default_type text/html;
	location ~ \.plain\. { default_type text/plain; return 200 "fallback text"; }
	location ~ \.notype\. { rewrite ^ /fallback-body break; proxy_pass http://127.0.0.1:18083; proxy_hide_header Content-Type; }
	location / { return 200 "<html>fallback page</html>"; } }
server { listen 8080;
	set $hashed_static_upstream hashed_test;
	include conf.d/include.d/hashed-static-location.conf; }
server { listen 8081;
	set $hashed_static_upstream hashed_test_no_backup;
	include conf.d/include.d/hashed-static-location.conf; }
server { listen 8082;
	set $hashed_static_upstream hashed_test_html_backup;
	include conf.d/include.d/hashed-static-location.conf; }
EOF
nginx -t -q || { echo "test configuration does not load"; exit 2; }
nginx || exit 2
trap 'nginx -s stop' EXIT
sleep 1

PASSED=0
FAILED=0
pass() {
	PASSED=$((PASSED + 1))
	echo "ok   $1"
}
fail() {
	FAILED=$((FAILED + 1))
	echo "FAIL $1: $2"
}
# fetch <port> <path> [curl options]: status in STATUS, headers in /tmp/headers, body in /tmp/body.
fetch() {
	local FETCH_PORT=$1
	local FETCH_PATH=$2
	shift 2
	rm -f /tmp/headers /tmp/body
	STATUS=$(curl -s -D /tmp/headers -o /tmp/body -w '%{http_code}' "$@" "http://127.0.0.1:${FETCH_PORT}${FETCH_PATH}")
}
header() {
	grep -i "^$1:" /tmp/headers | tr -d '\r' | cut -d ' ' -f 2-
}
# requests <backend port> <path>: how many requests the backend received for the path.
requests() {
	grep -c -x -F "$2" "/tmp/backend-$1.log" 2>/dev/null
}
expect() {
	if [ "$2" = "$3" ]
	then
		pass "$1"
	else
		fail "$1" "expected [$3], got [$2]"
	fi
}

# A file only one of three servers has is found whichever server is asked first. Each name is new,
# so each request misses the cache and starts on whichever server the balancer picks.
FOUND=0
for NUMBER in 1 2 3 4 5 6 7 8 9
do
	fetch 8080 "/js/chunk${NUMBER}.${HASH}.js"
	[ "${STATUS}" = "200" ] && FOUND=$((FOUND + 1))
done
expect "retry: a file on one server of three is found every time" "${FOUND}" 9

# Stored in HASHED from the first request, with a year of public immutable caching downstream.
URI=/js/main.${HASH}.js
fetch 8080 "${URI}" -H 'Cookie: session=FAKE_SESSION' -H 'Authorization: Bearer FAKE_TOKEN'
expect "first request: 200" "${STATUS}" 200
expect "first request: cache MISS" "$(header X-Cache-Status)" MISS
expect "first request: immutable for a year" "$(header Cache-Control)" "public, max-age=31536000, immutable"
expect "no Cookie and no Authorization reach the application" "$(cat /tmp/body)" \
	"file=${URI} cookie=[] authorization=[]"
fetch 8080 "${URI}"
expect "second request: cache HIT (stored from the first request)" "$(header X-Cache-Status)" HIT
expect "second request: the application is not asked again" "$(requests 18083 "${URI}")" 1
fetch 8080 "${URI}?variant=1"
expect "query string variant: same entry (HIT)" "$(header X-Cache-Status)" HIT
URI=/js/query.${HASH}.js
fetch 8080 "${URI}?variant=2"
expect "query string: not sent to the application" "$(requests 18083 "${URI}")" 1
sleep 1
HASHED_FILES=$(find /var/cache/nginx-hashed -type f | wc -l)
STATIC_FILES=$(find /var/cache/nginx -type f -regextype posix-extended -regex '.*/[0-9a-f]{32}' | wc -l)
expect "stored under /var/cache/nginx-hashed" "$([ "${HASHED_FILES}" -gt 0 ] && echo yes)" yes
expect "nothing stored in STATIC (/var/cache/nginx)" "${STATIC_FILES}" 0

# A response with Set-Cookie: the cookie never reaches the client, the response is never stored.
URI=/js/cookie.${HASH}.js
fetch 8080 "${URI}"
expect "Set-Cookie: 200" "${STATUS}" 200
expect "Set-Cookie: not sent to the client" "$(header Set-Cookie)" ""
fetch 8080 "${URI}"
expect "Set-Cookie: not stored (second request MISS)" "$(header X-Cache-Status)" MISS

# A file no server has: every primary is asked once, then the backup, whose 503 is final.
URI=/js/missing.${HASH}.js
fetch 8080 "${URI}"
expect "missing everywhere, with backup: the backup's 503" "${STATUS}" 503
expect "missing everywhere, with backup: no-store" "$(header Cache-Control)" no-store
expect "missing everywhere: each primary asked once" \
	"$(requests 18081 "${URI}") $(requests 18082 "${URI}") $(requests 18083 "${URI}")" "1 1 1"
expect "missing everywhere: the backup asked once" "$(requests 18089 "${URI}")" 1
fetch 8080 "${URI}"
expect "missing everywhere, with backup: not stored (second request MISS)" "$(header X-Cache-Status)" MISS

# Without backup: the 404 is final and never stored.
URI=/js/missing.fedcba9876543210.js
fetch 8081 "${URI}"
expect "missing everywhere, no backup: 404" "${STATUS}" 404
expect "missing everywhere, no backup: no-store" "$(header Cache-Control)" no-store
fetch 8081 "${URI}"
expect "missing everywhere, no backup: not stored (second request MISS)" "$(header X-Cache-Status)" MISS

# The 404s never count toward max_fails (1 in 30 s in this group): each primary answered two of them just
# now, and still serves.
URI=/js/after.${HASH}.js
fetch 8081 "${URI}"
expect "after many 404s: still found" "${STATUS}" 200

# A backup answering an HTML page with 200 for any path: passed on, but never stored nor kept downstream.
URI=/js/missing.0f1e2d3c4b5a6978.js
fetch 8082 "${URI}"
expect "HTML fallback from a backup: passed on" "${STATUS}" 200
expect "HTML fallback from a backup: no-store" "$(header Cache-Control)" no-store
fetch 8082 "${URI}"
expect "HTML fallback from a backup: not stored (second request MISS)" "$(header X-Cache-Status)" MISS

# Other types a fallback may answer with: passed on, never stored.
for KIND in plain notype
do
	URI=/js/missing.${KIND}.0f1e2d3c4b5a6978.js
	fetch 8082 "${URI}"
	expect "${KIND} fallback from a backup: passed on" "${STATUS}" 200
	expect "${KIND} fallback from a backup: no-store" "$(header Cache-Control)" no-store
	fetch 8082 "${URI}"
	expect "${KIND} fallback from a backup: not stored (second request MISS)" "$(header X-Cache-Status)" MISS
done

# A font (font/woff2 from the image's mime types) is one of the stored types.
URI=/font/archivo.${HASH}.woff2
fetch 8080 "${URI}"
fetch 8080 "${URI}"
expect "font: stored (second request HIT)" "$(header X-Cache-Status)" HIT
expect "font: immutable for a year" "$(header Cache-Control)" "public, max-age=31536000, immutable"

echo "${PASSED} passed, ${FAILED} failed"
[ "${FAILED}" -eq 0 ]
