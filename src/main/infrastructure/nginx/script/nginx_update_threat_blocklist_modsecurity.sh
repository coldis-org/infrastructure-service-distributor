#!/bin/sh
set -eu

# Pulls the ModSecurity form of the threat blocklist: a rules file plus one
# address list per tier the rules reference, and atomically replaces
# /etc/modsecurity.d/threat-blocklist (rules.conf and threat-blocklist-<tier>.txt),
# the directory modsecurity.conf loads; it is fixed, not configurable.
# Returns 0 when the content changed (caller should reload nginx), 1 otherwise,
# like nginx_update_threat_blocklist. The image knows no tier: a tier added by
# the service shows up as one more rule and one more list.
#
# Contract with the service (THREAT_BLOCKLIST_MODSECURITY_URL, http or https,
# default path /blocklist/modsecurity; each list is <url>/<tier>):
#   - every file is printable ASCII lines (no carriage return, no NUL) and
#     starts with `# threat-blocklist etag=<64 hex>`; the lists must carry the
#     rules file's etag, so rules and lists come from one render;
#   - the rules file holds comments and only lines of the form
#       SecRule REMOTE_ADDR "@ipMatchFromFile threat-blocklist-<tier>.txt"
#         "id:<514xx>,phase:1,<deny,status:403|pass>,log,
#          msg:'threat blocklist <tier>[ (log only)]',tag:'threat-blocklist/<tier>'"
#     (one line), <tier> lower-case letters, ids and tiers unique. Anything
#     else refuses the whole update. The downloaded rules are never installed:
#     only tier, id and action are taken from them, and rules.conf is written
#     here from a fixed template, so no other directive can reach ModSecurity;
#   - a list holds one `<address>[/<prefix>]` per line, checked by
#     nginx_threat_blocklist_check --plain.
# A deny is logged at error level; a log-only (pass) match at info, so it shows
# only with LOG_LEVEL=info.
# Any failure keeps the previous rules and lists (since boot: the directory is
# not on a volume, so a restart while the service is down blocks nothing until
# the first successful pull). The candidate is parsed by
# nginx (with ModSecurity) before it goes live. The whole pull (rules and every
# list) is bounded by three times THREAT_BLOCKLIST_TIMEOUT, as it runs under
# nginx_update_all_config's lock.
#
# THREAT_BLOCKLIST_MODSECURITY_URL is logged when a pull fails: it must not
# carry credentials; the token is THREAT_BLOCKLIST_TOKEN.
# Clearing the URL clears the rules (one reload).

# Update environment variables. Both files are rendered at runtime by the
# scheduler (Consul/Vault values) and read on every run, so a value that changes
# (the service's address after a redeploy) applies without a restart.
# threat-blocklist.env is optional and holds only this updater's settings.
# Read without -eu: the files hold the whole job's values (a secret with a `$`
# must not stop this updater).
set +eu
for ENV_FILE in /local/application.env /local/threat-blocklist.env
do
  if [ -f "$ENV_FILE" ]; then
    # shellcheck source=/dev/null
    . "$ENV_FILE"
  fi
done
set -eu

# Default parameters.
DEBUG=${DEBUG:=false}
THREAT_BLOCKLIST_MODSECURITY_URL=${THREAT_BLOCKLIST_MODSECURITY_URL:=}
THREAT_BLOCKLIST_TOKEN=${THREAT_BLOCKLIST_TOKEN:=}
THREAT_BLOCKLIST_TIMEOUT=${THREAT_BLOCKLIST_TIMEOUT:=10}
THREAT_BLOCKLIST_TIMEOUT=${THREAT_BLOCKLIST_TIMEOUT%s}
case "${THREAT_BLOCKLIST_TIMEOUT}" in
	''|*[!0-9]*|0)
		echo "nginx_update_threat_blocklist_modsecurity: THREAT_BLOCKLIST_TIMEOUT is not a number of seconds; using 10."
		THREAT_BLOCKLIST_TIMEOUT=10
		;;
esac
DIR=/etc/modsecurity.d/threat-blocklist
RULES="${DIR}/rules.conf"
NAME=nginx_update_threat_blocklist_modsecurity
DEADLINE=$(( $(date +%s) + THREAT_BLOCKLIST_TIMEOUT * 3 ))

# For each argument.
while :; do
	case ${1:-} in

		# Debug argument.
		--debug)
			DEBUG=true
			;;

		# Other option.
		?*)
			printf 'WARN: Unknown option (ignored): %s\n' "$1" >&2
			;;

		# No more options.
		*)
			break

	esac
	shift
done

# Enables interruption signal handling.
trap - INT TERM

${DEBUG} && echo "Running '${NAME}'"
${DEBUG} && echo "THREAT_BLOCKLIST_MODSECURITY_URL=${THREAT_BLOCKLIST_MODSECURITY_URL}"

# Whether a file holds a SecRule line.
has_rules() {
	[ -f "$1" ] && grep -aq '^SecRule' "$1"
}
# Non-comment content of every file of a directory, file by file, for the
# change check (generation comments alone must not reload nginx).
content() {
	for FILE in "$1"/*
	do
		[ -f "${FILE}" ] || continue
		printf '== %s\n' "${FILE##*/}"
		grep -avE '^[[:space:]]*(#|$)' "${FILE}" \
			| sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true
	done
}
# Whether a file is only printable ASCII, tabs and newlines (no NUL, no CR).
printable() {
	[ "$(LC_ALL=C tr -d '\t\n\040-\176' < "$1" | wc -c)" -eq 0 ]
}
# The etag of a file's first line, or nothing.
etag_of() {
	head -n 1 "$1" | sed -n 's/^# threat-blocklist etag=\([0-9a-f]\{64\}\)\([[:space:]].*\)\{0,1\}$/\1/p'
}
# Replaces the live directory with a staged one. Between its two renames the
# live directory is missing; restore_dir repairs a run killed there.
install_dir() {
	rm -rf "${DIR}.old"
	if [ -d "${DIR}" ] && ! mv "${DIR}" "${DIR}.old"
	then
		return 1
	fi
	if ! mv "$1" "${DIR}"
	then
		if [ -d "${DIR}.old" ]
		then
			mv "${DIR}.old" "${DIR}"
		fi
		return 1
	fi
	chown -R nginx:nginx "${DIR}" 2>/dev/null || true
	return 0
}
# Installs a staged directory and keeps it only if the full nginx configuration
# still loads (a 514xx id clashing with a virtual host's inline rule fails only
# there); otherwise the previous directory comes back. A configuration already
# broken before the swap is not blamed on the rules.
install_checked() {
	CONFIG_WAS_VALID=false
	nginx -t -q >/dev/null 2>&1 && CONFIG_WAS_VALID=true
	install_dir "$1" || return 1
	if [ "${CONFIG_WAS_VALID}" = true ] && ! NGINX_ERRORS=$(nginx -t -q 2>&1)
	then
		rm -rf "${DIR}"
		if [ -d "${DIR}.old" ]
		then
			mv "${DIR}.old" "${DIR}"
		else
			mkdir -p "${DIR}"
			printf '# threat-blocklist: no rule yet.\n' > "${RULES}"
		fi
		echo "${NAME}: the nginx configuration does not load with the new rules; previous rules restored."
		printf '%s\n' "${NGINX_ERRORS}" | head -5
		return 1
	fi
	rm -rf "${DIR}.old"
	return 0
}

cd /
mkdir -p "$(dirname "${DIR}")"
# nginx loads rules.conf for every virtual host: never leave it missing. A run
# killed inside install_dir leaves only ${DIR}.old, which is brought back.
if [ ! -d "${DIR}" ] && [ -d "${DIR}.old" ]
then
	mv "${DIR}.old" "${DIR}"
	echo "${NAME}: ${DIR} was missing; restored the previous rules."
fi
if [ ! -f "${RULES}" ]
then
	mkdir -p "${DIR}"
	printf '# threat-blocklist: no rule yet.\n' > "${RULES}"
	chown -R nginx:nginx "${DIR}" 2>/dev/null || true
	echo "${NAME}: ${RULES} was missing; wrote an empty one."
fi
# Staged beside the live directory, so the swap is a rename on one filesystem.
STAGE=$(mktemp -d "${DIR}.new.XXXXXX")
DOWNLOADS=$(mktemp -d)
WGET_CONFIG=$(mktemp)
CANDIDATE_CONF=$(mktemp)
trap 'rm -rf "${STAGE}" "${DOWNLOADS}" "${WGET_CONFIG}" "${CANDIDATE_CONF}"' EXIT
# A signal exits through the EXIT trap, so the token file goes too.
trap 'exit 1' INT TERM
chmod 755 "${STAGE}"
chmod 600 "${WGET_CONFIG}"

# Not configured, or switched off: no pull, and no rule either.
if [ -z "${THREAT_BLOCKLIST_MODSECURITY_URL}" ]
then
	${DEBUG} && echo "THREAT_BLOCKLIST_MODSECURITY_URL not set; skipping pull."
	if has_rules "${RULES}"
	then
		printf '# THREAT_BLOCKLIST_MODSECURITY_URL is not set: no threat blocklist rule.\n' > "${STAGE}/rules.conf"
		if install_checked "${STAGE}"
		then
			echo "${NAME}: THREAT_BLOCKLIST_MODSECURITY_URL unset; rules cleared. Should reload."
			exit 0
		fi
	fi
	exit 1
fi

# A URL with no path gets /blocklist/modsecurity; one with a path is used as configured.
URL="${THREAT_BLOCKLIST_MODSECURITY_URL%/}"
case "${URL#*://}" in
	*/*) ;;
	*) URL="${URL}/blocklist/modsecurity" ;;
esac

# http (services reached directly on the internal network) or https; no other
# scheme wget would follow (ftp, file).
case "${URL}" in
	http://*|https://*) ;;
	*)
		echo "${NAME}: ${URL} is not http or https; keeping previous rules."
		exit 1
		;;
esac
# The token goes into a wget config file: a newline would add directives.
case "${THREAT_BLOCKLIST_TOKEN}" in
	*[!A-Za-z0-9._~+/=-]*)
		echo "${NAME}: THREAT_BLOCKLIST_TOKEN holds characters a bearer token does not use; keeping previous rules."
		exit 1
		;;
esac
if [ -n "${THREAT_BLOCKLIST_TOKEN}" ]
then
	# Through a wgetrc readable only by this user, not argv.
	printf 'header = Authorization: Bearer %s\n' "${THREAT_BLOCKLIST_TOKEN}" > "${WGET_CONFIG}"
fi

# Downloads $1 into $2 within what is left of the deadline, and refuses any
# byte outside printable ASCII lines. Redirects are not followed (they would
# carry the token).
fetch() {
	LEFT=$(( DEADLINE - $(date +%s) ))
	if [ "${LEFT}" -le 0 ]
	then
		echo "${NAME}: out of time before ${1}; keeping previous rules."
		return 1
	fi
	if ! WGETRC="${WGET_CONFIG}" timeout "${LEFT}" \
		wget -q -O "$2" --timeout="${THREAT_BLOCKLIST_TIMEOUT}" --tries=1 --max-redirect=0 "$1"
	then
		echo "${NAME}: pull of ${1} failed; keeping previous rules."
		return 1
	fi
	if ! printable "$2"
	then
		echo "${NAME}: ${1} holds bytes other than printable ASCII lines; keeping previous rules."
		return 1
	fi
}

fetch "${URL}" "${DOWNLOADS}/rules" || exit 1
ETAG=$(etag_of "${DOWNLOADS}/rules")
if [ -z "${ETAG}" ]
then
	echo "${NAME}: rules from ${URL} do not start with '# threat-blocklist etag=<hex>'; keeping previous rules."
	exit 1
fi

# Every non-comment line must be exactly one of ours; prints `tier id action`
# per rule.
if ! TIERS=$(awk '
	/^[ \t]*(#|$)/ { next }
	{
		if ($0 !~ /^SecRule REMOTE_ADDR "@ipMatchFromFile threat-blocklist-[a-z]+[.]txt" "id:514[0-9][0-9],phase:1,(deny,status:403|pass),log,msg:\047threat blocklist [a-z]+( [(]log only[)])?\047,tag:\047threat-blocklist\/[a-z]+\047"$/) {
			printf "invalid rule: %s\n", $0 > "/dev/stderr"; status = 1; next
		}
		file = $0; sub(/^SecRule REMOTE_ADDR "@ipMatchFromFile threat-blocklist-/, "", file); sub(/[.]txt".*$/, "", file)
		id = $0; sub(/^.*"id:/, "", id); sub(/,.*$/, "", id)
		action = ($0 ~ /,phase:1,pass,/) ? "pass" : "deny"
		logonly = ($0 ~ /[(]log only[)]/) ? "pass" : "deny"
		tag = $0; sub(/^.*tag:\047threat-blocklist\//, "", tag); sub(/\047"$/, "", tag)
		msg = $0; sub(/^.*msg:\047threat blocklist /, "", msg); sub(/( [(]log only[)])?\047,tag:.*$/, "", msg)
		if (file != tag || file != msg || action != logonly) { printf "inconsistent rule: %s\n", $0 > "/dev/stderr"; status = 1; next }
		if ((id in ids) || (file in tiers)) { printf "duplicate id or tier: %s\n", $0 > "/dev/stderr"; status = 1; next }
		ids[id] = 1; tiers[file] = 1; print file, id, action
	}
	END { exit status }
' "${DOWNLOADS}/rules" 2>"${DOWNLOADS}/errors")
then
	echo "${NAME}: rules from ${URL} are not the expected form; keeping previous rules."
	head -5 "${DOWNLOADS}/errors"
	exit 1
fi

# rules.conf is written here, from the template, never copied from the download.
# Lists are named by absolute path, so the lookup does not depend on the working
# directory of whichever nginx process loads them. $1 is the lists' directory.
render_rules() {
	printf '# threat-blocklist etag=%s\n' "${ETAG}"
	printf '%s\n' "${TIERS}" | while read -r TIER ID ACTION
	do
		[ -n "${TIER}" ] || continue
		if [ "${ACTION}" = pass ]
		then
			DISRUPTIVE="pass"; NOTE=" (log only)"
		else
			DISRUPTIVE="deny,status:403"; NOTE=""
		fi
		printf 'SecRule REMOTE_ADDR "@ipMatchFromFile %s/threat-blocklist-%s.txt" "id:%s,phase:1,%s,log,msg:\047threat blocklist %s%s\047,tag:\047threat-blocklist/%s\047"\n' \
			"$1" "${TIER}" "${ID}" "${DISRUPTIVE}" "${TIER}" "${NOTE}" "${TIER}"
	done
}
render_rules "${DIR}" > "${STAGE}/rules.conf"

for TIER in $(printf '%s\n' "${TIERS}" | awk 'NF { print $1 }')
do
	LIST="${STAGE}/threat-blocklist-${TIER}.txt"
	fetch "${URL}/${TIER}" "${LIST}" || exit 1
	if [ "$(etag_of "${LIST}")" != "${ETAG}" ]
	then
		echo "${NAME}: list '${TIER}' is not from the same render as the rules (etag); keeping previous rules."
		exit 1
	fi
	if ! INVALID_LINES=$(nginx_threat_blocklist_check --plain "${LIST}")
	then
		echo "${NAME}: list '${TIER}' has invalid entries; keeping previous rules."
		printf '%s\n' "${INVALID_LINES}" | head -20
		exit 1
	fi
done

# nginx with ModSecurity is the parser that matters; the candidate points at the
# staged lists, the installed copy at the live directory.
render_rules "${STAGE}" > "${DOWNLOADS}/rules.check"
printf 'load_module modules/ngx_http_modsecurity_module.so;\nevents {}\nhttp { modsecurity on; modsecurity_rules_file %s; }\n' \
	"${DOWNLOADS}/rules.check" > "${CANDIDATE_CONF}"
if ! NGINX_ERRORS=$(nginx -t -q -c "${CANDIDATE_CONF}" 2>&1)
then
	echo "${NAME}: nginx refuses the downloaded rules; keeping previous rules."
	printf '%s\n' "${NGINX_ERRORS}" | head -5
	exit 1
fi

if [ -d "${DIR}" ] && [ "$(content "${STAGE}")" = "$(content "${DIR}")" ]
then
	${DEBUG} && echo "Threat blocklist rules unchanged; not reloading."
	exit 1
fi

# A 514xx id already used by another rule (a virtual host's inline rules, for
# one) would break the full configuration; refuse it before the swap.
for ID in $(printf '%s\n' "${TIERS}" | awk 'NF { print $2 }')
do
	if grep -rqsE --exclude='*.err' "id:[\"']?${ID}([^0-9]|$)" /etc/nginx \
		|| grep -rqsE --exclude-dir='threat-blocklist*' "id:[\"']?${ID}([^0-9]|$)" /etc/modsecurity.d
	then
		echo "${NAME}: rule id ${ID} is already used in the nginx or ModSecurity configuration; keeping previous rules."
		exit 1
	fi
done

if has_rules "${RULES}" && ! has_rules "${STAGE}/rules.conf"
then
	echo "WARN: ${NAME}: the service sent no tier; every threat blocklist rule is removed."
fi
if ! install_checked "${STAGE}"
then
	echo "${NAME}: could not replace ${DIR}; keeping previous rules."
	exit 1
fi
echo "${NAME}: rules updated (tiers: $(printf '%s\n' "${TIERS}" | awk 'NF { printf "%s%s", sep, $1; sep = "," }')). Should reload."
exit 0
