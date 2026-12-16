#!/bin/sh

# Pulls the ModSecurity form of the threat blocklist: a rules file plus one
# address list per tier the rules reference, and atomically replaces
# THREAT_BLOCKLIST_MODSECURITY_DIR (rules.conf and threat-blocklist-<tier>.txt).
# Returns 0 when the content changed (caller should reload nginx), 1 otherwise,
# like nginx_update_threat_blocklist. The image knows no tier: a tier added by
# the service shows up as one more rule and one more list.
#
# Contract with the service (THREAT_BLOCKLIST_MODSECURITY_URL, default path
# /blocklist/modsecurity; each list is <url>/<tier>):
#   - every file starts with `# threat-blocklist etag=<64 hex>`; the lists must
#     carry the rules file's etag, so rules and lists come from one render;
#   - the rules file holds comments and only lines of the form
#       SecRule REMOTE_ADDR "@ipMatchFromFile threat-blocklist-<tier>.txt"
#         "id:<514xx>,phase:1,<deny,status:403|pass>,log,
#          msg:'threat blocklist <tier>[ (log only)]',tag:'threat-blocklist/<tier>'"
#     (one line), <tier> lower-case letters, ids and tiers unique. Anything
#     else (another operator, action, variable, path or a URL) refuses the
#     whole update, as the rules are WAF configuration taken from the network;
#   - a list holds one `<address>[/<prefix>]` per line, checked by
#     nginx_threat_blocklist_check --plain.
# A deny is logged at error level; a log-only (pass) match at info, so it shows
# only with LOG_LEVEL=info.
# Any failure keeps the previous rules and lists. The candidate is parsed by
# nginx (with ModSecurity) before it goes live.
#
# THREAT_BLOCKLIST_MODSECURITY_URL is logged when a pull fails: it must not
# carry credentials; the token is THREAT_BLOCKLIST_TOKEN, sent over https only.
# Clearing the URL clears the rules (one reload).

# Update environment variables.
ENV_FILE="/local/application.env"
if [ -f "$ENV_FILE" ]; then
  # Rendered at runtime by the scheduler (Consul/Vault values); nothing to follow.
  # shellcheck source=/dev/null
  . "$ENV_FILE"
fi

# Default parameters.
DEBUG=${DEBUG:=false}
THREAT_BLOCKLIST_MODSECURITY_URL=${THREAT_BLOCKLIST_MODSECURITY_URL:=}
THREAT_BLOCKLIST_MODSECURITY_DIR=${THREAT_BLOCKLIST_MODSECURITY_DIR:=/etc/modsecurity.d/threat-blocklist}
THREAT_BLOCKLIST_TOKEN=${THREAT_BLOCKLIST_TOKEN:=}
THREAT_BLOCKLIST_TIMEOUT=${THREAT_BLOCKLIST_TIMEOUT:=10}
THREAT_BLOCKLIST_TIMEOUT=${THREAT_BLOCKLIST_TIMEOUT%s}
case "${THREAT_BLOCKLIST_TIMEOUT}" in
	''|*[!0-9]*|0)
		echo "nginx_update_threat_blocklist_modsecurity: THREAT_BLOCKLIST_TIMEOUT is not a number of seconds; using 10."
		THREAT_BLOCKLIST_TIMEOUT=10
		;;
esac
DIR="${THREAT_BLOCKLIST_MODSECURITY_DIR%/}"
RULES="${DIR}/rules.conf"
NAME=nginx_update_threat_blocklist_modsecurity

# For each argument.
while :; do
	case ${1} in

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

# Using unavailable variables should fail the script.
set -o nounset

# Enables interruption signal handling.
trap - INT TERM

${DEBUG} && echo "Running '${NAME}'"
${DEBUG} && echo "THREAT_BLOCKLIST_MODSECURITY_URL=${THREAT_BLOCKLIST_MODSECURITY_URL}"
${DEBUG} && echo "THREAT_BLOCKLIST_MODSECURITY_DIR=${DIR}"

# Rule lines of a rules file.
rule_lines() {
	grep -vE '^[[:space:]]*(#|$)' "$1" 2>/dev/null | tr -d '\r'
}
# Non-comment content of every file of a directory, file by file, for the
# change check (generation comments alone must not reload nginx).
content() {
	for FILE in "$1"/*
	do
		[ -f "${FILE}" ] || continue
		printf '== %s\n' "${FILE##*/}"
		grep -vE '^[[:space:]]*(#|$)' "${FILE}" | tr -d '\r' \
			| sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
	done
}
# The etag of a file's first line, or nothing.
etag_of() {
	head -n 1 "$1" | tr -d '\r' | sed -n 's/^# threat-blocklist etag=\([0-9a-f]\{64\}\)\([[:space:]].*\)\{0,1\}$/\1/p'
}
# Replaces the live directory with a staged one.
install_dir() {
	rm -rf "${DIR}.old"
	if [ -d "${DIR}" ] && ! mv "${DIR}" "${DIR}.old"
	then
		return 1
	fi
	if ! mv "$1" "${DIR}"
	then
		[ -d "${DIR}.old" ] && mv "${DIR}.old" "${DIR}"
		return 1
	fi
	rm -rf "${DIR}.old"
	chown -R nginx:nginx "${DIR}" 2>/dev/null || true
	return 0
}

# ModSecurity looks a relative list name up in the working directory before the
# rules file's own directory; nginx runs from /, and so does the check below.
cd / || exit 1
PARENT=$(dirname "${DIR}")
mkdir -p "${PARENT}" || exit 1
# Staged beside the live directory, so the swap is a rename on one filesystem.
STAGE=$(mktemp -d "${DIR}.new.XXXXXX") || exit 1
WGET_CONFIG=$(mktemp)
CANDIDATE_CONF=$(mktemp)
trap 'rm -rf "${STAGE}" "${WGET_CONFIG}" "${CANDIDATE_CONF}"' EXIT
chmod 755 "${STAGE}"

# Not configured, or switched off: no pull, and no rule either.
if [ -z "${THREAT_BLOCKLIST_MODSECURITY_URL}" ]
then
	${DEBUG} && echo "THREAT_BLOCKLIST_MODSECURITY_URL not set; skipping pull."
	if [ -n "$(rule_lines "${RULES}")" ]
	then
		printf '# THREAT_BLOCKLIST_MODSECURITY_URL is not set: no threat blocklist rule.\n' > "${STAGE}/rules.conf"
		if install_dir "${STAGE}"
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

# The token is a credential: it is only ever sent over https.
if [ -n "${THREAT_BLOCKLIST_TOKEN}" ]
then
	case "${URL}" in
		https://*) ;;
		*)
			echo "${NAME}: THREAT_BLOCKLIST_TOKEN is set but ${URL} is not https; not sending it. Keeping previous rules."
			exit 1
			;;
	esac
	# Through a wgetrc readable only by this user, not argv.
	chmod 600 "${WGET_CONFIG}"
	printf 'header = Authorization: Bearer %s\n' "${THREAT_BLOCKLIST_TOKEN}" > "${WGET_CONFIG}"
fi

# Downloads $1 into $2; redirects are not followed (they would carry the token).
fetch() {
	WGETRC="${WGET_CONFIG}" timeout "$((THREAT_BLOCKLIST_TIMEOUT * 3))" \
		wget -q -O "$2" --timeout="${THREAT_BLOCKLIST_TIMEOUT}" --tries=1 --max-redirect=0 "$1"
}

if ! fetch "${URL}" "${STAGE}/rules.conf"
then
	echo "${NAME}: pull of ${URL} failed; keeping previous rules."
	exit 1
fi
ETAG=$(etag_of "${STAGE}/rules.conf")
if [ -z "${ETAG}" ]
then
	echo "${NAME}: rules from ${URL} do not start with '# threat-blocklist etag=<hex>'; keeping previous rules."
	exit 1
fi

# Every rule line must be exactly one of ours; prints the tiers, one per line.
TIERS=$(rule_lines "${STAGE}/rules.conf" | awk '
	{
		if ($0 !~ /^SecRule REMOTE_ADDR "@ipMatchFromFile threat-blocklist-[a-z]+[.]txt" "id:514[0-9][0-9],phase:1,(deny,status:403|pass),log,msg:\047threat blocklist [a-z]+( [(]log only[)])?\047,tag:\047threat-blocklist\/[a-z]+\047"$/) {
			printf "invalid rule: %s\n", $0 > "/dev/stderr"; status = 1; next
		}
		file = $0; sub(/^SecRule REMOTE_ADDR "@ipMatchFromFile threat-blocklist-/, "", file); sub(/[.]txt".*$/, "", file)
		id = $0; sub(/^.*"id:/, "", id); sub(/,.*$/, "", id)
		tag = $0; sub(/^.*tag:\047threat-blocklist\//, "", tag); sub(/\047"$/, "", tag)
		msg = $0; sub(/^.*msg:\047threat blocklist /, "", msg); sub(/( [(]log only[)])?\047,tag:.*$/, "", msg)
		if (file != tag || file != msg) { printf "tier names differ in: %s\n", $0 > "/dev/stderr"; status = 1; next }
		if ((id in ids) || (file in tiers)) { printf "duplicate id or tier: %s\n", $0 > "/dev/stderr"; status = 1; next }
		ids[id] = 1; tiers[file] = 1; print file
	}
	END { exit status }
' 2>"${STAGE}/.errors")
if [ $? -ne 0 ]
then
	echo "${NAME}: rules from ${URL} are not the expected form; keeping previous rules."
	head -5 "${STAGE}/.errors"
	exit 1
fi
rm -f "${STAGE}/.errors"

for TIER in ${TIERS}
do
	LIST="${STAGE}/threat-blocklist-${TIER}.txt"
	if ! fetch "${URL}/${TIER}" "${LIST}"
	then
		echo "${NAME}: pull of ${URL}/${TIER} failed; keeping previous rules."
		exit 1
	fi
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

# nginx with ModSecurity is the parser that matters.
printf 'load_module modules/ngx_http_modsecurity_module.so;\nevents {}\nhttp { modsecurity on; modsecurity_rules_file %s; }\n' \
	"${STAGE}/rules.conf" > "${CANDIDATE_CONF}"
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

if ! install_dir "${STAGE}"
then
	echo "${NAME}: could not replace ${DIR}; keeping previous rules."
	exit 1
fi
echo "${NAME}: rules updated (tiers: $(printf '%s' "${TIERS}" | tr '\n' ',')). Should reload."
exit 0
