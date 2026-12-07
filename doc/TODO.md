# TODO

Follow-ups found along the way, outside the change that found them.

- `include.d/access-php.conf` (rule 800240) still sets the CRS 3 `tx.restricted_extensions`
  list. Since CRS 4.31 the default list (and `crs-setup.conf` 900240) carries more extensions
  (`.sh/`, `.lock/`, `.tmp/`, `.crt/`, ...), so a vhost that includes it blocks fewer
  extensions than the others. Rebase it on the 900240 list without `.php/`.
- `nginx_update_security_rules` works on `/etc/modsecurity/crs/...`, but the image installs CRS
  under `/etc/modsecurity.d/crs/`. It creates an empty file in a directory nothing includes, so
  the `REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf.default` template never becomes live.
- HTTP/3 (QUIC), for clients on unstable mobile networks (connection migration, no head-of-line
  blocking across streams). The nginx binary the image runs (the official one) is already built
  `--with-http_v3_module`; what is missing is a `listen 443 quic reuseport` next to each `443 ssl`
  listener, an `Alt-Svc` header, and UDP 443 open on the load balancer and the container port
  mappings.
- Brotli is not added to the nginx image (owner decision): compress with Brotli in the CDN
  (CloudFront) or precompress static assets at build time instead.
- The `proxy_set_header Early-Data $ssl_early_data` in `http.d/ssl.conf` does not reach virtual
  hosts that set any `proxy_set_header` of their own (`ssl-proxy-preserve.conf` does), as nginx
  inherits `proxy_set_header` only when a level sets none. Unsafe methods in early data get 425 at
  the edge now, so upstreams see only GET, HEAD and OPTIONS in early data; add the header to
  `ssl-proxy-preserve.conf` if an upstream ever needs to know.
- AGENTS.md says nginx is built from source, but the image runs the official `/usr/sbin/nginx`
  of the `nginx:${NGINX_VERSION}` base; the source build only provides the dynamic modules
  (`--with-compat`) and leaves an unused binary under `/usr/local/nginx`. Say so in AGENTS.md, or
  drop the unused binary.
