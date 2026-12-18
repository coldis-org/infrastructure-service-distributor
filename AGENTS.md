# AGENTS.md

Edge and proxy images of the coldis platform (GitHub `coldis-org/infrastructure-service-distributor`):
nginx built from source with ModSecurity (OWASP CRS) and the VTS status module, an nginx variant
that exposes its configuration, an haproxy layer-4 balancer, pgbouncer built from source on Alpine
with LDAP authentication, and an Apache httpd with ModSecurity. No application code; `pom.xml` (parent
`org.coldis:configuration`) carries no build of its own.

Image layering: `nginx` copies the `os_*` scripts out of `coldis/infrastructure-os` in a build
stage and builds on the official `nginx` image; `nginx-config` builds `FROM` a released `nginx`
image (`coldis/infrastructure-service-distributor-nginx:1.9.24`). `layer4`, `pg` and `web` build
on upstream images (`haproxy:2.3.7`, `alpine:3.24.3`, `httpd:2.4.48-buster`).

## Layout

All under `src/main/infrastructure/`.

| Path | Holds |
|------|-------|
| `nginx/` | nginx `NGINX_VERSION` (1.30.9) + ModSecurity, VTS, NDK, set-misc; the official base image also ships njs (`nginx-module-njs`, versioned with the `nginx:${NGINX_VERSION}` tag) in `/etc/nginx/modules`, not loaded: enable it with `load_module modules/ngx_http_js_module.so;` in `nginx.conf`; OWASP CRS `CRS_VERSION` (4.31.0) rules downloaded at build into `/etc/modsecurity.d/crs`; `config/nginx`, `config/modsecurity` (`crs-setup.conf` with the local settings, next to the upstream `crs-setup.conf.example` it is diffed against), `html/`, `script/nginx_*.sh`, `cron/nginx_jobs` |
| `nginx-config/` | Adds `nginx_expose_conf` and an extra `vhost.d/config.conf` on top of `nginx` |
| `layer4/` | haproxy: `config/*.cfg`, `script/haproxy_*.sh`, `cron/haproxy_jobs`, `rsyslog.conf` |
| `pg/` | pgbouncer `PGBOUNCER_VERSION` (1.26.1, Alpine, `--with-ldap --with-cares`): `config/pgbouncer.ini`, `script/pgbouncer_*.sh`, `patch/*.patch` (applied to the source before the build; `pool-stats.patch` adds the admin command `SHOW POOL_STATS`, the `SHOW STATS_TOTALS` counters per database/user pair) |
| `web/` | Apache httpd: `config/` (with `extra/crs`), `config/original/` (upstream reference copies), `script/apache_*.sh`, `cron/apache_jobs` |
| `*/service.json` | Marathon-style app definitions |

## Commands

No build script or CI. Each image builds from its folder:

```bash
docker build -t coldis/infrastructure-service-distributor-nginx:<tag> src/main/infrastructure/nginx
docker build src/main/infrastructure/<nginx-config|layer4|pg>
```

`web` does not build from a clean checkout: its Dockerfile copies `static/`, which is not in the
repository.

The threat-blocklist test runs inside a built `nginx` image, against the script and conf.d files it
installs (needs network once, for openssl):

```bash
docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
  coldis/infrastructure-service-distributor-nginx:<tag> /test/threat_blocklist_test.sh
```

Run it on any change to `nginx_update_threat_blocklist`, `nginx_threat_blocklist_check` or the
`threat-blocklist*` files, and record the result in the local check (`tests=<passed>/<run>`).

The ModSecurity threat-blocklist test runs the same way (needs network once, for openssl), against
`nginx_update_threat_blocklist_modsecurity`, the image's ModSecurity configuration and CRS: rules
and per-tier lists pulled, refused updates, deny and log-only tiers, an intranet location, a
location with ModSecurity off:

```bash
docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
  coldis/infrastructure-service-distributor-nginx:<tag> /test/threat_blocklist_modsecurity_test.sh
```

Run it on any change to `nginx_update_threat_blocklist_modsecurity`, `nginx_threat_blocklist_check`,
`http.d/modsecurity.conf` or `config/modsecurity`, and record the result the same way.

The response leak test runs the same way (no network), against the image's ModSecurity
configuration, CRS rules and `security-internet.conf` / `security-intranet.conf`:

```bash
docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
  coldis/infrastructure-service-distributor-nginx:<tag> /test/response_leak_test.sh
```

Run it on any change to those include files, `config/modsecurity` or `CRS_VERSION`, and record the
result the same way.

The hashed static test runs after the image's own boot (keep the entrypoint; no network), with a test
virtual host on `include.d/hashed-static-location.conf` and local backends: the 404 retry across the
group and onto the backup, the `HASHED` zone, and that no cookie, credential, answer of another type, 4xx or 5xx is stored or
forwarded:

```bash
docker run --rm -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
  coldis/infrastructure-service-distributor-nginx:<tag> /test/hashed_static_test.sh
```

Run it on any change to `include.d/hashed-static*.conf`, `http.d/hashed-static.conf`,
`http.d/cache.conf` or the `HASHED_STATIC_*` defaults, and record the result the same way.

The startup and network update test runs the same way (no network, a stand-in for `dig`), against
`nginx_entrypoint` and `nginx_update_nets`: cron starts only after the initial update, the cron jobs
get every boot value back from a root-only `/etc/docker_env`, and overlapping network updates
neither share nor leave temporary files:

```bash
docker run --rm --entrypoint bash -v "$PWD/src/test/infrastructure/nginx:/test:ro" \
  coldis/infrastructure-service-distributor-nginx:<tag> /test/startup_update_test.sh
```

Run it on any change to `nginx_entrypoint`, `nginx_update_nets` or the cron tables, and record the
result the same way.

The pgbouncer test runs on the host with docker: a throwaway OpenLDAP and PostgreSQL, the image
under test and a psql client on a private network (needs network once, for slapd and postgres):

```bash
EXPECT_VERSION=<version> src/test/infrastructure/pg/pgbouncer_test.sh <pg image>
```

Run it on any change to the `pg` image, and record the result the same way.

## Gotchas

- **Config is rendered at boot with `envsubst` over every environment variable.**
  `nginx_variables` does it to every file under `/etc/nginx`, `/etc/nginx/conf.d/*`,
  `/etc/modsecurity.d` and `/etc/rsyslog.conf`; `pgbouncer_init` to `pgbouncer.ini`. An nginx
  `$variable` whose name matches an environment variable is replaced.
- **Cron tables are templates too.** `nginx_jobs` uses `${CERT_UPDATE_SCHEDULE}`,
  `${CONFIG_UPDATE_SCHEDULE}`, `${CERT_CLEANUP_SCHEDULE}`, rendered by `nginx_entrypoint`. Jobs
  load the boot environment from `/etc/docker_env` (written with `export -p`, so quoted; mode 600,
  root's) and log to `/proc/1/fd/1`. The entrypoint starts cron only after its own initial update,
  which cron's `nginx_update_all_config` would otherwise race on the same files.
- **`nginx-config` replaces `nginx_jobs` wholesale** (same file name), so a job added to the
  `nginx` table must be added to the `nginx-config` one as well.
- **A broken config file is moved aside, not fatal.** `nginx_check_config` moves the file with the
  error to `.err` and retests it with backoff (`nginx_revert_config_errors`, state in
  `/etc/nginx/vhost.d/.config_retest_state`), so nginx keeps serving the rest. The entrypoint's
  setup steps all run with `|| true`.
- **`*.conf.default` files are templates, not live config.** `nginx_update_nets` and
  `nginx_update_security_rules` copy them (`networks.conf.default`, `reqlimit*.conf.default`,
  `access-anynet.conf.default`, the CRS exclusions) into the `.conf` that `nginx.conf` includes,
  so edit the `.default` and let the script regenerate.
- **TLS early data (0-RTT) takes only GET, HEAD and OPTIONS.** Any other method in early data
  gets 425 Too Early: a map in `http.d/ssl.conf`, checked by `include.d/ssl.conf` and
  `include.d/ssl-proxy-preserve.conf` (if/return is not valid at http level). The check covers
  only where the file is included: `include.d/ssl.conf` at server level covers the whole virtual
  host, `ssl-proxy-preserve.conf` in a location only that location. A TLS virtual host that
  includes neither keeps 0-RTT for every method.
- **Two threat-blocklist paths.** `nginx_update_threat_blocklist` (`THREAT_BLOCKLIST_URL`) feeds the
  `geo` list, enforced only where `include.d/threat-blocklist.conf` is included (the default
  servers). `nginx_update_threat_blocklist_modsecurity` (`THREAT_BLOCKLIST_MODSECURITY_URL`) installs
  rules in `/etc/modsecurity.d/threat-blocklist`, loaded at http level, so they apply to every
  location where ModSecurity is on, intranet `allow` lists included, and to none where it is off or
  in `DetectionOnly`. Rule ids 514xx are reserved for it. It pulls over http or https and writes
  `rules.conf` from its own template (only tier, id and action come from the service). A log-only
  tier is logged at `info`, so it shows only with `LOG_LEVEL=info`.
- **`security-internet.conf` lets 4xx responses through without the CRS response-body leak
  checks** (rule 50220 removes the rules tagged `attack-disclosure` when the status is 4xx); 5xx
  and 2xx keep them, and `security-intranet.conf` scans every status. A virtual host undoes it
  with `modsecurity_rules 'SecRuleRemoveById 50220';` after the include.
- **pgbouncer runs several processes**: `pgbouncer.ini` is copied per process with
  `CURRENT_PROCESS` replaced in each copy. Each process keeps its own pools and statistics, so
  `SHOW STATS` and `SHOW POOL_STATS` answer for the process an admin connection lands on.
- **pgbouncer authentication is an HBA file `pgbouncer_init` writes, not a template.** It is
  built from `LDAP_URI`, `LDAP_PORT`, `LDAP_SCHEME`/`LDAP_TLS` (ldaps or StartTLS, off by default;
  the CA goes in `LDAPTLS_CACERT`), `LDAP_BASE_DN`, `LDAP_USER` (bind DN), `LDAP_PASSWORD`,
  `LDAP_SEARCH_FILTER` and `REJECT_USERS` (refused before any LDAP round trip, and also left out
  of the search filter so another spelling finds no entry), because envsubst would blank the
  filter's `$username`. It holds the bind password, so it is mode 600; without `LDAP_URI` (a
  host name, not a URL) or `LDAP_BASE_DN`, with a line break in any `LDAP_*` value or
  `REJECT_USERS` (it would start an HBA rule of its own), with a filter without `$username`, or over
  PgBouncer's limits (1024 bytes of options; 256 bytes of filter once `$username`, up to 63
  bytes, is substituted: each rejected user costs about 20) the container exits.

## Conventions

- Scripts live in each image's `script/`, named `<image>_*.sh` (`nginx_`, `haproxy_`,
  `pgbouncer_`, `apache_`), copied to `/opt/<image>-script` and linked into `/usr/bin` without the
  `.sh` suffix. They are `#!/bin/sh` (some `#!/bin/sh -e`) and take `--debug`.
- Tunables are environment variables with a default in the Dockerfile `ENV` block, rendered into
  the config files at boot; schedules are environment variables too.
- Cron tables live in `cron/`, are copied to `/etc/cron.d` and installed with `crontab`.
- OS packages are not version-pinned: the base image tag pins the distribution release
  (`apt-get`/`apk add` take that release's fixes). Upstream sources built here are pinned and
  checksum-verified (`*_VERSION` + `*_SHA256`).

## Workspace

This repository expects `supersim-infrastructure-code-reviewer` checked out next to it
(`../supersim-infrastructure-code-reviewer`; clone it there from the internal Git host if it's
missing). The review-gate summary and the local review both live in it.

## Review

The gates are those of `src/agents/review/review.toml`, read from master, so a branch can't weaken
its own review: `security`, `platform-image`, `platform-runtime`, `platform-config` and the
`shellcheck` rule (severity `warning`, HIGH on failure). What each gate stops:
`../supersim-infrastructure-code-reviewer/local-review/GATES.md`. The `html/` pages are reviewed
by no gate beyond `security`. The CRS rules are not in the repository: they are a pinned,
checksum-verified download (`CRS_VERSION`, `CRS_SHA256`), as the enforced `content-guard` rule
flags their attack signatures as payloads. The PR description must name every image, upstream
version, default, port, schedule, rate limit, access rule and certificate or data path changed.

Before pushing, run the local review: follow
`../supersim-infrastructure-code-reviewer/local-review/REVIEW.md`. It ends with
`local-check attest`. Push only when the developer asks.
