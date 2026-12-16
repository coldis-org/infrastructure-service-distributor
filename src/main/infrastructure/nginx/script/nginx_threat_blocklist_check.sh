#!/bin/sh
set -eu

# Validates a threat blocklist file and prints the offending lines (with line
# numbers). Exits 0 when every line is valid, 1 otherwise, 64 on usage errors.
#
#   nginx_threat_blocklist_check [--plain] <file>
#
# Entries are one per line: `<IPv4 or IPv6 address>[/<prefix>] 1;` (the body of
# nginx's geo block), or with --plain just `<address>[/<prefix>]` (a
# ModSecurity @ipMatchFromFile list). Indentation, a trailing `# comment`, and
# blank and `#` comment lines are allowed. Refused as entries: blanket prefixes
# (IPv4 shorter than /8, IPv6 shorter than /16) and private, loopback,
# link-local and shared ranges, so a bad list cannot block the whole internet
# or the cluster's own networks. POSIX awk only (mawk in the image): no
# interval expressions.

PLAIN=0
if [ "${1:-}" = "--plain" ]
then
	PLAIN=1
	shift
fi
if [ $# -ne 1 ] || [ ! -r "${1}" ]
then
	echo "usage: nginx_threat_blocklist_check [--plain] <file>" >&2
	exit 64
fi

exec awk -v plain="${PLAIN}" '
	function octet(value) { return value ~ /^[0-9]+$/ && value + 0 <= 255 }
	# Structure, not only characters: hex groups of 1 to 4 digits, at most
	# one "::", 8 groups without it and fewer with it. No embedded IPv4 (a dot).
	function ipv6(value,    rest, doubles, count, parts, i, empty) {
		if (value ~ /[^0-9a-f:]/) return 0
		rest = value; doubles = gsub(/::/, "::", rest)
		if (doubles > 1 || value ~ /:::/) return 0
		if (doubles == 0 && (value ~ /^:/ || value ~ /:$/)) return 0
		count = split(value, parts, ":")
		empty = 0
		for (i = 1; i <= count; i++) {
			if (parts[i] == "") { empty++; continue }
			if (length(parts[i]) > 4) return 0
		}
		if (doubles == 0) return count == 8 && empty == 0
		# nginx refuses a trailing "::" that stands for a single group (1:2:3:4:5:6:7::).
		if (value ~ /::$/) return count - empty <= 6
		return count - empty <= 7
	}
	function bad(reason) { printf "  line %d (%s): %s\n", NR, reason, $0; status = 1 }
	function protect(name, a, b, c, d, bits) {
		protected_count++
		protected_name[protected_count] = name
		protected_start[protected_count] = ((a * 256 + b) * 256 + c) * 256 + d
		protected_end[protected_count] = protected_start[protected_count] + 2 ^ (32 - bits) - 1
	}
	BEGIN {
		status = 0
		protect("0.0.0.0/8", 0, 0, 0, 0, 8); protect("10.0.0.0/8", 10, 0, 0, 0, 8)
		protect("100.64.0.0/10", 100, 64, 0, 0, 10); protect("127.0.0.0/8", 127, 0, 0, 0, 8)
		protect("169.254.0.0/16", 169, 254, 0, 0, 16); protect("172.16.0.0/12", 172, 16, 0, 0, 12)
		protect("192.168.0.0/16", 192, 168, 0, 0, 16)
	}
	{ sub(/\r$/, "") }
	/^[ \t]*$/ || /^[ \t]*#/ { next }
	{
		if (plain && $0 !~ /^[ \t]*[0-9A-Fa-f.:\/]+[ \t]*(#.*)?$/) { bad("not \"<address>[/<prefix>]\""); next }
		if (!plain && $0 !~ /^[ \t]*[0-9A-Fa-f.:\/]+[ \t]+1;[ \t]*(#.*)?$/) { bad("not \"<address>[/<prefix>] 1;\""); next }
		entry = $1
		prefix = -1
		slash = index(entry, "/")
		if (slash > 0) {
			prefix_text = substr(entry, slash + 1)
			if (prefix_text !~ /^[0-9]+$/) { bad("prefix is not a number"); next }
			prefix = prefix_text + 0
			entry = substr(entry, 1, slash - 1)
		}
		if (entry ~ /:/) {
			if (prefix > 128) { bad("IPv6 prefix above 128"); next }
			if (prefix >= 0 && prefix < 16) { bad("IPv6 prefix shorter than /16"); next }
			lower = tolower(entry)
			if (!ipv6(lower)) { bad("not an IPv6 address"); next }
			# ::/8 holds the unspecified, loopback and IPv4-mapped/compatible
			# space, so an entry starting with 0 or :: is refused outright.
			if (lower ~ /^0/ || lower ~ /^::/ || lower ~ /^f[cd]/ || lower ~ /^fe[89ab]/) { bad("private, loopback, link-local or IPv4-mapped IPv6"); next }
			next
		}
		count = split(entry, octets, ".")
		if (count != 4 || !octet(octets[1]) || !octet(octets[2]) || !octet(octets[3]) || !octet(octets[4])) { bad("not an IPv4 address"); next }
		if (prefix > 32) { bad("IPv4 prefix above 32"); next }
		if (prefix >= 0 && prefix < 8) { bad("IPv4 prefix shorter than /8"); next }
		# The whole range of the entry, not only its first address, must stay clear
		# of the protected ranges: 172.0.0.0/8 starts outside 172.16/12 but
		# covers it.
		if (prefix < 0) prefix = 32
		size = 2 ^ (32 - prefix)
		start = ((octets[1] * 256 + octets[2]) * 256 + octets[3]) * 256 + octets[4]
		start = start - (start % size)
		finish = start + size - 1
		for (i = 1; i <= protected_count; i++) {
			if (start <= protected_end[i] && finish >= protected_start[i]) { bad("overlaps private, loopback, link-local or shared IPv4 " protected_name[i]); next }
		}
	}
	END { exit status }
' "${1}"
