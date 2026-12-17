#!/bin/sh

# Default script behavior.
#set -o pipefail

# Default parameters.
DEBUG=${DEBUG:=false}
CONF_FILE_PATH=/etc/nginx/conf.d
GENERAL_CONF_FILE_PATH=${CONF_FILE_PATH}/general.d
HTTP_CONF_FILE_PATH=${CONF_FILE_PATH}/http.d
INCLUDE_CONF_FILE_PATH=${CONF_FILE_PATH}/include.d

# For each argument.
while :; do
	case ${1} in
		
		# Debug argument.
		--debug)
			DEBUG=true
			;;
			
		# Other option.
		?*)
			printf 'nginx_update_nets: [WARN] Unknown option (ignored): %s\n' "$1" >&2
			;;

		# No more options.
		*)
			break

	esac 
	shift
done

# Using unavaialble variables should fail the script.
#set -o nounset
set +u

# Enables interruption signal handling.
trap - INT TERM

# Print arguments if on debug mode.
${DEBUG} && echo "nginx_update_nets: [DEBUG] Running"

# Diff output (full file contents) is only useful for debugging; hide it otherwise.
DIFF_OUT=/dev/null
${DEBUG} && DIFF_OUT=/dev/stdout

# Default parameters.
CONFIG_UPDATED=false

# Works in a directory of its own, so a concurrent run cannot write the same temporary files.
WORK_DIR=$(mktemp -d /tmp/nginx_update_nets.XXXXXX) || { echo "nginx_update_nets: [ERROR] Cannot create a work directory."; exit 1; }
trap 'rm -rf "${WORK_DIR}"' EXIT
trap 'rm -rf "${WORK_DIR}"; exit 1' INT TERM

# Replaces a live configuration file atomically, so nginx never reads a half-written one: the
# new content goes into a temporary copy next to it (same owner and mode, a name no include
# matches), which is then renamed over it.
replace_config_file() {
	REPLACEMENT_FILE=${1}
	CONFIG_FILE=${2}
	TEMPORARY_CONFIG_FILE=$(mktemp "$(dirname "${CONFIG_FILE}")/.$(basename "${CONFIG_FILE}").XXXXXX")
	if ! { cp -fp "${CONFIG_FILE}" "${TEMPORARY_CONFIG_FILE}" \
		&& cp -f "${REPLACEMENT_FILE}" "${TEMPORARY_CONFIG_FILE}" \
		&& mv -f "${TEMPORARY_CONFIG_FILE}" "${CONFIG_FILE}"; }
	then
		echo "nginx_update_nets: [ERROR] Cannot replace ${CONFIG_FILE}; kept as it was."
		rm -f "${TEMPORARY_CONFIG_FILE}"
	fi
}

# If the argument is a network block (CIDR) that a siteN TXT record may hold: private, from /24 to
# /32 and starting at its first address, so a mistyped record can neither break the configuration
# nor open a list to public addresses or to more than 256. A TXT record holds any text: the characters are checked first,
# on the value as it will be used.
is_network_block() {
	case "${1}" in
		''|*[!0-9./]*) return 1 ;;
		10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) ;;
		*) return 1 ;;
	esac
	printf '%s\n' "${1}" | grep -Eq '^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])/(2[4-9]|3[0-2])$' || return 1
	LAST_OCTET=${1##*.}
	[ $(( ${LAST_OCTET%/*} % (1 << (32 - ${1#*/})) )) -eq 0 ]
}

# Prepares network config.
NETWORKS_CONF_FILE=${GENERAL_CONF_FILE_PATH}/networks.conf
if [ ! -f ${NETWORKS_CONF_FILE} ]
then
    touch ${NETWORKS_CONF_FILE}
fi
OLD_NETWORKS_CONF_FILE=${WORK_DIR}/networks.conf.old
NEW_NETWORKS_CONF_FILE=${WORK_DIR}/networks.conf.new
cp -f ${NETWORKS_CONF_FILE} ${OLD_NETWORKS_CONF_FILE}
cp -f ${GENERAL_CONF_FILE_PATH}/networks.conf.default ${NEW_NETWORKS_CONF_FILE}

# Prepares reqlimitzone config.
REQLIMITZONE_CONF_FILE=${HTTP_CONF_FILE_PATH}/reqlimitzone.conf
if [ ! -f ${REQLIMITZONE_CONF_FILE} ]
then
    touch ${REQLIMITZONE_CONF_FILE}
fi
OLD_REQLIMITZONE_CONF_FILE=${WORK_DIR}/reqlimitzone.conf.old
NEW_REQLIMITZONE_CONF_FILE=${WORK_DIR}/reqlimitzone.conf.new
cp -f ${REQLIMITZONE_CONF_FILE} ${OLD_REQLIMITZONE_CONF_FILE}
cp -f ${HTTP_CONF_FILE_PATH}/reqlimitzone.conf.default ${NEW_REQLIMITZONE_CONF_FILE}

# Prepares reqlimit config.
REQLIMIT_CONF_FILE=${INCLUDE_CONF_FILE_PATH}/reqlimit.conf
if [ ! -f ${REQLIMIT_CONF_FILE} ]
then
    touch ${REQLIMIT_CONF_FILE}
fi
OLD_REQLIMIT_CONF_FILE=${WORK_DIR}/reqlimit.conf.old
NEW_REQLIMIT_CONF_FILE=${WORK_DIR}/reqlimit.conf.new
cp -f ${REQLIMIT_CONF_FILE} ${OLD_REQLIMIT_CONF_FILE}
cp -f ${INCLUDE_CONF_FILE_PATH}/reqlimit.conf.default ${NEW_REQLIMIT_CONF_FILE}

# Configures the local network.
if [ ! -z "${LOCALNET_IPS}" ]
then

	# Prepares the local network config files.
	LOCALNET_CONF_FILE="${INCLUDE_CONF_FILE_PATH}/access-localnet.conf"
	if [ ! -f ${LOCALNET_CONF_FILE} ]
	then
	    touch ${LOCALNET_CONF_FILE}
	fi
	OLD_LOCALNET_CONF_FILE=${WORK_DIR}/access-localnet.conf.old
	NEW_LOCALNET_CONF_FILE=${WORK_DIR}/access-localnet.conf.new	
	cp -f ${LOCALNET_CONF_FILE} ${OLD_LOCALNET_CONF_FILE}
	echo "" > ${NEW_LOCALNET_CONF_FILE}
	
	# For each local network IP.
	for LOCALNET_IP in $(echo ${LOCALNET_IPS} | sed "s/,/ /g")
	do

		# Adds the local network IP to the permitted list.
	    echo "allow ${LOCALNET_IP};" >> ${NEW_LOCALNET_CONF_FILE}

		# Adds the local network to exception list in reqlimit config.
		sed -i -e "s|\(# Network definitions\.\)|\1\n    ${LOCALNET_IP}\t\t\t\"localnet\"\;|" ${NEW_NETWORKS_CONF_FILE}

	done
	
	# Adds the local network to exception list in reqlimit config.
	sed -i -e "s|\(# Removes IPs from other networks\.\)|\1\n    \"localnet\"\t\t\t\"\";|" ${NEW_NETWORKS_CONF_FILE}
	sed -i -e "s|\(# Removes IPs from local network\.\)|\1\n    \"localnet\"\t\t\t\"\";|" ${NEW_NETWORKS_CONF_FILE}

fi

# For each available net.
for NET_PAIR in $(echo ${AVAILABLE_NETS} | sed "s/,/ /g")
do

	# Gets the network and its subdomain.
	NET=$(echo "${NET_PAIR}" | sed -e "s/\([^\/]*\).*/\1/")
	NET_SUBDOMAIN=$(echo "${NET_PAIR}" | sed -e "s/^[^\/]*[\/$]\(.*\)$/\1/")

	# Adds the network to the network options.
	sed -i -e "s|\(# Removes IPs from other networks\.\)|\1\n    \"${NET}\"\t\t\t\"\";|g" ${NEW_NETWORKS_CONF_FILE}

	# Adds the network reqlimit key.
    sed -i -e "s|\(# Defines request limit zones for specific networks\.\)|\1\nlimit_req_zone \$localnet_ip_key zone=one:10m rate=1r/s|" ${NEW_REQLIMITZONE_CONF_FILE} 

	# Creates a key for the network IP addresses
	if ! ( cat ${NEW_NETWORKS_CONF_FILE} | grep -q "map \$network \$remote_addr_${NET} {" )
	then
	    echo "
	# Address for ${NET} variable.
	map \$network \$remote_addr_${NET} {
		${NET}				\$binary_remote_addr;
	    default			\"\";
	}
	" >> ${NEW_NETWORKS_CONF_FILE}
	fi

	# Creates the reqlimit zone for the network.
    REQLIMIT_RATE_VAR=$(echo "${NET}_REQLIMIT" | tr '[:lower:]-' '[:upper:]_')
	eval "REQLIMIT_RATE=\${${REQLIMIT_RATE_VAR}:=}"
	if [ -z "${REQLIMIT_RATE}" ]
    then
        REQLIMIT_RATE="${DEFAULT_TRUSTED_REQLIMIT_RATIO}"
    fi
	echo "
# Defines request limit zones for ${NET} network.
limit_req_zone \$remote_addr_${NET} zone=${NET}_http_limit:${REQLIMIT_ZONE_SIZE} rate=${REQLIMIT_RATE};
" >> ${NEW_REQLIMITZONE_CONF_FILE}
	
	# Adds the request limit for the network.
	sed -i -e "s|\(# Configures request limits\.\)|\1\nlimit_req zone=${NET}_http_limit nodelay;|" ${NEW_REQLIMITZONE_CONF_FILE}

	# Creates the access files.
	NET_CONF_FILE=${INCLUDE_CONF_FILE_PATH}/access-${NET}.conf
	NET_HTTP_CONF_FILE=${INCLUDE_CONF_FILE_PATH}/access-${NET}-http.conf
	if [ ! -f ${NET_CONF_FILE} ]
	then
	    touch ${NET_CONF_FILE}
    fi
	if [ ! -f ${NET_HTTP_CONF_FILE} ]
	then
	    touch ${NET_HTTP_CONF_FILE}
    fi
    OLD_NET_CONF_FILE=${WORK_DIR}/access-${NET}.conf.old
    NEW_NET_CONF_FILE=${WORK_DIR}/access-${NET}.conf.new
    cp -f ${NET_CONF_FILE} ${OLD_NET_CONF_FILE}
    cp -f ${INCLUDE_CONF_FILE_PATH}/access-anynet.conf.default ${NEW_NET_CONF_FILE}
    OLD_NET_HTTP_CONF_FILE=${WORK_DIR}/access-${NET}-http.conf.old
    NEW_NET_HTTP_CONF_FILE=${WORK_DIR}/access-${NET}-http.conf.new
    cp -f ${NET_HTTP_CONF_FILE} ${OLD_NET_HTTP_CONF_FILE}
    
    # HTTP conf file imcludes the TCP config.
    echo "

# Includes the TCP configuration.
include ${NET_CONF_FILE};
    
" > ${NEW_NET_HTTP_CONF_FILE}
    
    # Adds header validation if variables are available.
    NET_HEADER_VAR=$(echo "${NET}_HEADER" | tr '[:lower:]-' '[:upper:]_')
	eval "NET_HEADER_PAIR=\${${NET_HEADER_VAR}}"
	NET_HEADER_NAME=$(echo "${NET_HEADER_PAIR}" | sed -e "s/\([^=]*\).*/\1/")
	NET_HEADER_VALUE=$(echo "${NET_HEADER_PAIR}" | sed -e "s/[^=]*[=$]*//")
    if [ ! -z "${NET_HEADER_NAME}" ]
    then
    	NET_HEADER_VALUE_CHECK="!="
    	if [ -z "${NET_HEADER_VALUE}" ]
    	then
    		NET_HEADER_VALUE_CHECK="="
    	fi
    	echo "
# Validates the header.
set \$${NET}_header_check \"\";
if (\$http_${NET_HEADER_NAME} ${NET_HEADER_VALUE_CHECK} \"${NET_HEADER_VALUE}\") {
	set \$${NET}_header_check \"\${network}-not-checked\";
}
if (\$${NET}_header_check = \"${NET}-not-checked\") {
	return 403;
}
" >> ${NEW_NET_HTTP_CONF_FILE}
    fi

	# For each host.
	for HOST_NUMBER in $(seq 0 199)
	do

		# Initilize svars.
		NEW_HOST_CONFIG=
		NET_IP=
		${DEBUG} && echo "nginx_update_nets: [DEBUG] Entry ${HOST_NUMBER}"

        # If the host name is valid.
        if [ ! -z "${HOST_NAME:=}" ]
        then
        
			# If the Intranet IP is valid.
			NET_IP=$( dig +short site${HOST_NUMBER}.${NET_SUBDOMAIN}.${HOST_NAME} | tail -1 )
			
			# Without an address, the entry may be a whole block, in a TXT record: one block per entry.
			if [ -z "${NET_IP}" ]
			then
				NET_IP=$( dig +short "site${HOST_NUMBER}.${NET_SUBDOMAIN}.${HOST_NAME}" TXT | sort | tail -1 | tr -d '"' )
				if [ -n "${NET_IP}" ] && ! is_network_block "${NET_IP}"
				then
					printf 'nginx_update_nets: [WARN] Ignored TXT record of entry %s (%s): %s\n' "${HOST_NUMBER}" "${NET}" "${NET_IP}"
					NET_IP=
				fi
			fi
			
		    # If the IP, or the block, is valid.
			if expr "${NET_IP}" : '^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$' >/dev/null || is_network_block "${NET_IP}"; then
			
				# Replaces them in the net file. Get the next line after entry from file.
				NEW_HOST_CONFIG="allow ${NET_IP};"
				${DEBUG} && echo "nginx_update_nets: [DEBUG] NEW_HOST_CONFIG=${NEW_HOST_CONFIG}"
				sed -i "/# Entry ${HOST_NUMBER}\.$/!b;n;c ${NEW_HOST_CONFIG}" ${NEW_NET_CONF_FILE}
				
				# Adds the ip to the network list.
				if ! ( cat ${NEW_NETWORKS_CONF_FILE} | grep -q "${NET_IP}" )
				then
					sed -i -e "s|\(# Network definitions\.\)|\1\n    ${NET_IP}\t\t\t\"${NET}\"\;|" ${NEW_NETWORKS_CONF_FILE}
				fi
				
			# If the Intranet IP is not valid.
			else
				${DEBUG} && echo "nginx_update_nets: [DEBUG] Invalid net IP: ${NET_IP}"
			fi
		
		fi
	
	done
	
	# Reloads the configuration if the file has been updated.
	if  ( ! diff "${OLD_NET_CONF_FILE}" "${NEW_NET_CONF_FILE}" >${DIFF_OUT} 2>&1 ) || \
        ( ! diff "${OLD_NET_HTTP_CONF_FILE}" "${NEW_NET_HTTP_CONF_FILE}" >${DIFF_OUT} 2>&1 )
    then
        CONFIG_UPDATED=true
    fi
    if ${CONFIG_UPDATED}
	then
		replace_config_file ${NEW_NET_CONF_FILE} ${NET_CONF_FILE}
		replace_config_file ${NEW_NET_HTTP_CONF_FILE} ${NET_HTTP_CONF_FILE}
	fi
	rm -f ${OLD_NET_CONF_FILE} ${NEW_NET_CONF_FILE} \
        ${OLD_NET_HTTP_CONF_FILE} ${NEW_NET_HTTP_CONF_FILE}


done

# Reloads the configuration if the file has been updated.
if  ( ! diff "${OLD_REQLIMITZONE_CONF_FILE}" "${NEW_REQLIMITZONE_CONF_FILE}" >${DIFF_OUT} 2>&1 ) || \
	( ! diff "${OLD_LOCALNET_CONF_FILE}" "${NEW_LOCALNET_CONF_FILE}" >${DIFF_OUT} 2>&1 ) || \
	( ! diff "${OLD_NETWORKS_CONF_FILE}" "${NEW_NETWORKS_CONF_FILE}" >${DIFF_OUT} 2>&1 ) || \
	( ! diff "${OLD_REQLIMIT_CONF_FILE}" "${NEW_REQLIMIT_CONF_FILE}" >${DIFF_OUT} 2>&1 )
then
    CONFIG_UPDATED=true
fi
${DEBUG} && echo "nginx_update_nets: [DEBUG] CONFIG_UPDATED=${CONFIG_UPDATED}"
if ${CONFIG_UPDATED}
then
	if [ -n "${LOCALNET_CONF_FILE}" ]
	then
		replace_config_file ${NEW_LOCALNET_CONF_FILE} ${LOCALNET_CONF_FILE}
	fi
	replace_config_file ${NEW_REQLIMITZONE_CONF_FILE} ${REQLIMITZONE_CONF_FILE}
	replace_config_file ${NEW_REQLIMIT_CONF_FILE} ${REQLIMIT_CONF_FILE}
	replace_config_file ${NEW_NETWORKS_CONF_FILE} ${NETWORKS_CONF_FILE}
fi

# Returns if the configuration was updated.
if ${CONFIG_UPDATED}
then
	echo "nginx_update_nets: [INFO] Changes detected in network files. Should reload configuration."
	return 0
else 
	echo "nginx_update_nets: [INFO] No changes detected in network files. Should not reload configuration."
	return 1
fi

