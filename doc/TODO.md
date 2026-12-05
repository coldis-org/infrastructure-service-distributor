# TODO

Follow-ups found along the way, outside the change that found them.

- `include.d/access-php.conf` (rule 800240) still sets the CRS 3 `tx.restricted_extensions`
  list. Since CRS 4.31 the default list (and `crs-setup.conf` 900240) carries more extensions
  (`.sh/`, `.lock/`, `.tmp/`, `.crt/`, ...), so a vhost that includes it blocks fewer
  extensions than the others. Rebase it on the 900240 list without `.php/`.
- `nginx_update_security_rules` works on `/etc/modsecurity/crs/...`, but the image installs CRS
  under `/etc/modsecurity.d/crs/`. It creates an empty file in a directory nothing includes, so
  the `REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf.default` template never becomes live.
