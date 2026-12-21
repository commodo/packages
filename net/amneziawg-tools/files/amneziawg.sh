#!/bin/sh
# Copyright 2016-2017 Dan Luedtke <mail@danrl.com>
# Copyright (C) 2026 Karen Khachatryan <karen0734@gmail.com>
# Licensed to the public under the Apache License 2.0.
# shellcheck disable=SC2317

AWG=/usr/bin/awg
if [ ! -x $AWG ]; then
	logger -t "amneziawg" "error: missing amneziawg-tools (${AWG})"
	exit 0
fi

# AmneziaWG options, as <awg config key>:<uci option without its awg_ prefix>
AWG_INT="Jc:jc Jmin:jmin Jmax:jmax S1:s1 S2:s2 S3:s3 S4:s4"
AWG_STR="H1:h1 H2:h2 H3:h3 H4:h4 I1:i1 I2:i2 I3:i3 I4:i4 I5:i5
	HeaderProtectionKey:header_protection_key
	ContentPaddingAddition:content_padding_addition
	RekeyAfterTime:rekey_after_time RekeyTimeout:rekey_timeout
	RejectAfterTime:reject_after_time KeepaliveTimeout:keepalive_timeout
	MaxHandshakeAttempts:max_handshake_attempts"
AWG_BOOL="RandomTrailers:random_trailers DisableCookies:disable_cookies"

[ -n "$INCLUDE_ONLY" ] || {
	. /lib/functions.sh
	. ../netifd-proto.sh
	init_proto "$@"
}

proto_amneziawg_init_config() {
	renew_handler=1
	peer_detect=1

	proto_config_add_string "private_key"
	proto_config_add_int "listen_port"
	proto_config_add_int "mtu"
	proto_config_add_string "fwmark"
	proto_config_add_string "addresses"

	# AmneziaWG specific parameters
	local o
	for o in $AWG_INT; do proto_config_add_int "awg_${o#*:}"; done
	for o in $AWG_STR; do proto_config_add_string "awg_${o#*:}"; done
	for o in $AWG_BOOL; do proto_config_add_boolean "awg_${o#*:}"; done

	available=1
	no_proto_task=1
}

awg_fail() {
	logger -t "amneziawg" "error: ${config}: $*"
	proto_setup_failed "${config}"
	exit 1
}

# awg refuses the whole config for one bad value, so a peer value it would
# refuse is logged and costs its own line (a bad public_key: its peer), not
# the tunnel
awg_warn() {
	logger -t "amneziawg" "${config}, peer ${section}: omitting $*"
}

awg_is_key() {
	case "$1" in *[!A-Za-z0-9+/=]*|*=?*) return 1 ;; esac
	[ "${#1}" -eq 44 ] && [ "${1%=}" != "$1" ]
}

awg_is_port() {
	case "$1" in ''|*[!0-9]*) return 1 ;; esac
	[ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# an address literal goes to awg as it is, a name has to resolve
awg_resolves() {
	case "$1" in
		*:*) ;;
		*[!0-9.]*) nslookup "$1" 2>/dev/null | grep -q '^Name:' ;;
	esac
}

ensure_key_is_generated() {
	local private_key
	private_key="$(uci get network."$1".private_key)"

	if [ "$private_key" = "generate" ] || [ -z "$private_key" ]; then
		private_key="$("${AWG}" genkey)"
		uci -q set network."$1".private_key="$private_key" && \
			uci -q commit network
	fi
}

proto_amneziawg_setup() {
	local config="$1"

	local private_key listen_port mtu fwmark addresses ip6prefix nohostroute tunlink metric

	local o v awg_jmin awg_jmax awg_header_protection_key

	ensure_key_is_generated "${config}"

	config_load network
	config_get private_key "${config}" "private_key"
	config_get listen_port "${config}" "listen_port"
	config_get addresses "${config}" "addresses"
	config_get mtu "${config}" "mtu"
	config_get fwmark "${config}" "fwmark"
	config_get ip6prefix "${config}" "ip6prefix"
	config_get nohostroute "${config}" "nohostroute"
	config_get tunlink "${config}" "tunlink"
	config_get metric "${config}" "metric"

	config_get awg_jmin "${config}" "awg_jmin"
	config_get awg_jmax "${config}" "awg_jmax"
	config_get awg_header_protection_key "${config}" "awg_header_protection_key"

	[ "${awg_jmin:-0}" -le "${awg_jmax:-65535}" ] || \
		awg_fail "awg_jmin (${awg_jmin}) must not be greater than awg_jmax (${awg_jmax})"

	[ -n "${awg_header_protection_key}" ] && for o in s1 s2 s3 s4; do
		config_get v "${config}" "awg_$o"
		[ "${v:-0}" -ge 12 ] || awg_fail "awg_$o must be at least 12 when awg_header_protection_key is set"
	done

	# Add the link only if it didn't already exist
	ip -br link show "${config}" >/dev/null 2>&1 || ip link add dev "${config}" type amneziawg

	[ -n "${mtu}" ] && ip link set mtu "${mtu}" dev "${config}"

	proto_init_update "${config}" 1

	# Build AmneziaWG configuration entirely in memory
	local nl=$'\n'
	local awg_config="[Interface]${nl}"
	awg_config="${awg_config}PrivateKey=${private_key}${nl}"
	[ -n "${listen_port}" ]	&& awg_config="${awg_config}ListenPort=${listen_port}${nl}"
	[ -n "${fwmark}" ]		&& awg_config="${awg_config}FwMark=${fwmark}${nl}"

	# AmneziaWG specific parameters
	for o in $AWG_INT $AWG_STR; do
		config_get v "${config}" "awg_${o#*:}"
		[ -n "${v}" ] && awg_config="${awg_config}${o%%:*}=${v}${nl}"
	done
	for o in $AWG_BOOL; do
		config_get_bool v "${config}" "awg_${o#*:}" ""
		[ -n "${v}" ] && awg_config="${awg_config}${o%%:*}=${v}${nl}"
	done

	# Collect peer configs into awg_config as well
	local peer_config
	peer_config=""
	proto_amneziawg_setup_peer_collect() {
		local section="$1"
		local peer_block

		config_get_bool route_allowed_ips "$section" "route_allowed_ips" 0
		config_get_bool disabled "$section" "disabled" 0
		[ "$disabled" = 1 ] && return;
		config_get peer_key "$section" "public_key"
		config_get peer_eph "$section" "endpoint_host"
		config_get peer_port "$section" "endpoint_port" "51820"
		config_get peer_a_ips "$section" "allowed_ips"
		config_get peer_p_ka "$section" "persistent_keepalive"
		config_get peer_psk "$section" "preshared_key"
		config_get_bool peer_as "$section" "advanced_security" ""


		awg_is_key "${peer_key}" || { awg_warn "the peer: public_key is not a key"; return; }
		peer_block="${nl}[Peer]${nl}PublicKey=${peer_key}${nl}"

		if [ -n "${peer_psk}" ]; then
			awg_is_key "${peer_psk}" && peer_block="${peer_block}PresharedKey=${peer_psk}${nl}" || \
				awg_warn "PresharedKey: the value is not a key"
		fi

		if [ -n "${peer_eph}" ]; then
			if ! awg_is_port "${peer_port}"; then
				awg_warn "Endpoint: the port ${peer_port} of ${peer_eph} is not 1-65535"
			elif ! awg_resolves "${peer_eph}"; then
				awg_warn "Endpoint: the host ${peer_eph} does not resolve"
			else
				case "${peer_eph}" in \[*) ;; *:*) peer_eph="[${peer_eph}]" ;; esac
				peer_block="${peer_block}Endpoint=${peer_eph}:${peer_port}${nl}"
			fi
		fi

		[ -n "${peer_a_ips}" ] && peer_block="${peer_block}AllowedIPs=${peer_a_ips// /, }${nl}"

		[ -n "${peer_as}" ] && peer_block="${peer_block}AdvancedSecurity=${peer_as}${nl}"

		# awg takes seconds or a lo-hi range, and 0 for off
		case "${peer_p_ka}" in
			'') ;;
			off) peer_block="${peer_block}PersistentKeepalive=0${nl}" ;;
			*[!0-9-]*|-*|*-|*-*-*) awg_warn "PersistentKeepalive: ${peer_p_ka} is neither seconds, a range nor off" ;;
			*) peer_block="${peer_block}PersistentKeepalive=${peer_p_ka}${nl}" ;;
		esac

		peer_config="${peer_config}${peer_block}"
		if [ $route_allowed_ips -ne 0 ]; then
			for allowed_ip in $peer_a_ips; do
				case "${allowed_ip}" in
					*:*/*) proto_add_ipv6_route "${allowed_ip%%/*}" "${allowed_ip##*/}" "" "${metric}" ;;
					*.*/*) proto_add_ipv4_route "${allowed_ip%%/*}" "${allowed_ip##*/}" "" "" "${metric}" ;;
					*:*) proto_add_ipv6_route "${allowed_ip%%/*}" "128" "" "${metric}" ;;
					*.*) proto_add_ipv4_route "${allowed_ip%%/*}" "32" "" "" "${metric}" ;;
				esac
			done
		fi

	}

	config_foreach proto_amneziawg_setup_peer_collect "amneziawg_${config}"

	# Combine interface + peer config into one variable
	awg_config="${awg_config}${peer_config}"

	# Apply configuration directly using awg syncconf via stdin
	printf '%s' "$awg_config" | ${AWG} syncconf "${config}" /dev/stdin || {
		sleep 5
		awg_fail "could not sync the AmneziaWG configuration"
	}

	# Assign addresses
	for address in ${addresses}; do
		case "${address}" in
			*:*/*) proto_add_ipv6_address "${address%%/*}" "${address##*/}" ;;
			*.*/*) proto_add_ipv4_address "${address%%/*}" "${address##*/}" ;;
			*:*)   proto_add_ipv6_address "${address%%/*}" "128" ;;
			*.*)   proto_add_ipv4_address "${address%%/*}" "32" ;;
		esac
	done

	for prefix in ${ip6prefix}; do
		proto_add_ipv6_prefix "$prefix"
	done

	# Endpoint dependency tracking
	if [ "${nohostroute}" != "1" ]; then
		awg show "${config}" endpoints | \
		sed -E 's/\[?([0-9.:a-f]+)\]?:([0-9]+)/\1 \2/' | \
		while IFS=$'\t ' read -r key address port; do
			[ -n "${port}" ] || continue
			proto_add_host_dependency "${config}" "${address}" "${tunlink}"
		done
	fi

	proto_send_update "${config}"
}

proto_amneziawg_renew() {
	local interface="$1"
	proto_amneziawg_setup "$interface"
}

proto_amneziawg_teardown() {
	local config="$1"
	ip link del dev "${config}" >/dev/null 2>&1
}

[ -n "$INCLUDE_ONLY" ] || {
	add_protocol amneziawg
}
