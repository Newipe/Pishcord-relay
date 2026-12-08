#!/usr/bin/env bash
# Pishcord-relay management console.
#
# Installed as /usr/local/lib/pishcord-relay/manager.sh and started by the
# pishcord-relay binary, the command users run. /usr/local/bin/pishcord-relay-manager
# remains as a compatibility alias for the previous name. It is a front-end for
# the components that already exist: the systemd units, the pishcord-relayd daemon
# and its -policy-apply/-policy-check commands, certbot, and verify.sh (installed
# at /usr/local/lib/pishcord-relay/verify.sh).
#
# It never re-implements networking logic and never edits Squid or coturn
# configuration itself: policy changes go through the binary, which validates
# the whole Squid configuration before anything is reloaded.
set -Eeuo pipefail

MANAGER_VERSION="1.0.0"

# --- Paths (overridable for testing) ---------------------------------------
ETC_DIR="${PISHCORD_RELAY_ETC_DIR:-/etc/pishcord-relay}"
TLS_DIR="${ETC_DIR}/tls"
CONFIG_FILE="${ETC_DIR}/config.env"
INFO_FILE="${ETC_DIR}/install-info"
DOMAINS_FILE="${ETC_DIR}/allowed-domains.txt"
POLICY_FILE="${ETC_DIR}/destination-policy.conf"
ALLOW_FILE="${ETC_DIR}/squid-allow.conf"
SQUID_CONF="${ETC_DIR}/squid.conf"
TURNSERVER_CONF="${ETC_DIR}/turnserver.conf"
LOG_DIR="/var/log/pishcord-relay"
LIB_DIR="${PISHCORD_RELAY_LIB_DIR:-/usr/local/lib/pishcord-relay}"
BIN="${PISHCORD_RELAY_BIN:-/usr/local/bin/pishcord-relayd}"
CONSOLE_BIN="${PISHCORD_RELAY_CONSOLE_BIN:-/usr/local/bin/pishcord-relay}"
# The name shown in help and errors. The binary is called pishcord-relay; the
# previous pishcord-relay-manager name stays valid as an alias.
PROGRAM="${PISHCORD_RELAY_PROGRAM:-pishcord-relay}"
HOOK="/usr/local/bin/pishcord-relay-tls-deploy"
CERTBOT="/opt/pishcord-relay-certbot/bin/certbot"
CERT_NAME="pishcord-relay"

API_UNIT="pishcord-relay-api.service"
SQUID_UNIT="pishcord-relay-squid.service"
COTURN_UNIT="pishcord-relay-coturn.service"
RENEW_TIMER="pishcord-relay-certbot-renew.timer"
RENEW_SERVICE="pishcord-relay-certbot-renew.service"
LE_LIVE_DIR="/etc/letsencrypt/live/${CERT_NAME}"
UNITS=("${API_UNIT}" "${SQUID_UNIT}" "${COTURN_UNIT}")
REPO_SLUG="Newipe/Pishcord-relay"
TC_SCRIPT="${PISHCORD_RELAY_TC:-${LIB_DIR}/pishcord-relay-tc}"
SQUID_BIN="${PISHCORD_RELAY_SQUID_BIN:-/usr/sbin/squid}"
LIMITS_PENDING="${ETC_DIR}/pending"
LIMITS_BACKUP_ROOT="${PISHCORD_RELAY_BACKUP_DIR:-/var/backups/pishcord-relay}"
readonly LIMIT_KEYS=(PROXY_UPLOAD_LIMIT_MBIT PROXY_DOWNLOAD_LIMIT_MBIT TURN_UPLOAD_LIMIT_MBIT TURN_DOWNLOAD_LIMIT_MBIT PER_IP_RATE_PER_MINUTE PER_IP_BURST GLOBAL_RATE_PER_MINUTE GLOBAL_BURST TC_MAX_CLIENTS TC_REFRESH_SECONDS)
LAST_POLICY_BACKUP=""

# --- Output -----------------------------------------------------------------
# One visual language for every screen: the same indent (two columns), the
# same glyphs, one accent colour for structure and green/yellow/red only for
# state. Colour is dropped when output is not a terminal or NO_COLOR is set,
# and the box glyphs fall back to ASCII outside a UTF-8 locale, so a piped run
# and a minimal console stay readable.
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
	C_RESET=$'\033[0m' C_BOLD=$'\033[1m' C_DIM=$'\033[2m'
	C_CYAN=$'\033[36m' C_GREEN=$'\033[32m' C_RED=$'\033[31m' C_YELLOW=$'\033[33m'
else
	C_RESET="" C_BOLD="" C_DIM="" C_CYAN="" C_GREEN="" C_RED="" C_YELLOW=""
fi
C_ACC="${C_CYAN}"

# A menu hides the cursor while it redraws. If the console is interrupted (Ctrl+C
# in a submenu, a closed SSH session) the shell exits without drawing it again,
# so restore it on the way out rather than leaving the terminal without one.
if [[ -t 1 ]]; then
	trap 'printf "\033[?25h"' EXIT
fi

UI_UTF8=0
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
*UTF-8* | *utf8* | *UTF8*) UI_UTF8=1 ;;
esac
if ((UI_UTF8)); then
	G_OK="✓" G_BAD="✗" G_WARN="!" G_DOT="●" G_RING="○" G_PTR="›"
	G_H="─" G_V="│" G_TL="╭" G_TR="╮" G_BL="╰" G_BR="╯" G_ML="├" G_MR="┤"
else
	G_OK="[ok]" G_BAD="[x]" G_WARN="!" G_DOT="*" G_RING="o" G_PTR=">"
	G_H="-" G_V="|" G_TL="+" G_TR="+" G_BL="+" G_BR="+" G_ML="+" G_MR="+"
fi

say() { printf '%s\n' "$*"; }
info() { printf '  %s\n' "$*"; }
dim() { printf '  %s%s%s\n' "${C_DIM}" "$*" "${C_RESET}"; }
ok() { printf '  %s%s%s %s\n' "${C_GREEN}" "${G_OK}" "${C_RESET}" "$*"; }
warn() { printf '  %s%s%s %s\n' "${C_YELLOW}" "${G_WARN}" "${C_RESET}" "$*" >&2; }
bad() { printf '  %s%s%s %s\n' "${C_RED}" "${G_BAD}" "${C_RESET}" "$*" >&2; }
die() {
	printf '\n  %s%s %s%s\n\n' "${C_RED}" "${G_BAD}" "$*" "${C_RESET}" >&2
	exit 1
}

# --- Layout primitives ------------------------------------------------------
# Widths are measured, never hand-counted, so a renamed label or a narrower
# terminal can never push a border out of line.
ui_columns() {
	local cols="${COLUMNS:-}"
	[[ "${cols}" =~ ^[0-9]+$ ]] || cols="$(tput cols 2>/dev/null || echo 80)"
	[[ "${cols}" =~ ^[0-9]+$ ]] || cols=80
	printf '%s' "${cols}"
}

# ui_width is the inner width of a panel: the terminal minus the two-column
# indent and the two border columns, capped so lines stay readable on a wide
# screen and floored so they stay usable on a narrow one.
ui_width() {
	local w=$(( $(ui_columns) - 6 ))
	((w > 74)) && w=74
	((w < 46)) && w=46
	printf '%s' "${w}"
}

strip_ansi() { printf '%s' "${1-}" | sed $'s/\033\\[[0-9;]*m//g'; }
vis_len() {
	local plain
	plain="$(strip_ansi "${1-}")"
	printf '%s' "${#plain}"
}

rule_line() {
	local n="${1:-$(ui_width)}" out=""
	while ((n-- > 0)); do out+="${G_H}"; done
	printf '%s' "${out}"
}

hr() { printf '  %s%s%s\n' "${C_DIM}" "$(rule_line $(( $(ui_width) + 2 )))" "${C_RESET}"; }

heading() {
	local title="$*"
	printf '\n  %sPishcord-relay%s %s%s%s%s%s\n' \
		"${C_DIM}" "${C_RESET}" "${C_DIM}${G_PTR} ${C_RESET}" \
		"${C_BOLD}${C_ACC}" "${title}" "${C_RESET}" ""
	hr
}

# panel_open starts a titled box; panel_text/panel_kv fill it and panel_close
# ends it. Text may contain colour; padding is measured on the visible width.
panel_open() {
	local title="${1:-}" w pad
	w="$(ui_width)"
	if [[ -n "${title}" ]]; then
		pad=$((w - ${#title} - 1))
		((pad < 0)) && pad=0
		printf '  %s%s%s %s%s%s %s%s%s%s%s\n' \
			"${C_DIM}" "${G_TL}" "${G_H}" "${C_RESET}" \
			"${C_BOLD}${C_ACC}" "${title}" "${C_RESET}" \
			"${C_DIM}" "$(rule_line "${pad}")" "${G_TR}" "${C_RESET}"
	else
		printf '  %s%s%s%s%s\n' "${C_DIM}" "${G_TL}" "$(rule_line $((w + 2)))" "${G_TR}" "${C_RESET}"
	fi
}
panel_rule() { printf '  %s%s%s%s%s\n' "${C_DIM}" "${G_ML}" "$(rule_line $(( $(ui_width) + 2 )))" "${G_MR}" "${C_RESET}"; }
panel_close() { printf '  %s%s%s%s%s\n' "${C_DIM}" "${G_BL}" "$(rule_line $(( $(ui_width) + 2 )))" "${G_BR}" "${C_RESET}"; }
# panel_row prints one framed row, padded to the panel's inner width. The
# padding is measured on the visible width, so a row containing colour still
# lines up with the border.
panel_row() {
	local text="${1-}" pad
	pad=$(( $(ui_width) - $(vis_len "${text}") ))
	((pad < 0)) && pad=0
	printf '  %s%s%s %s%*s %s%s%s\n' \
		"${C_DIM}" "${G_V}" "${C_RESET}" "${text}" "${pad}" "" "${C_DIM}" "${G_V}" "${C_RESET}"
}

# clip_ansi TEXT LIMIT cuts TEXT to at most LIMIT visible columns, keeping
# colour sequences whole and marking the cut with an ellipsis. Something that
# already fits comes back unchanged. It is the last resort: rows are wrapped
# rather than cut wherever there is room to wrap them.
clip_ansi() {
	local text="${1-}" limit="${2:-0}" out="" vis=0 seq
	((limit > 0)) || {
		printf '%s' "${text}"
		return 0
	}
	(($(vis_len "${text}") > limit)) || {
		printf '%s' "${text}"
		return 0
	}
	while [[ -n "${text}" ]]; do
		if [[ "${text}" =~ ^$'\033'\[[0-9\;]*m ]]; then
			seq="${BASH_REMATCH[0]}"
			out+="${seq}"
			text="${text:${#seq}}"
			continue
		fi
		if ((vis >= limit - 1)); then
			out+="…"
			break
		fi
		out+="${text:0:1}"
		text="${text:1}"
		vis=$((vis + 1))
	done
	printf '%s' "${out}"
}

# panel_paragraph writes TEXT across as many rows as it needs, breaking between
# words so no row can ever be wider than the panel. PREFIX (a padded key) is
# written before the first row only, and OFFSET is its width, so continuation
# rows line up under the value instead of under the key.
panel_paragraph() {
	local text="${1-}" prefix="${2-}" offset="${3:-0}" w limit line="" word
	local -a words=()
	w="$(ui_width)"
	limit=$((w - offset))
	if ((limit < 16)); then
		# the key column leaves no usable room beside it: put the key on its
		# own row and give the value the full width under it
		[[ -n "${prefix}" ]] && panel_row "${prefix}"
		prefix=""
		offset=0
		limit=${w}
	fi
	read -r -a words <<<"${text}" || true
	if ((${#words[@]} == 0)); then
		panel_row "${prefix}"
		return 0
	fi
	for word in "${words[@]}"; do
		if [[ -z "${line}" ]]; then
			line="$(clip_ansi "${word}" "${limit}")"
		elif (($(vis_len "${line}") + 1 + $(vis_len "${word}") <= limit)); then
			line="${line} ${word}"
		else
			# the key column already occupies offset columns on the first row
			if [[ -n "${prefix}" ]]; then
				panel_row "${prefix}${line}"
				prefix=""
			else
				panel_row "$(printf '%*s%s' "${offset}" "" "${line}")"
			fi
			line="$(clip_ansi "${word}" "${limit}")"
		fi
	done
	if [[ -n "${prefix}" ]]; then
		panel_row "${prefix}${line}"
	else
		panel_row "$(printf '%*s%s' "${offset}" "" "${line}")"
	fi
}

panel_text() {
	local text="${1-}"
	if (($(vis_len "${text}") <= $(ui_width))); then
		panel_row "${text}"
	else
		panel_paragraph "${text}" "" 0
	fi
}

panel_kv() { # panel_kv KEY VALUE [KEY WIDTH]
	local key="$1" value="${2-}" kw="${3:-20}" pad keycol
	# a narrow terminal cannot afford a wide key column: shrink it before the
	# value runs out of room, then make sure the key itself still fits
	((kw > $(ui_width) - 24)) && kw=$(( $(ui_width) - 24 ))
	((kw < ${#key})) && kw=${#key}
	pad=$((kw - ${#key}))
	((pad < 0)) && pad=0
	keycol=$(( ${#key} + pad + 2 ))
	if (($(vis_len "${value}") + keycol <= $(ui_width))); then
		panel_row "$(printf '%s%*s  %s' "${key}" "${pad}" "" "${value}")"
	else
		panel_paragraph "${value}" "$(printf '%s%*s  ' "${key}" "${pad}" "")" "${keycol}"
	fi
}

# badge maps a unit state to a short, coloured word.
badge() {
	case "$1" in
	active) printf '%s%s running%s' "${C_GREEN}" "${G_DOT}" "${C_RESET}" ;;
	failed) printf '%s%s failed%s' "${C_RED}" "${G_DOT}" "${C_RESET}" ;;
	inactive) printf '%s%s stopped%s' "${C_YELLOW}" "${G_RING}" "${C_RESET}" ;;
	*) printf '%s%s not installed%s' "${C_DIM}" "${G_RING}" "${C_RESET}" ;;
	esac
}

# format_duration turns a number of seconds into 3d 4h, 4h 12m or 12m.
format_duration() {
	local s="${1:-0}"
	[[ "${s}" =~ ^[0-9]+$ ]] || { printf '%s' "-"; return; }
	if ((s >= 86400)); then
		printf '%s' "$((s / 86400))d $(((s % 86400) / 3600))h"
	elif ((s >= 3600)); then
		printf '%s' "$((s / 3600))h $(((s % 3600) / 60))m"
	elif ((s >= 60)); then
		printf '%s' "$((s / 60))m"
	else
		printf '%s' "${s}s"
	fi
}

# unit_uptime prints how long a unit has been continuously active.
unit_uptime() {
	local since now
	since="$(systemctl show -p ActiveEnterTimestampMonotonic --value "$1" 2>/dev/null || true)"
	[[ "${since}" =~ ^[0-9]+$ ]] || return 1
	now="$(cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1)"
	[[ "${now}" =~ ^[0-9]+$ ]] || return 1
	format_duration $(( (now - since / 1000000) ))
}

# menu_select renders an arrow-key menu; every entry may carry a description
# after a '|'. Digits, j/k and Enter work too, q goes back, and without a
# terminal the same list is shown with a numbered prompt on stdin.
MENU_SEL=-1
menu_select() {
	local title="$1"
	shift
	local -a items=("$@")
	local n=${#items[@]} sel=0 i key k2 label desc
	((n > 0)) || return 1

	if [[ ! -t 0 || ! -t 1 ]]; then
		panel_open "${title}"
		for ((i = 0; i < n; i++)); do
			label="${items[i]%%|*}"
			panel_text "$(printf '%2d. %s' $((i + 1)) "${label}")"
		done
		panel_close
		printf '  Select an option: '
		read -r key || return 1
		[[ "${key}" == "q" || "${key}" == "Q" ]] && return 1
		[[ "${key}" =~ ^[0-9]+$ ]] && ((key >= 1 && key <= n)) || {
			warn "invalid selection"
			return 1
		}
		MENU_SEL=$((key - 1))
		return 0
	fi

# The block is redrawn in place: the title and its blank line stay put, then n
# item rows and one hint row. Every row starts by clearing from column 0, so a
# shorter label never leaves the tail of a longer one behind, and the label and
# description are fitted to the terminal so no row can wrap: a wrapped row
# would make the redraw skip a line and write over the screen above it.
	printf '  %s%s%s\n\n' "${C_BOLD}${C_ACC}" "${title}" "${C_RESET}"
	printf '\e[?25l'
	# the label column is measured from this menu's own entries, so every menu
	# lines its descriptions up and no label is cut short to fit a fixed width
	local cols lw dw hint label_len
	cols="$(ui_columns)"
	lw=0
	for ((i = 0; i < n; i++)); do
		label_len=$(vis_len "${items[i]%%|*}")
		# two columns of padding so the longest label still reads as a column
		((label_len + 2 > lw)) && lw=$((label_len + 2))
	done
	((lw > 26)) && lw=26
	((lw < 10)) && lw=10
	((lw > cols - 16)) && lw=$((cols - 16))
	dw=$((cols - lw - 6))
	((dw < 12)) && dw=12
	if ((cols >= 58)); then
		hint='arrows move | Enter select | number jumps | q back'
	elif ((cols >= 40)); then
		hint='arrows move | Enter select | q back'
	else
		hint='Enter select | q back'
	fi
	while :; do
		for ((i = 0; i < n; i++)); do
			label="$(clip_ansi "${items[i]%%|*}" "${lw}")"
			desc=""
			[[ "${items[i]}" == *'|'* ]] && desc="$(clip_ansi "${items[i]#*|}" "${dw}")"
			if ((i == sel)); then
				printf '\r\033[K  %s%s%s %s%-*s%s %s%s%s\n' "${C_ACC}${C_BOLD}" "${G_PTR}" "${C_RESET}" \
					"${C_BOLD}" "${lw}" "${label}" "${C_RESET}" "${C_DIM}" "${desc}" "${C_RESET}"
			else
				printf '\r\033[K    %-*s %s%s%s\n' "${lw}" "${label}" "${C_DIM}" "${desc}" "${C_RESET}"
			fi
		done
		printf '\r\033[K  %s%s%s' "${C_DIM}" "${hint}" "${C_RESET}"
		IFS= read -rsn1 key || { MENU_SEL=-1; break; }
		case "${key}" in
		$'\033')
			k2=""
			IFS= read -rsn2 -t 0.05 k2 || true
			case "${k2}" in
			'[A') sel=$(((sel + n - 1) % n)) ;;
			'[B') sel=$(((sel + 1) % n)) ;;
			'') MENU_SEL=-1; break ;;
			esac
			;;
		k | K) sel=$(((sel + n - 1) % n)) ;;
		j | J) sel=$(((sel + 1) % n)) ;;
		'') MENU_SEL="${sel}"; break ;;
		[1-9])
			i=$((key - 1))
			if ((i < n)); then MENU_SEL="${i}"; break; fi
			;;
		q | Q) MENU_SEL=-1; break ;;
		esac
		# the cursor sits at the end of the hint row; the n item rows are above it
		printf '\033[%dA' "${n}"
	done
	# leave the cursor where the block started, with the block erased, so the
	# caller's output begins where the menu was instead of below a stale copy
	printf '\033[%dA\r\033[J\e[?25h' "${n}"
	return 0
}

need_root() {
	[[ ${EUID} -eq 0 ]] || die "this action changes the system; run it with sudo"
}

have() { command -v "$1" >/dev/null 2>&1; }

unit_exists() { systemctl cat "$1" >/dev/null 2>&1; }

unit_state() { # unit_state UNIT -> active|inactive|failed|unknown
	local u="$1"
	if ! unit_exists "${u}"; then
		printf 'unknown'
		return
	fi
	systemctl is-active "${u}" 2>/dev/null || true
}

unit_short() { # unit_short UNIT -> api|squid|coturn|timer
	local s="${1#pishcord-relay-}"
	printf '%s' "${s%.service}"
}

# config_value KEY prints a value from config.env without sourcing it, so a
# value containing shell metacharacters can never execute.
config_value() {
	[[ -r "${CONFIG_FILE}" ]] || return 0
	local line
	line="$(grep -m1 -E "^$1=" "${CONFIG_FILE}" 2>/dev/null || true)"
	printf '%s' "${line#*=}"
}

info_value() {
	[[ -r "${INFO_FILE}" ]] || return 0
	local line
	line="$(grep -m1 -E "^$1=" "${INFO_FILE}" 2>/dev/null || true)"
	printf '%s' "${line#*=}"
}

proxy_url() { config_value HTTPS_PROXY_URL; }
api_url() { config_value NETWORK_CONFIG_URL; }
turn_urls() { config_value TURN_URLS; }

installed() { [[ -x "${BIN}" && -r "${CONFIG_FILE}" ]]; }

# The installer writes config.env 0640 root:pishcord-relay, so a normal user
# cannot read the configuration and installed() fails. That is not a missing
# installation, and saying so sends people to reinstall a working relay, so the
# console tells them to use sudo instead.
installed_but_unreadable() {
	[[ ${EUID} -ne 0 && -e "${CONFIG_FILE}" && ! -r "${CONFIG_FILE}" ]]
}

require_install() {
	installed || die "Pishcord-relay is not installed on this server (missing ${BIN} or ${CONFIG_FILE})"
}

confirm() { # confirm PROMPT [default-yes]
	local prompt="$1" default="${2:-no}" answer
	[[ -t 0 ]] || return 1
	if [[ "${default}" == "yes" ]]; then
		printf '  %s [Y/n]: ' "${prompt}"
	else
		printf '  %s [y/N]: ' "${prompt}"
	fi
	read -r answer
	case "${answer}" in
	"") [[ "${default}" == "yes" ]] ;;
	y | Y | yes | YES) return 0 ;;
	*) return 1 ;;
	esac
}

pause() {
	[[ -t 0 ]] || return 0
	printf '\n  %sPress Enter to return%s ' "${C_DIM}" "${C_RESET}"
	read -r _
}

cert_field() { # cert_field <openssl option>
	openssl x509 -in "${TLS_DIR}/fullchain.pem" -noout "$@" 2>/dev/null || true
}

# cert_seconds_left prints the number of seconds until the installed
# certificate expires, or nothing when it cannot be read.
cert_seconds_left() {
	[[ -r "${TLS_DIR}/fullchain.pem" ]] || return 1
	local end epoch now
	end="$(openssl x509 -in "${TLS_DIR}/fullchain.pem" -noout -enddate 2>/dev/null | cut -d= -f2)"
	[[ -n "${end}" ]] || return 1
	epoch="$(date -d "${end}" +%s 2>/dev/null)" || return 1
	now="$(date +%s)"
	printf '%s' $((epoch - now))
}

# cert_lifetime_seconds prints the installed certificate's lifetime, the time
# between notBefore and notAfter. IP certificates use Let's Encrypt's
# shortlived profile and live 160 hours; 90-day certificates live 90 days.
cert_lifetime_seconds() {
	[[ -r "${TLS_DIR}/fullchain.pem" ]] || return 1
	local start end start_epoch end_epoch
	start="$(openssl x509 -in "${TLS_DIR}/fullchain.pem" -noout -startdate 2>/dev/null | cut -d= -f2)"
	end="$(openssl x509 -in "${TLS_DIR}/fullchain.pem" -noout -enddate 2>/dev/null | cut -d= -f2)"
	[[ -n "${start}" && -n "${end}" ]] || return 1
	start_epoch="$(date -d "${start}" +%s 2>/dev/null)" || return 1
	end_epoch="$(date -d "${end}" +%s 2>/dev/null)" || return 1
	((end_epoch > start_epoch)) || return 1
	printf '%s' $((end_epoch - start_epoch))
}

# cert_renew_seconds_left prints how many seconds remain when automatic
# renewal becomes due. Certbot renews a certificate at half of its lifetime
# when that lifetime is shorter than ten days, and at two thirds otherwise
# (renewal.py), so the point is derived from the certificate. Requiring a
# fixed number of days would always be due for a six-day IP certificate: bound
# to look broken, and bound to ask for a replacement certbot is not ready to
# make.
cert_renew_seconds_left() {
	local lifetime
	lifetime="$(cert_lifetime_seconds)" || return 1
	if ((lifetime < 864000)); then
		printf '%s' $((lifetime / 2))
	else
		printf '%s' $((lifetime / 3))
	fi
}

# day_count prints "1 day" or "N days" for a whole number of days, so a
# message never says "1 days".
day_count() {
	if [[ "${1:-0}" == "1" ]]; then
		printf '1 day'
	else
		printf '%s days' "${1:-0}"
	fi
}

# more_days is the same phrase in the "5 more days" word order used when
# reporting how long a certificate stays valid.
more_days() {
	if [[ "${1:-0}" == "1" ]]; then
		printf '1 more day'
	else
		printf '%s more days' "${1:-0}"
	fi
}

# CERT_RENEWAL_GRACE is how long certbot may keep retrying after the renewal
# point before the certificate is reported as broken. The timer runs four times
# a day, so a day covers four failed attempts and still leaves two days to act
# on a six-day certificate.
CERT_RENEWAL_GRACE=86400

cert_days_left() {
	local seconds
	seconds="$(cert_seconds_left)" || return 1
	printf '%s' $((seconds / 86400))
}

# cert_covers NAME FILE succeeds when FILE's certificate is issued for NAME.
# openssl x509 -checkhost/-checkip exit 0 even when the name does NOT match
# (OpenSSL 3.0), so the printed verdict, not the exit status, is checked.
cert_covers() { # cert_covers NAME FILE
	local name="$1" file="$2" out
	if [[ "${name}" =~ ^[0-9.]+$ ]]; then
		out="$(openssl x509 -in "${file}" -noout -checkip "${name}" 2>/dev/null || true)"
	else
		out="$(openssl x509 -in "${file}" -noout -checkhost "${name}" 2>/dev/null || true)"
	fi
	[[ "${out}" == *' does match certificate' ]]
}

# cert_serial prints the serial number of a certificate, or nothing when the
# file is unreadable.
cert_serial() {
	openssl x509 -in "$1" -noout -serial 2>/dev/null | sed 's/^serial=//'
}

# renew_timer_next_elapse prints the next execution systemd scheduled for the
# renewal timer, or nothing when none is scheduled.
renew_timer_next_elapse() {
	local unit="${1:-${RENEW_TIMER}}" realtime monotonic listed
	realtime="$(systemctl show -p NextElapseUSecRealtime --value "${unit}" 2>/dev/null || true)"
	monotonic="$(systemctl show -p NextElapseUSecMonotonic --value "${unit}" 2>/dev/null || true)"
	case "${realtime}" in
	"" | n/a | 0) ;;
	*) printf '%s' "${realtime}"; return 0 ;;
	esac
	case "${monotonic}" in
	"" | n/a | 0 | infinity) ;;
	*) printf '%s' "${monotonic}"; return 0 ;;
	esac
	listed="$(systemctl list-timers --all "${unit}" --no-pager 2>/dev/null | awk 'NR==2{print $1}')"
	case "${listed}" in
	"" | - | n/a) return 1 ;;
	esac
	printf '%s' "${listed}"
	return 0
}

# renew_timer_problem prints why the renewal timer cannot be trusted to run
# again and returns 0; it prints nothing and returns 1 when an execution is
# scheduled. An enabled, active timer can still be "elapsed" with no future
# execution after a restart, which stops automatic renewal silently.
renew_timer_problem() {
	local unit="${1:-${RENEW_TIMER}}" state sub
	if ! systemctl cat "${unit}" >/dev/null 2>&1; then
		printf 'the renewal timer %s is not installed' "${unit}"
		return 0
	fi
	if ! systemctl is-enabled --quiet "${unit}" >/dev/null 2>&1; then
		printf 'the renewal timer %s is not enabled' "${unit}"
		return 0
	fi
	state="$(systemctl is-active "${unit}" 2>/dev/null || true)"
	if [[ "${state}" != "active" ]]; then
		printf 'the renewal timer %s is not running (%s)' "${unit}" "${state:-unknown}"
		return 0
	fi
	sub="$(systemctl show -p SubState --value "${unit}" 2>/dev/null || true)"
	if ! renew_timer_next_elapse "${unit}" >/dev/null; then
		printf 'the renewal timer %s is active (%s) but no execution is scheduled' "${unit}" "${sub:-unknown}"
		return 0
	fi
	return 1
}

# renew_timer_repair reschedules the renewal timer when it will not run again.
renew_timer_repair() {
	local problem
	if ! problem="$(renew_timer_problem)"; then
		ok "renewal timer scheduled; next run $(renew_timer_next_elapse || echo unknown)"
		return 0
	fi
	info "${problem}"
	systemctl daemon-reload >/dev/null 2>&1 || true
	systemctl enable "${RENEW_TIMER}" >/dev/null 2>&1 || true
	systemctl restart "${RENEW_TIMER}" >/dev/null 2>&1 || true
	sleep 1
	if problem="$(renew_timer_problem)"; then
		bad "${problem}"
		return 1
	fi
	ok "renewal timer scheduled; next run $(renew_timer_next_elapse || echo unknown)"
	return 0
}

# cert_health checks everything automatic renewal depends on and returns 0 when
# one of the checks fails, so a certificate that cannot be renewed is reported
# instead of only showing that certbot once worked.
cert_health() {
	local problems=0 problem result seconds renew_left overdue installed issued served want cb
	if problem="$(renew_timer_problem)"; then
		bad "${problem}"
		dim "Reschedule it with repair; an active timer with no next run never renews."
		problems=$((problems + 1))
	else
		ok "renewal timer scheduled; next run $(renew_timer_next_elapse || echo unknown)"
	fi

	cb="$(certbot_path)"
	if [[ -x "${cb}" ]] || have "${cb}"; then
		ok "certbot executable: ${cb}"
	else
		bad "certbot is missing at ${cb}; renewal cannot run"
		problems=$((problems + 1))
	fi

	if unit_exists "${RENEW_SERVICE}"; then
		result="$(systemctl show -p Result --value "${RENEW_SERVICE}" 2>/dev/null || true)"
		case "${result}" in
		"" | success | n/a) ok "the last renewal run succeeded" ;;
		*)
			bad "the last renewal run failed (${result})"
			dim "journalctl -u ${RENEW_SERVICE} -n 50 --no-pager"
			problems=$((problems + 1))
			;;
		esac
	fi

	seconds="$(cert_seconds_left || echo "")"
	renew_left="$(cert_renew_seconds_left || echo "")"
	if [[ "${seconds}" =~ ^-?[0-9]+$ ]]; then
		if ((seconds < 0)); then
			bad "the certificate expired $(day_count $((-seconds / 86400))) ago"
			problems=$((problems + 1))
		elif [[ "${renew_left}" =~ ^-?[0-9]+$ ]] &&
			((seconds < renew_left + CERT_RENEWAL_GRACE)); then
			overdue=$((renew_left + CERT_RENEWAL_GRACE - seconds))
			local ago
			if ((overdue >= 86400)); then
				ago="$(day_count $((overdue / 86400))) $(((overdue % 86400) / 3600)) hours ago"
			else
				ago="$((overdue / 3600)) hours ago"
			fi
			bad "the certificate expires in $(day_count $((seconds / 86400))), but automatic renewal was due ${ago}; renewal is not keeping up"
			problems=$((problems + 1))
		elif [[ "${renew_left}" =~ ^-?[0-9]+$ ]]; then
			ok "certificate valid for $(more_days $((seconds / 86400))); automatic renewal is due, $((renew_left / 3600))h left"
		else
			ok "certificate valid for $(more_days $((seconds / 86400)))"
		fi
	fi

	# A renewal that issued a certificate but never deployed it leaves the
	# installed copy behind the lineage certbot manages.
	if [[ -r "${TLS_DIR}/fullchain.pem" && -r "${LE_LIVE_DIR}/fullchain.pem" ]]; then
		installed="$(cert_serial "${TLS_DIR}/fullchain.pem")"
		issued="$(cert_serial "${LE_LIVE_DIR}/fullchain.pem")"
		if [[ -n "${installed}" && -n "${issued}" ]]; then
			if [[ "${installed}" == "${issued}" ]]; then
				ok "the deployed certificate is the issued one"
			else
				bad "the deployed certificate is not the issued one; the deploy hook did not finish"
				dim "run 'certificate → renew' or re-run the installer to publish it"
				problems=$((problems + 1))
			fi
		fi
	fi

	# A service that was not reloaded keeps serving the previous certificate
	# even though the new one is installed.
	want="$(cert_serial "${TLS_DIR}/fullchain.pem")"
	if [[ -n "${want}" ]] && have openssl && have timeout &&
		ss -Hltn "( sport = :${PROXY_PORT:-443} )" 2>/dev/null | grep -q .; then
		served="$(timeout 8 openssl s_client -connect "127.0.0.1:${PROXY_PORT:-443}" \
			-servername "$(info_value PUBLIC_HOST)" -showcerts </dev/null 2>/dev/null |
			openssl x509 -noout -serial 2>/dev/null | sed 's/^serial=//')"
		if [[ -n "${served}" && "${served}" != "${want}" ]]; then
			bad "the proxy is still serving the previous certificate"
			problems=$((problems + 1))
		fi
	fi

	((problems == 0))
}


url_port() { # url_port PROXY|API -> the port in that URL, defaulting sensibly
	local url default hostport port
	if [[ "$1" == "API" ]]; then
		url="$(api_url)"
		default="$(config_value NETWORK_CONFIG_PORT)"
		[[ "${default}" =~ ^[0-9]+$ ]] || default=""
		default="${default:-8443}"
	else
		url="$(proxy_url)"
		default="${PROXY_PORT:-443}"
	fi
	hostport="${url#*://}"
	hostport="${hostport%%/*}"
	port="${hostport##*:}"
	if [[ "${hostport}" == *:* && "${port}" =~ ^[0-9]+$ ]]; then
		printf '%s' "${port}"
	else
		printf '%s' "${default}"
	fi
}

# api_port prints the authoritative Network Configuration API port: the
# configured NETWORK_CONFIG_PORT, or the port in NETWORK_CONFIG_URL for
# configurations written by older releases, or 8443.
api_port() { url_port API; }

# api_listen_addr prints the address the endpoint binds, with a sensible
# fallback for a configuration that predates the setting.
api_listen_addr() {
	local addr
	addr="$(config_value HTTPS_LISTEN)"
	if [[ -z "${addr}" ]]; then
		printf ':%s' "$(api_port)"
	else
		printf '%s' "${addr}"
	fi
}

port_listening() { ss -Hltn "( sport = :$1 )" 2>/dev/null | grep -q .; }

port_free() { # succeeds when this host could bind the TCP port
	have python3 || return 1
	python3 - "$1" <<'PY' 2>/dev/null
try:
    import socket, sys
    s = socket.socket()
    try:
        s.bind(("0.0.0.0", int(sys.argv[1])))
    finally:
        s.close()
except OSError:
    sys.exit(1)
PY
}

# api_port_conflict prints why PORT cannot be used by the API and returns 0.
# It returns 1 with no output when the port is usable.
api_port_conflict() {
	local port="$1" owner
	if [[ ! "${port}" =~ ^[0-9]+$ ]]; then
		printf '%s is not a number' "${port}"
		return 0
	fi
	port=$((10#${port}))
	if ((port < 1024 || port > 65535)); then
		printf '%d is outside the usable range 1024-65535 (ports below 1024 are reserved for system services)' "${port}"
		return 0
	fi
	case "${port}" in
	80) printf '80 is used for ACME HTTP-01 certificate validation'; return 0 ;;
	443) printf '443 is used by the HTTPS CONNECT proxy'; return 0 ;;
	3478) printf '3478 is used by the TURN relay'; return 0 ;;
	5349) printf '5349 is used by TURN over TLS'; return 0 ;;
	esac
	if port_listening "${port}"; then
		owner="$(ss -Hltnp "( sport = :${port} )" 2>/dev/null | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | head -1)"
		[[ "${owner}" == *pishcord-relay* ]] && return 1
		printf 'port %d is already in use%s' "${port}" "${owner:+ by ${owner}}"
		return 0
	fi
	return 1
}

# --- Dashboard --------------------------------------------------------------
dashboard() {
	local state days host mode version release next renew_problem u uptime ports p turn label
	heading "Dashboard"

	if ! installed; then
		panel_open "Installation"
		panel_text "Pishcord-relay is not installed on this server."
		panel_close
		say ""
		info "Run the one-line installer from the README, or '${PROGRAM} repair'."
		return 0
	fi

	version="$(info_value INSTALLER_VERSION)"
	release="$(info_value RELEASE_VERSION)"
	mode="$(info_value MODE)"
	host="$(info_value PUBLIC_HOST)"
	[[ -n "${host}" ]] || host="$(config_value HTTPS_PROXY_URL | sed -E 's#^https?://##; s#:[0-9]+$##')"
	if [[ -n "${release}" && "${release}" != "unknown" ]]; then
		label="${release}"
	elif [[ -n "${version}" ]]; then
		label="v${version}"
	else
		label="unknown"
	fi

	panel_open "Relay"
	panel_kv "Version" "${label}"
	panel_kv "Installed" "$(info_value INSTALLED_AT) ${C_DIM}installer ${version:-unknown}${C_RESET}"
	panel_kv "Mode" "${mode:-unknown}"
	panel_kv "Public address" "${host:-unknown}"
	panel_kv "Policy" "$(policy_sentence)"
	panel_close

	say ""
	panel_open "Services"
	for u in "${UNITS[@]}"; do
		state="$(unit_state "${u}")"
		uptime=""
		if [[ "${state}" == "active" ]]; then
			uptime="$(unit_uptime "${u}" 2>/dev/null || true)"
			[[ -n "${uptime}" ]] && uptime=" ${C_DIM}up ${uptime}${C_RESET}"
		fi
		panel_kv "$(unit_short "${u}")" "$(badge "${state}")${uptime}"
	done
	panel_rule
	if renew_problem="$(renew_timer_problem)"; then
		panel_kv "renewal" "${C_RED}${G_BAD} ${renew_problem}${C_RESET}"
		panel_kv "" "${C_DIM}reschedule it from Repair${C_RESET}"
	elif next="$(renew_timer_next_elapse)"; then
		panel_kv "renewal" "${C_GREEN}${G_DOT}${C_RESET} next check ${next}"
	fi
	panel_close

	say ""
	panel_open "Certificate"
	if [[ -r "${TLS_DIR}/fullchain.pem" ]]; then
		days="$(cert_days_left || echo "?")"
		local renew_left subject dayword="days"
		renew_left="$(cert_renew_seconds_left || echo "")"
		[[ "${days}" == "1" ]] && dayword="day"
		subject="$(cert_field -subject | sed 's/^subject=//')"
		[[ -n "${subject}" ]] && panel_kv "Subject" "${subject}"
		panel_kv "Issuer" "$(cert_field -issuer | sed 's/^issuer=//')"
		panel_kv "Expires" "$(cert_field -enddate | cut -d= -f2) ${C_DIM}(${days} ${dayword})${C_RESET}"
		if [[ "${renew_left}" =~ ^[0-9]+$ && "${days}" =~ ^[0-9]+$ ]] &&
			((days * 86400 < renew_left + CERT_RENEWAL_GRACE)); then
			panel_kv "Automatic renewal" "${C_YELLOW}${G_WARN} due; not renewed yet${C_RESET}"
		else
			panel_kv "Automatic renewal" "${C_GREEN}${G_OK}${C_RESET} on schedule ${C_DIM}(timer below)${C_RESET}"
		fi
	else
		panel_kv "Certificate" "${C_RED}${G_BAD} missing ${TLS_DIR}/fullchain.pem${C_RESET}"
		panel_kv "" "${C_DIM}run repair or re-run the installer${C_RESET}"
	fi
	panel_close

	say ""
	panel_open "Endpoints"
	panel_kv "HTTPS proxy" "$(proxy_url)"
	panel_kv "Network config" "$(api_url)"
	panel_kv "Network config port" "$(api_port)"
	turn="$(turn_urls)"
	panel_kv "TURN" "${turn%%,*}"
	[[ "${turn}" == *,* ]] && panel_kv "" "${turn#*,}"
	ports=""
	for p in "$(url_port PROXY)" "$(url_port API)" 3478 5349; do
		if ss -Hltn "( sport = :${p} )" 2>/dev/null | grep -q . || ss -Hlun "( sport = :${p} )" 2>/dev/null | grep -q .; then
			ports+="${p} "
		fi
	done
	panel_kv "Listening" "${ports:-${C_YELLOW}${G_WARN}${C_RESET} none of the relay ports answered}"
	panel_kv "Connections" "proxy $(established_count "$(url_port PROXY)") · TURN $(established_count 5349) TCP"
	panel_kv "Open tunnels" "$(active_tunnels)"
	panel_close

	say ""
	panel_open "Resources"
	panel_kv "Load (1/5/15)" "$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || echo n/a)"
	panel_kv "Memory" "$(free -h 2>/dev/null | awk '/^Mem:/{printf "%s used of %s", $3, $2}' || echo n/a)"
	panel_kv "Disk (/)" "$(df -h / 2>/dev/null | awk 'NR==2{printf "%s used of %s (%s)", $3, $2, $5}' || echo n/a)"
	panel_close
}

# established_count counts established TCP sockets whose local port is one of
# the given ports. It is a count of live connections, not of clients: one client
# can hold several.
established_count() {
	local p n total=0
	for p in "$@"; do
		n="$(ss -Htn state established "( sport = :${p} )" 2>/dev/null | wc -l | tr -d ' ')"
		[[ "${n}" =~ ^[0-9]+$ ]] && total=$((total + n))
	done
	printf '%s' "${total}"
}

active_tunnels() {
	# Established TCP connections on the proxy port, excluding the local test
	# connections the API itself makes.
	local n
	n="$(ss -Htn state established "( sport = :$(url_port PROXY) )" 2>/dev/null | wc -l | tr -d ' ')" || n=""
	if [[ -z "${n}" ]]; then
		printf 'n/a'
	elif [[ "${n}" == "0" ]]; then
		printf 'none right now'
	else
		printf '%s' "${n}"
	fi
}

policy_sentence() {
	[[ -r "${DOMAINS_FILE}" && -r "${POLICY_FILE}" ]] || {
		printf 'policy files missing'
		return
	}
	local domains
	domains="$(grep -vcE '^\s*(#|$)' "${DOMAINS_FILE}" 2>/dev/null || echo 0)"
	printf '%s destinations, applied %s' "${domains}" \
		"$( [[ -r "${ALLOW_FILE}" ]] && stat -c '%y' "${ALLOW_FILE}" 2>/dev/null | cut -d. -f1 || echo 'never' )"
}

# --- Services ---------------------------------------------------------------
service_status() {
	local u state uptime next
	panel_open "Relay units"
	for u in "${UNITS[@]}"; do
		state="$(unit_state "${u}")"
		if ! unit_exists "${u}"; then
			panel_kv "${u}" "${C_DIM}${G_RING} not installed${C_RESET}" 38
			continue
		fi
		uptime=""
		if [[ "${state}" == "active" ]]; then
			uptime="$(unit_uptime "${u}" 2>/dev/null || true)"
			[[ -n "${uptime}" ]] && uptime=" ${C_DIM}up ${uptime}${C_RESET}"
		fi
		panel_kv "${u}" "$(badge "${state}")${uptime}" 38
	done
	panel_rule
	state="$(unit_state "${RENEW_TIMER}")"
	next="$(renew_timer_next_elapse 2>/dev/null || true)"
	if ! unit_exists "${RENEW_TIMER}"; then
		panel_kv "${RENEW_TIMER}" "${C_DIM}${G_RING} not installed${C_RESET}" 38
	elif [[ -n "${next}" ]]; then
		panel_kv "${RENEW_TIMER}" "$(badge "${state}")" 38
		panel_kv "next run" "${C_DIM}${next}${C_RESET}" 8
	else
		panel_kv "${RENEW_TIMER}" "${C_RED}${G_BAD} active but nothing scheduled${C_RESET}" 38
	fi
	panel_close
}

# choose_unit sets CHOSEN_UNIT. It reports the choice through a variable, not
# through stdout: a menu draws to stdout and reads keys from the terminal, so
# calling it in $(...) would hand the menu a pipe instead of a terminal.
CHOSEN_UNIT=""
choose_unit() {
	local u
	local -a items=()
	CHOSEN_UNIT=""
	for u in "${UNITS[@]}"; do
		items+=("$(unit_short "${u}")|$(badge "$(unit_state "${u}")") ${u}")
	done
	menu_select "Which service?" "${items[@]}" || return 1
	((MENU_SEL >= 0)) || return 1
	CHOSEN_UNIT="${UNITS[MENU_SEL]}"
}

service_action() { # service_action UNIT ACTION
	local u="$1" action="$2"
	need_root
	require_install
	unit_exists "${u}" || die "${u} is not installed"
	case "${action}" in
	status)
		systemctl status "${u}" --no-pager -l 2>&1 | sed 's/^/  /'
		;;
	start | stop | restart | reload)
		say ""
		if systemctl "${action}" "${u}"; then
			sleep 1
			ok "${action} ${u}: $(unit_state "${u}")"
		else
			bad "${action} ${u} failed"
			journalctl -u "${u}" -n 20 --no-pager 2>/dev/null | sed 's/^/  /' || true
			return 1
		fi
		;;
	logs)
		journalctl -u "${u}" -n 60 --no-pager 2>/dev/null | sed 's/^/  /'
		;;
	follow)
		say "  Following ${u}. Press Ctrl+C to stop."
		journalctl -u "${u}" -f -n 20
		;;
	validate)
		validate_unit "${u}"
		;;
	*)
		die "unknown action ${action}"
		;;
	esac
}

validate_unit() {
	local u="$1"
	say ""
	dim "systemd-analyze verify ${u}"
	if systemd-analyze verify "${u}" 2>&1 | sed 's/^/  /'; then
		ok "${u} is a valid unit"
	fi
	case "${u}" in
	"${SQUID_UNIT}")
		if [[ -n "${SQUID_BINARY_PATH:-}" ]]; then
			dim "squid -k parse"
			"${SQUID_BINARY_PATH}" -k parse -f "${SQUID_CONF}" >/dev/null 2>&1 &&
				ok "Squid accepts ${SQUID_CONF}" || bad "Squid rejects ${SQUID_CONF}"
		fi
		;;
	esac
}

service_menu() {
	heading "Services"
	service_status
	say ""
	local u action state
	choose_unit || return 0
	u="${CHOSEN_UNIT}"
	say ""
	state="$(unit_state "${u}")"
	local -a actions=("Status|the unit's current state and recent output" "Restart|stop and start the unit")
	[[ "${state}" == "active" ]] && actions+=("Stop|stop the unit until it is started or the host reboots")
	[[ "${state}" != "active" ]] && actions+=("Start|start the unit now")
	actions+=("Logs|the last 60 journal entries" "Follow logs|stream new entries until Ctrl+C" "Validate|check the unit file and its configuration")
	menu_select "$(unit_short "${u}")" "${actions[@]}" || return 0
	((MENU_SEL >= 0)) || return 0
	action="${actions[MENU_SEL]%%|*}"
	case "${action}" in
	Status) service_action "${u}" status ;;
	Restart) service_action "${u}" restart ;;
	Stop) service_action "${u}" stop ;;
	Start) service_action "${u}" start ;;
	Logs) service_action "${u}" logs ;;
	"Follow logs") service_action "${u}" follow ;;
	Validate) service_action "${u}" validate ;;
	esac
}

# --- Network configuration --------------------------------------------------
network_info() {
	heading "Network configuration"
	if ! installed; then
		warn "Pishcord-relay is not installed yet"
		return 0
	fi
	local turn
	panel_open "Addresses"
	panel_kv "Mode" "$(info_value MODE)"
	panel_kv "Public host" "$(info_value PUBLIC_HOST)"
	panel_kv "Public IPv4" "$(info_value PUBLIC_IP)"
	panel_kv "Proxy" "$(proxy_url)"
	panel_kv "Config URL" "$(api_url)"
	panel_kv "API port" "$(api_port)"
	panel_kv "API listen address" "$(api_listen_addr)"
	turn="$(turn_urls)"
	panel_kv "TURN" "${turn%%,*}"
	[[ "${turn}" == *,* ]] && panel_kv "" "${turn#*,}"
	panel_close
	say ""
	panel_open "Files"
	panel_kv "Squid" "${SQUID_CONF}" 16
	panel_kv "Policy" "${DOMAINS_FILE}" 16
	panel_kv "" "${POLICY_FILE}" 16
	panel_kv "Generated ACLs" "${ALLOW_FILE}" 16
	panel_kv "coturn" "${TURNSERVER_CONF}" 16
	panel_kv "Certificate" "${TLS_DIR}/fullchain.pem" 16
	panel_close
	say ""
	panel_open "Checks"
	panel_kv "Policy valid" "$(policy_valid_sentence)"
	panel_kv "Host covered" "$(cert_covers_sentence)"
	panel_close
	say ""
	dim "Document returned to clients:"
	if curl -fsS --max-time 5 "$(api_url)" 2>/dev/null | head -c 400 | sed 's/^/  /'; then
		say ""
	else
		warn "the configuration endpoint did not answer (is ${API_UNIT} running?)"
	fi
}

# network_clients lists established connections grouped by client address.
# It deliberately shows no per-client byte counts: the shaper enforces rates per
# address, and deriving throughput from socket state would be a guess.
network_clients() {
	heading "Active connections"
	if ! have ss; then
		warn "the ss command (iproute2) is missing; connection counts are unavailable"
		return 0
	fi
	local out n addr
	out="$( {
		ss -Htn state established "( sport = :$(url_port PROXY) )" 2>/dev/null | awk '{ print $5 }'
		ss -Htn state established "( sport = :5349 )" 2>/dev/null | awk '{ print $5 }'
	} | sed 's/:[0-9]*$//' | sort | uniq -c | sort -rn)"
	if [[ -z "${out}" ]]; then
		panel_open "Connections"
		panel_text "No established connections right now."
		panel_close
		return 0
	fi
	panel_open "Connections"
	panel_text "${C_DIM}$(printf '%-40s %s' "CLIENT" "CONNECTIONS")${C_RESET}"
	panel_rule
	while read -r n addr; do
		panel_text "$(printf '%-40s %s' "${addr}" "${n}")"
	done <<<"${out}"
	panel_close
	say ""
	dim "Proxy TCP $(url_port PROXY) and TURN TLS 5349 only; UDP allocations are not visible this way."
	dim "Per-client bandwidth is enforced by the shaper; see Limits & performance."
}

policy_valid_sentence() {
	if [[ ! -x "${BIN}" ]]; then
		printf 'cannot check (binary missing)'
		return
	fi
	if "${BIN}" -config "${CONFIG_FILE}" -policy-check >/dev/null 2>&1; then
		printf '%syes%s' "${C_GREEN}" "${C_RESET}"
	else
		printf '%sno — run Domain policy → Validate%s' "${C_RED}" "${C_RESET}"
	fi
}

cert_covers_sentence() {
	local host
	host="$(info_value PUBLIC_HOST)"
	[[ -n "${host}" && -r "${TLS_DIR}/fullchain.pem" ]] || {
		printf 'unknown'
		return
	}
	if cert_covers "${host}" "${TLS_DIR}/fullchain.pem"; then
		printf '%syes%s' "${C_GREEN}" "${C_RESET}"
	else
		printf '%sno%s' "${C_RED}" "${C_RESET}"
	fi
}

# --- Domain policy ----------------------------------------------------------
policy_show() {
	heading "Domain policy"
	if [[ ! -r "${DOMAINS_FILE}" || ! -r "${POLICY_FILE}" ]]; then
		warn "policy files are missing: ${DOMAINS_FILE} and ${POLICY_FILE}"
		return 0
	fi
	# the host column is measured, not fixed: the longest Discord host plus the
	# match and port columns has to fit the terminal it is printed on
	local hw
	hw=$(( $(ui_columns) - 27 ))
	((hw < 30)) && hw=30
	printf '  %-*s %-8s %s\n' "${hw}" "HOST" "MATCH" "PORTS"
	hr
	local host ports match entry
	while IFS= read -r entry; do
		[[ "${entry}" =~ ^[[:space:]]*(#|$) ]] && continue
		entry="${entry%%#*}"
		entry="${entry//[[:space:]]/}"
		[[ -n "${entry}" ]] || continue
		if [[ "${entry}" == =* ]]; then
			match="exact"
			host="${entry#=}"
		else
			match="suffix"
			host="${entry}"
		fi
		ports="$(awk -v h="${entry}" '$1 == h { $1=""; sub(/^ +/, ""); print }' "${POLICY_FILE}" 2>/dev/null)"
		printf '  %-*s %-8s %s\n' "${hw}" "${host}" "${match}" "${ports:-<missing>}"
	done <"${DOMAINS_FILE}"
	hr
	say "  exact  = that host name only"
	say "  suffix = that host and its subdomains, on DNS label boundaries"
	say ""
	printf '  Squid ACLs written %s\n' "$( [[ -r "${ALLOW_FILE}" ]] && stat -c '%y' "${ALLOW_FILE}" || echo 'never' )"
}

policy_add() {
	need_root
	require_install
	[[ -t 0 ]] || die "adding a domain is interactive; run ${PROGRAM} policy add in a terminal"

	heading "Add a destination"
	say "  A destination is a host name plus the TCP ports clients may reach."
	say "  Use exact matching for hosts where a subdomain would belong to someone else."
	say ""
	printf '  Host name (for example cdn.example.com): '
	local host
	read -r host
	host="${host,,}"
	host="${host%.}"
	[[ "${host}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] ||
		die "'${host}' is not a valid host name"
	[[ "${host}" != "="* ]] || die "do not type '='; choose the match type below"

	say ""
	printf '  Matching: 1. exact (this host only)  2. suffix (host and subdomains) [2]: '
	local pick type="suffix"
	read -r pick
	[[ "${pick}" == "1" ]] && type="exact"

	printf '  Ports (comma separated, for example 443 or 443,1024-65535) [443]: '
	local ports
	read -r ports
	ports="${ports:-443}"
	ports="${ports// /}"

	if ! validate_ports "${ports}"; then
		die "invalid port list '${ports}': use 1-65535, and ranges as LOW-HIGH with LOW <= HIGH"
	fi

	local entry="${host}"
	[[ "${type}" == "exact" ]] && entry="=${host}"

	if grep -qE "^[[:space:]]*=?$host([[:space:]]|$)" "${DOMAINS_FILE}" 2>/dev/null ||
		grep -qE "^=?${host}([[:space:]]|$)" "${POLICY_FILE}" 2>/dev/null; then
		die "${host} is already in the policy; remove it first to change its ports"
	fi

	say ""
	info "will add: ${entry} with ports ${ports} (${type} matching)"
	confirm "Write the policy files?" || die "cancelled; nothing was changed"

	backup_policy_files
	printf '%s  %s\n' "${entry}" "${ports}" >>"${POLICY_FILE}"
	printf '%s\n' "${entry}" >>"${DOMAINS_FILE}"

	if ! "${BIN}" -config "${CONFIG_FILE}" -policy-check >/dev/null 2>&1; then
		restore_policy_files
		die "the new policy was rejected by the validator; the previous policy is back in place"
	fi
	ok "policy files updated and validated"

	if confirm "Apply it now (rewrites the Squid ACLs and reloads Squid)?" yes; then
		policy_apply
	else
		info "not applied yet: run Domain policy → Apply when ready"
	fi
}

validate_ports() {
	local spec="$1" item lo hi
	[[ -n "${spec}" ]] || return 1
	IFS=',' read -ra items <<<"${spec}"
	for item in "${items[@]}"; do
		if [[ "${item}" =~ ^([0-9]+)-([0-9]+)$ ]]; then
			lo="${BASH_REMATCH[1]}"
			hi="${BASH_REMATCH[2]}"
			((lo >= 1 && lo <= 65535 && hi >= 1 && hi <= 65535 && lo <= hi)) || return 1
		elif [[ "${item}" =~ ^[0-9]+$ ]]; then
			((item >= 1 && item <= 65535)) || return 1
		else
			return 1
		fi
	done
	return 0
}

policy_backup_dir() { printf '%s' "${POLICY_BACKUP_DIR:-/var/backups/pishcord-relay}"; }

backup_policy_files() {
	local dir
	dir="$(policy_backup_dir)"
	mkdir -p "${dir}"
	chmod 0700 "${dir}"
	local stamp
	stamp="$(date +%Y%m%d-%H%M%S)"
	cp -a "${DOMAINS_FILE}" "${dir}/allowed-domains.txt.${stamp}"
	cp -a "${POLICY_FILE}" "${dir}/destination-policy.conf.${stamp}"
	LAST_POLICY_BACKUP="${stamp}"
	dim "backup: ${dir}/*.${stamp}"
}

restore_policy_files() {
	local dir stamp
	dir="$(policy_backup_dir)"
	stamp="${LAST_POLICY_BACKUP:-}"
	if [[ -n "${stamp}" && -r "${dir}/allowed-domains.txt.${stamp}" ]]; then
		cp -a "${dir}/allowed-domains.txt.${stamp}" "${DOMAINS_FILE}"
		cp -a "${dir}/destination-policy.conf.${stamp}" "${POLICY_FILE}"
		warn "restored the previous policy files"
	else
		warn "no backup to restore; fix the files by hand and run domain policy → validate"
	fi
}

policy_remove() {
	need_root
	require_install
	[[ -t 0 ]] || die "removing a domain is interactive"

	local -a entries=()
	local line
	while IFS= read -r line; do
		[[ "${line}" =~ ^[[:space:]]*(#|$) ]] && continue
		line="${line%%#*}"
		line="${line//[[:space:]]/}"
		[[ -n "${line}" ]] && entries+=("${line}")
	done <"${DOMAINS_FILE}"

	(( ${#entries[@]} > 0 )) || die "the policy is empty"

	heading "Remove a destination"
	local i
	for i in "${!entries[@]}"; do
		printf '  %2d. %s\n' "$((i + 1))" "${entries[$i]#=}"
	done
	printf '   0. Back\n\n  Select a destination: '
	local choice
	read -r choice
	[[ "${choice}" == "0" ]] && return 0
	[[ "${choice}" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#entries[@]})) || die "invalid selection"
	local target="${entries[$((choice - 1))]}"

	say ""
	info "will remove ${target#=} from the allowlist and its port policy"
	confirm "Remove it?" || die "cancelled; nothing was changed"
	[[ ${#entries[@]} -gt 1 ]] || die "that is the last destination; removing it would deny everything"

	backup_policy_files
	local tmp
	tmp="$(mktemp)"
	# Keep comments and blank lines; drop just the selected entry.
	awk -v t="${target}" '{
		line=$0; sub(/#.*/, "", line); gsub(/[[:space:]]/, "", line)
		if (line == t) next
		print $0
	}' "${DOMAINS_FILE}" >"${tmp}" && cat "${tmp}" >"${DOMAINS_FILE}"
	awk -v t="${target}" '{
		if ($1 == t) next
		print $0
	}' "${POLICY_FILE}" >"${tmp}" && cat "${tmp}" >"${POLICY_FILE}"
	rm -f "${tmp}"

	if ! "${BIN}" -config "${CONFIG_FILE}" -policy-check >/dev/null 2>&1; then
		restore_policy_files
		die "the edited policy was rejected; the previous policy is back in place"
	fi
	ok "removed ${target#=} and validated the policy"
	if confirm "Apply it now?" yes; then
		policy_apply
	fi
}

policy_check() {
	heading "Validate the destination policy"
	require_install
	local out rc=0
	out="$("${BIN}" -config "${CONFIG_FILE}" -policy-check 2>&1)" || rc=$?
	if [[ ${rc} -eq 0 ]]; then
		printf '%s\n' "${out}" | sed 's/^/  /'
		ok "policy is valid"
	else
		printf '%s\n' "${out}" | sed 's/^/  /'
		bad "policy is invalid (nothing was applied)"
		dim "Fix ${DOMAINS_FILE} and ${POLICY_FILE}; every host needs a port line and vice versa."
	fi
}

policy_apply() {
	need_root
	require_install
	heading "Apply the destination policy"
	dim "This validates the whole Squid configuration before reloading. If anything"
	dim "is wrong, the command changes nothing and Squid keeps its current policy."
	local out rc=0
	out="$("${BIN}" -config "${CONFIG_FILE}" -policy-apply 2>&1)" || rc=$?
	printf '%s\n' "${out}" | sed 's/^/  /'
	if [[ ${rc} -eq 0 ]]; then
		ok "policy applied; the configuration endpoint now serves it too"
	else
		bad "apply failed; the previous policy is still in force"
		return 1
	fi
}

# --- Certificates -----------------------------------------------------------
cert_status() {
	heading "TLS certificate"
	if [[ ! -r "${TLS_DIR}/fullchain.pem" ]]; then
		panel_open "Certificate"
		panel_text "${C_RED}${G_BAD}${C_RESET} no certificate at ${TLS_DIR}/fullchain.pem"
		panel_close
		say ""
		info "Run repair, or re-run the installer to request one."
		return 0
	fi
	local days lifetime
	days="$(cert_days_left || echo "?")"
	local subject
	panel_open "Issued certificate"
	subject="$(cert_field -subject | sed 's/^subject=//')"
	[[ -n "${subject}" ]] && panel_kv "Subject" "${subject}"
	panel_kv "Issuer" "$(cert_field -issuer | sed 's/^issuer=//')"
	panel_kv "Valid from" "$(cert_field -startdate | cut -d= -f2)"
	panel_kv "Valid until" "$(cert_field -enddate | cut -d= -f2)"
	panel_kv "Days remaining" "${days}"
	if lifetime="$(cert_lifetime_seconds)"; then
		panel_kv "Lifetime" "$((lifetime / 86400)) days $(((lifetime % 86400) / 3600)) hours"
	fi
	panel_kv "Names" "$(cert_field -ext subjectAltName | tail -n +2 | tr -d ' ')"
	panel_close
	say ""
	printf '  %sAutomatic renewal%s\n' "${C_BOLD}${C_ACC}" "${C_RESET}"
	cert_health || true
	say ""
	printf '  %sChain sent to clients%s\n' "${C_BOLD}${C_ACC}" "${C_RESET}"
	openssl s_client -connect "127.0.0.1:${PROXY_PORT:-443}" -servername "$(info_value PUBLIC_HOST)" -showcerts </dev/null 2>/dev/null |
		grep -E '^ *[0-9]+ s:' | sed 's/^ */  /' | head -3 || true
}

certbot_path() {
	if [[ -x "${CERTBOT}" ]]; then
		printf '%s' "${CERTBOT}"
	elif have certbot; then
		command -v certbot
	else
		printf 'certbot'
	fi
}

cert_renew() {
	need_root
	heading "Renew the TLS certificate"
	say "  A valid certificate with more than 30 days left is reused, not replaced."
	say "  Replacement is only requested when the current one is missing, expiring,"
	say "  or does not cover this relay's address."
	say ""

	if [[ -r "${TLS_DIR}/fullchain.pem" ]]; then
		local days
		days="$(cert_days_left || echo "")"
		if [[ "${days}" =~ ^[0-9]+$ ]] && ((days > 30)) && ! confirm "The certificate has ${days} days left. Replace it anyway?"; then
			ok "kept the existing certificate"
			return 0
		fi
	fi

	local cb out rc=0
	cb="$(certbot_path)"
	have "${cb}" || [[ -x "${cb}" ]] || die "certbot is not installed; re-run the installer (it installs a private copy)"
	out="$("${cb}" renew --cert-name "${CERT_NAME}" --deploy-hook "${HOOK}" --non-interactive 2>&1)" || rc=$?
	printf '%s\n' "${out}" | sed 's/^/  /'

	if [[ ${rc} -eq 0 ]]; then
		ok "renewal command finished; the deploy hook reloaded the services"
		local problem
		if problem="$(renew_timer_problem)"; then
			say ""
			warn "${problem}"
			info "automatic renewal will not run; use repair to reschedule the timer"
		fi
		return 0
	fi

	if grep -qiE 'rate ?limit|too many (certificates|failed|new orders)|retry after' <<<"${out}"; then
		say ""
		bad "Let's Encrypt refused the request because of a rate limit"
		local retry
		retry="$(grep -oiE 'retry after[: ]+[0-9T:.Z+-]+' <<<"${out}" | head -1 || true)"
		[[ -n "${retry}" ]] && info "${retry}"
		info "The existing certificate was kept and is still being served."
		info "Rate limits reset over hours or days; do not retry in a loop."
		info "Details: https://letsencrypt.org/docs/rate-limits/"
	elif grep -qiE 'port 80|connection refused|timeout|dns|unauthorized' <<<"${out}"; then
		say ""
		bad "HTTP-01 validation failed: Let's Encrypt could not fetch the challenge"
		info "Check that port 80 is open in the firewall, the cloud security group,"
		info "and that $(info_value PUBLIC_HOST) still points at this server."
		info "The existing certificate was kept."
	else
		say ""
		bad "renewal failed (see the output above); the existing certificate was kept"
	fi
	return 1
}

# --- Diagnostics ------------------------------------------------------------
diagnostics() {
	heading "Diagnostics"
	local problems=0

	# Configuration and policy
	if [[ -x "${BIN}" ]]; then
		if "${BIN}" -config "${CONFIG_FILE}" -policy-check >/dev/null 2>&1; then
			ok "destination policy is valid"
		else
			bad "destination policy is invalid"
			problems=$((problems + 1))
		fi
	fi

	# Permissions
	if [[ -r "${CONFIG_FILE}" ]]; then
		local mode
		mode="$(stat -c '%a' "${CONFIG_FILE}")"
		if (( (8#${mode} & 8#007) != 0 )); then
			bad "${CONFIG_FILE} is readable by other users (mode ${mode})"
			problems=$((problems + 1))
		else
			ok "${CONFIG_FILE} permissions (${mode})"
		fi
	fi
	if [[ -r "${TLS_DIR}/privkey.pem" ]]; then
		local keymode
		keymode="$(stat -c '%a' "${TLS_DIR}/privkey.pem")"
		if (( (8#${keymode} & 8#007) != 0 )); then
			bad "${TLS_DIR}/privkey.pem is world-accessible (mode ${keymode})"
			problems=$((problems + 1))
		else
			ok "private key permissions (${keymode})"
		fi
	fi

	# Services
	local u state
	for u in "${UNITS[@]}"; do
		state="$(unit_state "${u}")"
		if [[ "${state}" == "active" ]]; then
			ok "${u} is running"
		else
			bad "${u} is ${state}"
			problems=$((problems + 1))
		fi
	done

	# Endpoint
	if [[ -n "$(api_url)" ]]; then
		local code
		code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "$(api_url)" 2>/dev/null)" || code=000
		[[ -n "${code}" ]] || code=000
		if [[ "${code}" == "200" ]]; then
			ok "configuration endpoint answers 200"
		else
			bad "configuration endpoint answered ${code}"
			problems=$((problems + 1))
		fi
	fi

	# Limits and performance
	local key bw_configured=0 tc_out shaping_state
	for key in PROXY_UPLOAD_LIMIT_MBIT PROXY_DOWNLOAD_LIMIT_MBIT TURN_UPLOAD_LIMIT_MBIT TURN_DOWNLOAD_LIMIT_MBIT; do
		local v
		v="$(limits_read "${key}")"
		if [[ "${v}" =~ ^[0-9]+$ ]] && ((10#${v} > 0)); then
			bw_configured=1
		fi
	done
	printf '  %-24s proxy %s/%s Mbps, TURN %s/%s Mbps (down/up per IP)\n' \
		"Bandwidth limits" \
		"$(limits_read PROXY_DOWNLOAD_LIMIT_MBIT)" "$(limits_read PROXY_UPLOAD_LIMIT_MBIT)" \
		"$(limits_read TURN_DOWNLOAD_LIMIT_MBIT)" "$(limits_read TURN_UPLOAD_LIMIT_MBIT)"
	printf '  %-24s %s/min per IP (burst %s), %s/min global (burst %s)\n' \
		"API rate limits" \
		"$(limits_read PER_IP_RATE_PER_MINUTE)" "$(limits_read PER_IP_BURST)" \
		"$(limits_read GLOBAL_RATE_PER_MINUTE)" "$(limits_read GLOBAL_BURST)"
	if ((bw_configured)); then
		shaping_state=""
		if [[ -x "${TC_SCRIPT}" ]]; then
			tc_out="$("${TC_SCRIPT}" status 2>&1)" || true
			shaping_state="$(printf '%s\n' "${tc_out}" | sed -n 's/^shaping=//p' | tail -1)"
		fi
		case "${shaping_state}" in
		active)
			ok "per-client-IP bandwidth limits are enforced"
			printf '%s\n' "${tc_out}" | sed -n 's/^interface=/        interface /p;s/^shaped_addresses=/        shaped addresses /p'
			if printf '%s\n' "${tc_out}" | grep -q '^rate_mismatch='; then
				bad "the active shaping rules do not carry the configured rates"
				problems=$((problems + 1))
			fi
			;;
		*)
			bad "bandwidth limits are configured but NOT enforced (shaping ${shaping_state:-unavailable})"
			info "the relay is running, but clients are not limited; run: ${TC_SCRIPT} apply"
			problems=$((problems + 1))
			;;
		esac
	else
		ok "bandwidth limits are disabled by configuration (0 = unlimited)"
	fi

	# API response time is what a profile load waits for.
	if [[ -n "$(api_url)" ]] && have curl; then
		local total=0 ok_samples=0 one
		for _ in 1 2 3 4 5; do
			one="$(curl -sS -o /dev/null --max-time 8 -w '%{time_total}' "$(api_url)" 2>/dev/null)" || continue
			[[ "${one}" =~ ^[0-9.]+$ ]] || continue
			total="$(awk -v a="${total}" -v b="${one}" 'BEGIN { printf "%.4f", a + b }')"
			ok_samples=$((ok_samples + 1))
		done
		if ((ok_samples > 0)); then
			local avg_ms
			avg_ms="$(awk -v t="${total}" -v n="${ok_samples}" 'BEGIN { printf "%.0f", t / n * 1000 }')"
			if ((avg_ms < 1000)); then
				ok "profile load takes ${avg_ms} ms on average"
			else
				bad "profile load takes ${avg_ms} ms on average: slower than a profile should wait"
				problems=$((problems + 1))
			fi
		fi
	fi
	if command -v journalctl >/dev/null 2>&1; then
		local limited_count
		limited_count="$(journalctl -u "${API_UNIT}" --since '-1 hour' --no-pager 2>/dev/null | grep -c 'rate limited' || true)"
		if [[ "${limited_count:-0}" != "0" ]]; then
			warn "${limited_count} API request(s) were rate limited in the last hour (per-IP burst is $(limits_read PER_IP_BURST))"
		fi
	fi

	# Certificate
	if [[ -r "${TLS_DIR}/fullchain.pem" ]]; then
		local days
		days="$(cert_days_left || echo 0)"
		if [[ "${days}" =~ ^[0-9]+$ ]] && ((days >= 7)); then
			ok "certificate valid for ${days} more days"
		else
			bad "certificate expires in ${days} days"
			problems=$((problems + 1))
		fi
	fi

	# Network Configuration API port, its listener and its firewall rule
	local api_p listen_addr state
	api_p="$(api_port)"
	listen_addr="$(api_listen_addr)"
	printf '  %-24s %s\n' "API port (configured)" "${api_p}"
	printf '  %-24s %s\n' "API listen address" "${listen_addr}"
	if [[ "${listen_addr##*:}" != "${api_p}" ]]; then
		bad "HTTPS_LISTEN (${listen_addr}) and NETWORK_CONFIG_PORT (${api_p}) disagree: configuration error"
		problems=$((problems + 1))
	fi
	if port_listening "${api_p}"; then
		ok "TCP ${api_p} is listening (network configuration endpoint)"
	elif port_free "${api_p}"; then
		warn "TCP ${api_p} is free but nothing is listening: the API did not start on the configured port"
		problems=$((problems + 1))
	else
		bad "TCP ${api_p} is in use by another process: port conflict"
		problems=$((problems + 1))
	fi
	state="$(firewall_api_state "${api_p}")"
	case "${state}" in
	allowed) ok "firewall allows TCP ${api_p}" ;;
	missing)
		bad "the firewall does not allow TCP ${api_p}"
		problems=$((problems + 1))
		;;
	*)
		dim "no active ufw/firewalld; allow TCP ${api_p} in your provider firewall"
		;;
	esac

	# General firewall presence for the other relay ports
	if have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
		local port missing=0
		for port in 80/tcp "$(url_port PROXY)/tcp" 3478/udp 5349/tcp; do
			ufw status | grep -q "${port%%/*}" || missing=1
		done
		if ((missing)); then
			warn "ufw is active but not all relay ports are allowed (see Network → firewall)"
		else
			ok "ufw allows the relay ports"
		fi
	fi

	say ""
	if ((problems == 0)); then
		ok "no problems found"
	else
		warn "${problems} problem(s) found — use Repair to fix what can be fixed automatically"
	fi

	if [[ -x "${LIB_DIR}/verify.sh" || -x "${PWD}/deploy/scripts/verify.sh" ]]; then
		say ""
		if confirm "Run the full verification suite now (about a minute)?"; then
			local script="${LIB_DIR}/verify.sh"
			[[ -x "${script}" ]] || script="${PWD}/deploy/scripts/verify.sh"
			say ""
			PISHCORD_RELAY_SKIP_RENEW=1 bash "${script}" || true
		fi
	fi
}

# --- Limits and performance -------------------------------------------------
# Every limit lives in a file the installer writes, so this section edits those
# files. Changes are staged in a pending copy, validated as a whole, backed up,
# written, applied and verified; a failure restores the previous configuration
# and restarts the services that were touched.

limits_pending_config() { printf '%s/config.env' "${LIMITS_PENDING}"; }
limits_pending_squid() { printf '%s/squid.conf' "${LIMITS_PENDING}"; }
limits_pending_turn() { printf '%s/turnserver.conf' "${LIMITS_PENDING}"; }

limits_default() {
	case "$1" in
	PROXY_UPLOAD_LIMIT_MBIT | PROXY_DOWNLOAD_LIMIT_MBIT) printf '8' ;;
	TURN_UPLOAD_LIMIT_MBIT | TURN_DOWNLOAD_LIMIT_MBIT) printf '16' ;;
	PER_IP_RATE_PER_MINUTE) printf '60' ;;
	PER_IP_BURST) printf '30' ;;
	GLOBAL_RATE_PER_MINUTE) printf '1200' ;;
	GLOBAL_BURST) printf '300' ;;
	TC_MAX_CLIENTS) printf '512' ;;
	TC_REFRESH_SECONDS) printf '5' ;;
	esac
}

limits_label() {
	case "$1" in
	PROXY_UPLOAD_LIMIT_MBIT) printf 'Proxy upload per client IP' ;;
	PROXY_DOWNLOAD_LIMIT_MBIT) printf 'Proxy download per client IP' ;;
	TURN_UPLOAD_LIMIT_MBIT) printf 'TURN upload per client IP' ;;
	TURN_DOWNLOAD_LIMIT_MBIT) printf 'TURN download per client IP' ;;
	PER_IP_RATE_PER_MINUTE) printf 'API requests per IP per minute' ;;
	PER_IP_BURST) printf 'API request burst per IP' ;;
	GLOBAL_RATE_PER_MINUTE) printf 'API requests per minute (global)' ;;
	GLOBAL_BURST) printf 'API request burst (global)' ;;
	TC_MAX_CLIENTS) printf 'Client addresses shaped per service' ;;
	TC_REFRESH_SECONDS) printf 'Seconds between shaping refreshes' ;;
	esac
}

limits_unit() {
	case "$1" in
	*_MBIT) printf ' Mbps' ;;
	*_RATE_PER_MINUTE) printf '/min' ;;
	TC_REFRESH_SECONDS) printf 's' ;;
	esac
}

limits_value_from() { # FILE KEY PENDING
	local file="$1" key="$2" source="$1"
	if [[ -n "${3:-}" && -r "$3" ]]; then
		source="$3"
	fi
	sed -n "s/^${key}=//p" "${source}" 2>/dev/null | tail -1
}

# limits_read prints one setting from the pending copy, falling back to the live
# configuration and then to the shipped default.
limits_read() {
	local key="$1" value=""
	value="$(limits_value_from "${CONFIG_FILE}" "${key}" "$(limits_pending_config)")"
	[[ -n "${value}" ]] || value="$(limits_default "${key}")"
	printf '%s' "${value}"
}

limits_set_pending() { # KEY VALUE
	local key="$1" value="$2"
	limits_set_file "$(limits_pending_config)" "${key}" "${value}"
}

limits_set_file() { # FILE KEY VALUE
	local file="$1" key="$2" value="$3"
	if grep -q "^${key}=" "${file}" 2>/dev/null; then
		sed -i "s|^${key}=.*|${key}=${value}|" "${file}"
	else
		printf '%s=%s\n' "${key}" "${value}" >>"${file}"
	fi
}

# limits_number_problem prints why VALUE is unusable and returns 0; returns 1
# when it is inside MIN..MAX.
limits_number_problem() { # LABEL VALUE MIN MAX
	local label="$1" value="$2" min="$3" max="$4"
	if [[ ! "${value}" =~ ^[0-9]{1,11}$ ]]; then
		printf '%s must be a whole number, got %q' "${label}" "${value}"
		return 0
	fi
	if ((10#${value} < min || 10#${value} > max)); then
		printf '%s must be between %d and %d, got %s' "${label}" "${min}" "${max}" "${value}"
		return 0
	fi
	return 1
}

limits_stage() {
	if [[ ! -d "${LIMITS_PENDING}" ]]; then
		install -d -m 0700 -o root -g root "${LIMITS_PENDING}" 2>/dev/null || mkdir -p "${LIMITS_PENDING}" || return 1
	fi
	local file
	for file in config.env squid.conf turnserver.conf; do
		[[ -r "${LIMITS_PENDING}/${file}" ]] && continue
		if [[ -r "${ETC_DIR}/${file}" ]]; then
			cp -p "${ETC_DIR}/${file}" "${LIMITS_PENDING}/${file}"
		fi
	done
}

limits_discard() { rm -rf "${LIMITS_PENDING}"; }

limits_squid_connections() {
	local source="${SQUID_CONF}"
	[[ -r "$(limits_pending_squid)" ]] && source="$(limits_pending_squid)"
	sed -n 's/^[[:space:]]*client_ip_max_connections[[:space:]]\{1,\}\([0-9][0-9]*\).*/\1/p' "${source}" 2>/dev/null | tail -1
}

limits_turn_value() { # KEY
	local source="${TURNSERVER_CONF}"
	[[ -r "$(limits_pending_turn)" ]] && source="$(limits_pending_turn)"
	sed -n "s/^${1}=//p" "${source}" 2>/dev/null | tail -1
}

limits_shaping_summary() {
	if [[ -x "${TC_SCRIPT}" ]]; then
		local out
		out="$("${TC_SCRIPT}" status 2>/dev/null || true)"
		printf '%s\n' "${out}" | sed -n 's/^shaping=/    shaping status       /p;s/^interface=/    interface            /p;s/^egress_qdisc=/    egress qdisc         /p;s/^ingress_qdisc=/    ingress qdisc        /p;s/^shaped_addresses=/    shaped addresses     /p'
	else
		dim "traffic-shaping helper not installed (${TC_SCRIPT})"
	fi
}

limits_show() {
	heading "Limits and performance"
	local key
	say "  Bandwidth limits are per client IP, not per connection; 0 means unlimited."
	say "  Proxy and TURN are accounted separately."
	say ""
	say "  Bandwidth (Mbit/s)"
	for key in PROXY_UPLOAD_LIMIT_MBIT PROXY_DOWNLOAD_LIMIT_MBIT TURN_UPLOAD_LIMIT_MBIT TURN_DOWNLOAD_LIMIT_MBIT; do
		printf '    %-38s %s\n' "$(limits_label "${key}")" "$(limits_read "${key}")$(limits_unit "${key}")"
	done
	say ""
	say "  API request limits"
	for key in PER_IP_RATE_PER_MINUTE PER_IP_BURST GLOBAL_RATE_PER_MINUTE GLOBAL_BURST; do
		printf '    %-38s %s\n' "$(limits_label "${key}")" "$(limits_read "${key}")$(limits_unit "${key}")"
	done
	say ""
	say "  Proxy and TURN"
	printf '    %-38s %s\n' "Concurrent proxy connections per IP" "$(limits_squid_connections)"
	printf '    %-38s %s\n' "TURN allocations per credential" "$(limits_turn_value user-quota)"
	printf '    %-38s %s\n' "TURN allocations in total" "$(limits_turn_value total-quota)"
	printf '    %-38s %s\n' "TURN per-session ceiling (bytes/s)" "$(limits_turn_value max-bps)"
	printf '    %-38s %s\n' "TURN relay capacity (bytes/s)" "$(limits_turn_value bps-capacity)${C_DIM} (0 = no ceiling)${C_RESET}"
	say ""
	say "  Traffic shaping"
	printf '    %-38s %s\n' "$(limits_label TC_MAX_CLIENTS)" "$(limits_read TC_MAX_CLIENTS)"
	printf '    %-38s %s\n' "$(limits_label TC_REFRESH_SECONDS)" "$(limits_read TC_REFRESH_SECONDS)s"
	limits_shaping_summary
	if [[ -d "${LIMITS_PENDING}" ]]; then
		say ""
		warn "unapplied changes are staged; choose Apply staged changes to activate them"
	fi
}

limits_prompt() { # KEY MIN MAX
	local key="$1" min="$2" max="$3" current answer reason
	current="$(limits_read "${key}")"
	while true; do
		printf '  %s [%s]: ' "$(limits_label "${key}")" "${current}"
		read -r answer || return 1
		answer="${answer:-${current}}"
		answer="${answer//[[:space:]]/}"
		if reason="$(limits_number_problem "$(limits_label "${key}")" "${answer}" "${min}" "${max}")"; then
			warn "${reason}"
			continue
		fi
		limits_set_pending "${key}" "$((10#${answer}))"
		ok "$(limits_label "${key}") set to $((10#${answer}))$(limits_unit "${key}")"
		return 0
	done
}

limits_edit_api() {
	limits_prompt PER_IP_RATE_PER_MINUTE 1 1000000 || return 0
	limits_prompt PER_IP_BURST 1 1000000 || return 0
	limits_prompt GLOBAL_RATE_PER_MINUTE 1 1000000 || return 0
	limits_prompt GLOBAL_BURST 1 1000000 || return 0
}

limits_edit_connections() {
	local current answer reason max
	max="$(sed -n 's/^max_filedescriptors[[:space:]]\{1,\}\([0-9][0-9]*\).*/\1/p' "${SQUID_CONF}" 2>/dev/null | tail -1)"
	max="${max:-8192}"
	current="$(limits_squid_connections)"
	current="${current:-100}"
	limits_stage
	while true; do
		printf '  Concurrent proxy connections per client IP [%s]: ' "${current}"
		read -r answer || return 0
		answer="${answer:-${current}}"
		answer="${answer//[[:space:]]/}"
		if reason="$(limits_number_problem "connections per client IP" "${answer}" 1 "${max}")"; then
			warn "${reason} (max_filedescriptors is ${max})"
			continue
		fi
		limits_set_file "$(limits_pending_squid)" client_ip_max_connections "$((10#${answer}))"
		ok "each client IP may hold $((10#${answer})) concurrent proxy connections"
		return 0
	done
}

limits_edit_turn() {
	local key current answer reason user total
	limits_stage
	for key in user-quota total-quota; do
		current="$(limits_turn_value "${key}")"
		current="${current:-12}"
		while true; do
			printf '  %s [%s]: ' "${key}" "${current}"
			read -r answer || return 0
			answer="${answer:-${current}}"
			answer="${answer//[[:space:]]/}"
			if reason="$(limits_number_problem "${key}" "${answer}" 1 100000)"; then
				warn "${reason}"
				continue
			fi
			limits_set_file "$(limits_pending_turn)" "${key}" "$((10#${answer}))"
			ok "${key} set to $((10#${answer}))"
			break
		done
	done
	user="$(limits_turn_value user-quota)"
	total="$(limits_turn_value total-quota)"
	if [[ "${user}" =~ ^[0-9]+$ && "${total}" =~ ^[0-9]+$ ]] && ((total < user)); then
		warn "total-quota (${total}) is below user-quota (${user}); allocations may be refused"
	fi
	for key in max-bps bps-capacity; do
		current="$(limits_turn_value "${key}")"
		if [[ "${key}" == "max-bps" ]]; then
			current="${current:-8000000}"
		else
			current="${current:-0}"
		fi
		local minimum=1000
		# bps-capacity=0 means "no reservation ceiling" in coturn.
		[[ "${key}" == "bps-capacity" ]] && minimum=0
		while true; do
			printf '  %s (bytes/s) [%s]: ' "${key}" "${current}"
			read -r answer || return 0
			answer="${answer:-${current}}"
			answer="${answer//[[:space:]]/}"
			if reason="$(limits_number_problem "${key}" "${answer}" "${minimum}" 10000000000)"; then
				warn "${reason}"
				continue
			fi
			limits_set_file "$(limits_pending_turn)" "${key}" "$((10#${answer}))"
			ok "${key} set to $((10#${answer})) bytes/s"
			break
		done
	done
}

limits_validate() {
	local problems=0 key value reason min max connections user total bps cap
	local -A ranges=(
		[PROXY_UPLOAD_LIMIT_MBIT]="0 100000"
		[PROXY_DOWNLOAD_LIMIT_MBIT]="0 100000"
		[TURN_UPLOAD_LIMIT_MBIT]="0 100000"
		[TURN_DOWNLOAD_LIMIT_MBIT]="0 100000"
		[PER_IP_RATE_PER_MINUTE]="1 1000000"
		[PER_IP_BURST]="1 1000000"
		[GLOBAL_RATE_PER_MINUTE]="1 1000000"
		[GLOBAL_BURST]="1 1000000"
		[TC_MAX_CLIENTS]="1 2047"
		[TC_REFRESH_SECONDS]="1 60"
	)
	for key in "${LIMIT_KEYS[@]}"; do
		value="$(limits_read "${key}")"
		read -r min max <<<"${ranges[${key}]}"
		if reason="$(limits_number_problem "$(limits_label "${key}")" "${value}" "${min}" "${max}")"; then
			bad "${reason}"
			problems=$((problems + 1))
		fi
	done
	connections="$(limits_squid_connections)"
	if [[ -z "${connections}" ]]; then
		bad "squid.conf has no client_ip_max_connections line"
		problems=$((problems + 1))
	fi
	user="$(limits_turn_value user-quota)"
	total="$(limits_turn_value total-quota)"
	bps="$(limits_turn_value max-bps)"
	cap="$(limits_turn_value bps-capacity)"
	for pair in "user-quota:${user}:1:100000" "total-quota:${total}:1:100000" "max-bps:${bps}:1000:10000000000" "bps-capacity:${cap}:0:10000000000"; do
		IFS=':' read -r key value min max <<<"${pair}"
		if reason="$(limits_number_problem "${key}" "${value}" "${min}" "${max}")"; then
			bad "${reason}"
			problems=$((problems + 1))
		fi
	done
	if [[ "${user}" =~ ^[0-9]+$ && "${total}" =~ ^[0-9]+$ ]] && ((total < user)); then
		bad "total-quota (${total}) must be at least user-quota (${user})"
		problems=$((problems + 1))
	fi
	# coturn reserves max-bps for every allocation, so a capacity below that
	# rejects allocations with error 486. 0 means no reservation ceiling at all.
	if [[ "${bps}" =~ ^[0-9]+$ && "${cap}" =~ ^[0-9]+$ ]] && ((cap > 0 && cap < bps)); then
		bad "bps-capacity (${cap}) must be at least max-bps (${bps}) or 0 for no ceiling; coturn would refuse allocations"
		problems=$((problems + 1))
	fi
	((problems == 0))
}

limits_restore_from() { # DIR
	local dir="$1" file
	for file in config.env squid.conf turnserver.conf; do
		[[ -r "${dir}/${file}" ]] && cp -p "${dir}/${file}" "${ETC_DIR}/${file}"
	done
}

# limits_apply writes the staged configuration, applies it and verifies it. Any
# failure restores the previous files and restarts what was restarted.
limits_apply() {
	need_root
	require_install
	if [[ ! -d "${LIMITS_PENDING}" ]]; then
		info "no staged changes; nothing to apply"
		return 0
	fi
	if ! limits_validate; then
		bad "the staged configuration is not valid; nothing was changed"
		return 1
	fi
	if [[ -r "$(limits_pending_squid)" ]]; then
		if ! "${SQUID_BIN}" -k parse -f "$(limits_pending_squid)" >/dev/null 2>&1; then
			bad "Squid rejected the new configuration; nothing was changed"
			"${SQUID_BIN}" -k parse -f "$(limits_pending_squid)" 2>&1 | tail -5 | sed 's/^/        /'
			return 1
		fi
	fi

	local stamp backup file failed=0 config_changed=0 squid_changed=0 turn_changed=0
	stamp="$(date -u +%Y%m%dT%H%M%SZ)"
	backup="${LIMITS_BACKUP_ROOT}/limits-${stamp}"
	install -d -m 0700 -o root -g root "${backup}"
	for file in config.env squid.conf turnserver.conf; do
		[[ -r "${ETC_DIR}/${file}" ]] && cp -p "${ETC_DIR}/${file}" "${backup}/${file}"
	done
	info "backup written to ${backup}"

	if [[ -r "$(limits_pending_config)" ]] && ! cmp -s "$(limits_pending_config)" "${CONFIG_FILE}"; then
		config_changed=1
	fi
	if [[ -r "$(limits_pending_squid)" ]] && ! cmp -s "$(limits_pending_squid)" "${SQUID_CONF}"; then
		squid_changed=1
	fi
	if [[ -r "$(limits_pending_turn)" ]] && ! cmp -s "$(limits_pending_turn)" "${TURNSERVER_CONF}"; then
		turn_changed=1
	fi

	((config_changed)) && cp -p "$(limits_pending_config)" "${CONFIG_FILE}"
	((squid_changed)) && cp -p "$(limits_pending_squid)" "${SQUID_CONF}"
	((turn_changed)) && cp -p "$(limits_pending_turn)" "${TURNSERVER_CONF}"

	if ((config_changed)) && [[ -x "${TC_SCRIPT}" ]]; then
		"${TC_SCRIPT}" apply >/dev/null 2>&1 || {
			bad "the new bandwidth limits could not be applied"
			failed=1
		}
	fi
	if ((squid_changed)); then
		systemctl reload "${SQUID_UNIT}" >/dev/null 2>&1 || systemctl restart "${SQUID_UNIT}" >/dev/null 2>&1 || failed=1
	fi
	if ((turn_changed)); then
		systemctl restart "${COTURN_UNIT}" >/dev/null 2>&1 || failed=1
	fi
	if ((config_changed)); then
		systemctl restart "${API_UNIT}" >/dev/null 2>&1 || failed=1
	fi

	if ((failed == 0)); then
		sleep 1
		local u
		for u in "${UNITS[@]}"; do
			if [[ "${u}" == "${SQUID_UNIT}" ]] && ((squid_changed == 0)); then
				continue
			fi
			if [[ "${u}" == "${COTURN_UNIT}" ]] && ((turn_changed == 0)); then
				continue
			fi
			if [[ "${u}" == "${API_UNIT}" ]] && ((config_changed == 0)); then
				continue
			fi
			if [[ "$(unit_state "${u}")" != "active" ]]; then
				bad "${u} did not stay running after applying the new limits"
				failed=1
			fi
		done
	fi
	if ((failed == 0)) && ((config_changed)) && [[ -x "${TC_SCRIPT}" ]]; then
		if ! "${TC_SCRIPT}" status >/dev/null 2>&1; then
			bad "the shaper is not enforcing the new bandwidth limits"
			"${TC_SCRIPT}" status 2>&1 | sed 's/^/        /' || true
			failed=1
		fi
	fi

	if ((failed)); then
		limits_restore_from "${backup}"
		warn "restored the previous configuration from ${backup}"
		if ((squid_changed)); then
			systemctl reload "${SQUID_UNIT}" >/dev/null 2>&1 || systemctl restart "${SQUID_UNIT}" >/dev/null 2>&1 || true
		fi
		if ((turn_changed)); then
			systemctl restart "${COTURN_UNIT}" >/dev/null 2>&1 || true
		fi
		if ((config_changed)); then
			systemctl restart "${API_UNIT}" >/dev/null 2>&1 || true
			if [[ -x "${TC_SCRIPT}" ]]; then
				"${TC_SCRIPT}" apply >/dev/null 2>&1 || true
			fi
		fi
		bad "the new limits were not applied; the previous configuration is back in place"
		return 1
	fi

	limits_discard
	ok "limits applied and verified"
	return 0
}

limits_menu() {
	need_root
	require_install
	while true; do
		limits_show
		say ""
		local -a items=(
			"Proxy bandwidth|download and upload per client IP"
			"TURN bandwidth|download and upload per client IP"
			"API request limits|per-client-IP and global token buckets"
			"Proxy connections|concurrent connections per client IP"
			"TURN quotas|allocations per credential, total and session"
			"Disable bandwidth limits|stage 0 in all four directions"
			"Apply staged changes|validate, write, restart and verify"
			"Discard staged changes|drop the pending copy"
		)
		menu_select "Limits and performance" "${items[@]}" || return 0
		((MENU_SEL >= 0)) || return 0
		local key
		case "${MENU_SEL}" in
		0)
			limits_stage
			limits_prompt PROXY_UPLOAD_LIMIT_MBIT 0 100000 || :
			limits_prompt PROXY_DOWNLOAD_LIMIT_MBIT 0 100000 || :
			;;
		1)
			limits_stage
			limits_prompt TURN_UPLOAD_LIMIT_MBIT 0 100000 || :
			limits_prompt TURN_DOWNLOAD_LIMIT_MBIT 0 100000 || :
			;;
		2) limits_stage && limits_edit_api ;;
		3) limits_edit_connections ;;
		4) limits_edit_turn ;;
		5)
			limits_stage
			for key in PROXY_UPLOAD_LIMIT_MBIT PROXY_DOWNLOAD_LIMIT_MBIT TURN_UPLOAD_LIMIT_MBIT TURN_DOWNLOAD_LIMIT_MBIT; do
				limits_set_pending "${key}" 0
			done
			warn "all four bandwidth limits are staged as 0; choose Apply staged changes to remove the shaping rules"
			;;
		6) limits_apply || : ;;
		7)
			if [[ -d "${LIMITS_PENDING}" ]] && confirm "Discard the staged changes?"; then
				limits_discard
				ok "staged changes discarded"
			fi
			;;
		esac
		pause
	done
}

# --- Update -----------------------------------------------------------------
# Updates download the published release archive for this architecture and
# verify it against checksums.txt. Only the two executables are replaced:
# configuration, certificates, policies and runtime data are never touched.
release_arch() {
	case "${1:-$(uname -m)}" in
	x86_64 | amd64) printf 'amd64' ;;
	aarch64 | arm64) printf 'arm64' ;;
	*) return 1 ;;
	esac
}

release_api_url() {
	printf '%s' "${PISHCORD_RELAY_LATEST_API:-https://api.github.com/repos/${REPO_SLUG}/releases/latest}"
}

release_download_base() {
	printf '%s' "${PISHCORD_RELAY_RELEASE_BASE_URL:-https://github.com/${REPO_SLUG}/releases/download}"
}

# release_fetch URL DEST accepts HTTPS, plus file:// and loopback HTTP for tests.
release_fetch() {
	local url="$1" dest="$2"
	case "${url}" in
	https://*)
		curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
			--max-time 180 --retry 2 --retry-delay 2 -o "${dest}" "${url}"
		;;
	file://* | http://127.0.0.1:* | http://localhost:*)
		curl -fsSL --max-time 180 -o "${dest}" "${url}"
		;;
	*)
		return 1
		;;
	esac
}

normalize_release_version() {
	local v="$1"
	[[ -n "${v}" && "${v}" != latest ]] || return 1
	[[ "${v}" == v* ]] || v="v${v}"
	[[ "${v}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	printf '%s' "${v}"
}

release_latest_tag() {
	local json tag
	json="$(mktemp)"
	if ! release_fetch "$(release_api_url)" "${json}"; then
		rm -f "${json}"
		return 1
	fi
	if have jq; then
		tag="$(jq -r '.tag_name // empty' "${json}" 2>/dev/null || true)"
	else
		tag="$(python3 - "${json}" <<'PY' 2>/dev/null || true
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("tag_name", ""))
except Exception:
    pass
PY
)"
	fi
	rm -f "${json}"
	normalize_release_version "${tag}"
}

installed_release_version() {
	local v
	v="$(info_value RELEASE_VERSION)"
	if [[ -z "${v}" || "${v}" == "unknown" ]] && [[ -x "${BIN}" ]]; then
		v="$("${BIN}" -version 2>/dev/null | awk '{print $2}' || true)"
	fi
	printf '%s' "${v:-unknown}"
}

record_release_version() { # VERSION ARCH
	[[ -r "${INFO_FILE}" ]] || return 0
	local tmp
	tmp="$(mktemp)" || return 0
	awk -v v="$1" -v a="$2" '
		/^RELEASE_VERSION=/ { print "RELEASE_VERSION=" v; seen = 1; next }
		/^RELEASE_ARCH=/ { print "RELEASE_ARCH=" a; seen_arch = 1; next }
		{ print }
		END {
			if (!seen) print "RELEASE_VERSION=" v
			if (!seen_arch) print "RELEASE_ARCH=" a
		}' "${INFO_FILE}" >"${tmp}" || {
		rm -f "${tmp}"
		return 0
	}
	mv "${tmp}" "${INFO_FILE}"
}

# release_download_archive TAG DIR downloads, verifies and extracts an archive.
# On success RELEASE_UNPACK and RELEASE_ASSET describe it. On failure every
# installed file is untouched.
release_download_archive() {
	local tag="$1" dir="$2" arch asset base checksums file magic
	arch="$(release_arch "$(uname -m)")" || {
		bad "unsupported architecture '$(uname -m)': releases exist for linux/amd64 and linux/arm64"
		return 1
	}
	asset="pishcord-relay_linux_${arch}.tar.gz"
	base="$(release_download_base)"
	base="${base%/}"
	mkdir -p "${dir}"
	dim "downloading ${base}/${tag}/${asset}"
	if ! release_fetch "${base}/${tag}/${asset}" "${dir}/${asset}"; then
		bad "cannot download ${asset}; the installed binaries were not changed"
		return 1
	fi
	if ! release_fetch "${base}/${tag}/checksums.txt" "${dir}/checksums.txt"; then
		bad "cannot download checksums.txt; refusing to install unverified binaries"
		return 1
	fi
	checksums="${dir}/checksums.txt"
	if ! grep -qE "^[0-9a-fA-F]{64}[[:space:]]+\*?${asset}$" "${checksums}"; then
		bad "checksums.txt has no SHA256 entry for ${asset}; refusing to install unverified binaries"
		return 1
	fi
	if ! (cd "${dir}" && sha256sum -c --ignore-missing checksums.txt >/dev/null); then
		bad "SHA256 verification failed for ${asset}; the installed binaries were not changed"
		return 1
	fi
	ok "SHA256 verified ${asset}"
	mkdir -p "${dir}/unpacked"
	if ! tar -xzf "${dir}/${asset}" -C "${dir}/unpacked" --no-same-owner; then
		bad "cannot extract ${asset}; the installed binaries were not changed"
		return 1
	fi
	for file in pishcord-relayd pishcord-relay; do
		if [[ ! -f "${dir}/unpacked/${file}" || -L "${dir}/unpacked/${file}" ]]; then
			bad "${asset} does not contain a regular ${file} file"
			return 1
		fi
		magic="$(od -An -tx1 -N4 "${dir}/unpacked/${file}" | tr -d ' \n')"
		if [[ "${magic}" != "7f454c46" ]]; then
			bad "${asset} contains ${file} that is not a Linux executable"
			return 1
		fi
	done
	if [[ "${arch}" == "$(release_arch "$(uname -m)")" ]]; then
		if ! "${dir}/unpacked/pishcord-relayd" -version 2>/dev/null | grep -Fq " ${tag} "; then
			bad "the downloaded pishcord-relayd does not report ${tag}; refusing a mismatched release"
			return 1
		fi
	fi
	RELEASE_UNPACK="${dir}/unpacked"
	RELEASE_ASSET="${asset}"
	dim "extracted ${RELEASE_ASSET}"
}

update_menu() {
	need_root
	require_install
	heading "Update Pishcord-relay"

	local current latest requested target arch dir backup
	current="$(installed_release_version)"
	latest="$(release_latest_tag 2>/dev/null || true)"
	arch="$(release_arch "$(uname -m)" || true)"
	[[ -n "${arch}" ]] ||
		die "unsupported architecture '$(uname -m)': releases exist for linux/amd64 and linux/arm64"

	panel_open "Release"
	panel_kv "Installed" "${current}"
	panel_kv "Architecture" "linux/${arch}"
	panel_kv "Latest" "${latest:-unavailable}"
	panel_close
	say ""
	printf '  Version to install [%s]: ' "${latest:-vX.Y.Z}"
	read -r requested || die "cancelled"
	if [[ -n "${requested}" ]]; then
		target="$(normalize_release_version "${requested}")" ||
			die "'${requested}' is not a semantic version tag (expected vX.Y.Z)"
	elif [[ -n "${latest}" ]]; then
		target="${latest}"
	else
		die "cannot determine the latest release; enter a version such as v1.1.0"
	fi

	if [[ "${target}" == "${current}" ]] &&
		! confirm "${current} is already installed. Reinstall it anyway?"; then
		return 0
	fi

	say ""
	say "  This will:"
	info "download pishcord-relay_linux_${arch}.tar.gz for ${target}"
	info "verify it against the release's checksums.txt"
	info "back up the current executables"
	info "replace ${BIN} and ${CONSOLE_BIN}, then restart ${API_UNIT}"
	info "keep configuration, certificates, policies and runtime data unchanged"
	info "restore the previous executables if the service does not come back"
	say ""
	confirm "Install ${target}?" || die "cancelled; nothing was changed"

	dir="$(mktemp -d "${TMPDIR:-/tmp}/pishcord-relay-update.XXXXXX")"
	# shellcheck disable=SC2064
	trap "rm -rf -- '${dir}'" RETURN
	if ! release_download_archive "${target}" "${dir}"; then
		trap - RETURN
		rm -rf -- "${dir}"
		return 1
	fi

	backup="$(policy_backup_dir)/binaries-$(date +%Y%m%d-%H%M%S)"
	mkdir -p "${backup}"
	chmod 0700 "${backup}"
	[[ -e "${BIN}" ]] && cp -a "${BIN}" "${backup}/"
	[[ -e "${CONSOLE_BIN}" ]] && cp -a "${CONSOLE_BIN}" "${backup}/"
	ok "current executables backed up to ${backup}"

	rollback_update() {
		local restored=0
		if [[ -f "${backup}/pishcord-relayd" ]]; then
			install -m 0755 "${backup}/pishcord-relayd" "${BIN}"
			restored=1
		fi
		if [[ -f "${backup}/pishcord-relay" ]]; then
			install -m 0755 "${backup}/pishcord-relay" "${CONSOLE_BIN}"
			restored=1
		fi
		((restored)) || return 1
		systemctl restart "${API_UNIT}" >/dev/null 2>&1 || true
		if api_reachable "$(api_port)"; then
			ok "rolled back to the previous executables; the API is answering again"
		else
			bad "rolled back, but the API is not answering; check journalctl -u ${API_UNIT}"
		fi
	}

	install -m 0755 "${RELEASE_UNPACK}/pishcord-relayd" "${BIN}.new" || {
		rollback_update
		die "cannot stage the new daemon; the previous executables were kept"
	}
	install -m 0755 "${RELEASE_UNPACK}/pishcord-relay" "${CONSOLE_BIN}.new" || {
		rm -f "${BIN}.new"
		rollback_update
		die "cannot stage the new console; the previous executables were kept"
	}
	mv -f "${BIN}.new" "${BIN}"
	mv -f "${CONSOLE_BIN}.new" "${CONSOLE_BIN}"

	if unit_exists "${API_UNIT}"; then
		info "restarting ${API_UNIT}"
		systemctl restart "${API_UNIT}" || true
	else
		warn "${API_UNIT} is not installed; start the daemon yourself"
	fi

	local ready=0 i
	for i in $(seq 1 15); do
		if ! unit_exists "${API_UNIT}" || systemctl is-active --quiet "${API_UNIT}"; then
			if api_reachable "$(api_port)"; then
				ready=1
				break
			fi
		fi
		sleep 1
	done

	if [[ ${ready} -eq 0 ]]; then
		bad "${target} did not start cleanly"
		journalctl -u "${API_UNIT}" -n 20 --no-pager 2>/dev/null | sed 's/^/  /' || true
		rollback_update
		trap - RETURN
		rm -rf -- "${dir}"
		return 1
	fi

	record_release_version "${target}" "${arch}"
	ok "updated ${current} -> ${target} (linux/${arch}); the API is answering"
	info "configuration, certificates and policies were not touched"
	trap - RETURN
	rm -rf -- "${dir}"
}

# --- Repair -----------------------------------------------------------------
repair_menu() {
	need_root
	require_install
	heading "Repair"
	say "  Only the checks that fail below are repaired."

	local fixed=0
	# Directories
	local dir
	for dir in "${ETC_DIR}" "${TLS_DIR}" "${LOG_DIR}"; do
		if [[ ! -d "${dir}" ]]; then
			if confirm "${dir} is missing. Create it?" yes; then
				mkdir -p "${dir}"
				ok "created ${dir}"
				fixed=1
			fi
		fi
	done

	# Permissions
	if [[ -e "${CONFIG_FILE}" ]]; then
		local mode
		mode="$(stat -c '%a' "${CONFIG_FILE}")"
		if (( (8#${mode} & 8#007) != 0 )); then
			if confirm "${CONFIG_FILE} is mode ${mode}. Restrict it to 0640?" yes; then
				chmod 0640 "${CONFIG_FILE}"
				ok "fixed permissions on ${CONFIG_FILE}"
				fixed=1
			fi
		fi
	fi
	if [[ -e "${TLS_DIR}/privkey.pem" ]]; then
		local keymode
		keymode="$(stat -c '%a' "${TLS_DIR}/privkey.pem")"
		if (( (8#${keymode} & 8#007) != 0 )); then
			if confirm "${TLS_DIR}/privkey.pem is mode ${keymode}. Restrict it to 0640?" yes; then
				chown root:pishcord-relay "${TLS_DIR}/privkey.pem" 2>/dev/null || true
				chmod 0640 "${TLS_DIR}/privkey.pem"
				ok "fixed permissions on the private key"
				fixed=1
			fi
		fi
	fi

	# Policy
	if ! "${BIN}" -config "${CONFIG_FILE}" -policy-check >/dev/null 2>&1; then
		say ""
		warn "the destination policy does not validate"
		policy_check
	fi

	# Services
	local u state
	for u in "${UNITS[@]}"; do
		state="$(unit_state "${u}")"
		if [[ "${state}" != "active" ]] && unit_exists "${u}"; then
			if confirm "${u} is ${state}. Restart it?" yes; then
				if systemctl restart "${u}"; then
					sleep 1
					ok "${u} is now $(unit_state "${u}")"
					fixed=1
				else
					bad "${u} still failing; recent log:"
					journalctl -u "${u}" -n 15 --no-pager 2>/dev/null | sed 's/^/  /' || true
				fi
			fi
		fi
	done

	# The renewal timer must have a future execution, not just be active: a
	# timer started with OnBootSec=/OnUnitActiveSec= stays "active (elapsed)"
	# after a restart and silently stops automatic renewal.
	local renew_problem
	if renew_problem="$(renew_timer_problem)"; then
		say ""
		warn "${renew_problem}"
		if confirm "Reschedule the renewal timer?" yes; then
			if renew_timer_repair; then
				fixed=1
			else
				warn "re-run the installer to replace the timer unit file"
			fi
		fi
	fi

	# Units missing entirely: offer a full re-install with the saved settings.
	local missing=0
	for u in "${UNITS[@]}"; do
		unit_exists "${u}" || missing=1
	done
	if ((missing)); then
		say ""
		warn "one or more systemd units are missing"
		if confirm "Re-run the installer to recreate them (keeps configuration and certificates)?" yes; then
			local -a args=(--yes)
			local mode host ip
			mode="$(info_value MODE)"
			host="$(info_value PUBLIC_HOST)"
			ip="$(info_value PUBLIC_IP)"
			[[ -n "${mode}" ]] && args+=(--mode "${mode}")
			[[ -n "${host}" && "${mode}" == "domain" ]] && args+=(--domain "${host}")
			[[ -n "${ip}" ]] && args+=(--ip "${ip}")
			local installer="${LIB_DIR}/bootstrap.sh"
			[[ -f "${installer}" ]] || installer="${PWD}/deploy/install.sh"
			[[ -f "${installer}" ]] || die "the installer is not available; re-run the one-line installer from the README"
			bash "${installer}" "${args[@]}" && fixed=1
		fi
	fi

	say ""
	if ((fixed)); then
		ok "repair finished"
	else
		info "nothing needed changing"
	fi
}

# --- Uninstall --------------------------------------------------------------
uninstall_menu() {
	need_root
	heading "Uninstall Pishcord-relay"
	local script="${LIB_DIR}/uninstall.sh"
	[[ -f "${script}" ]] || script="${PWD}/uninstall.sh"
	if [[ ! -f "${script}" ]]; then
		die "the uninstaller was not found; re-download it from the repository README"
	fi
	bash "${script}"
}

# --- Interactive menu -------------------------------------------------------
# The console opens on one compact status line and one menu. Entries are chosen
# with the arrow keys, j/k, a digit or Enter, and q leaves a menu. Every entry
# is also a subcommand, so a script never has to drive this screen.
console_status() {
	local u name days next
	if ! installed; then
		printf '  %s%s Pishcord-relay is not installed%s\n' "${C_YELLOW}" "${G_WARN}" "${C_RESET}"
		return 0
	fi
	printf '  '
	for u in "${UNITS[@]}"; do
		name="${u#pishcord-relay-}"
		printf '%s %s%s%s   ' "$(badge "$(unit_state "${u}")")" "${C_DIM}" "${name%.service}" "${C_RESET}"
	done
	printf '\n  '
	days="$(cert_days_left 2>/dev/null || true)"
	if [[ "${days}" =~ ^-?[0-9]+$ ]]; then
		printf '%scertificate%s %s left' "${C_DIM}" "${C_RESET}" "$(day_count "${days}")"
	else
		printf '%scertificate%s unavailable' "${C_DIM}" "${C_RESET}"
	fi
	if ! renew_timer_problem >/dev/null; then
		next="$(renew_timer_next_elapse 2>/dev/null || true)"
		[[ -n "${next}" ]] && printf '   %srenewal check%s %s' "${C_DIM}" "${C_RESET}" "${next}"
	else
		printf '   %srenewal timer is not scheduled%s' "${C_RED}" "${C_RESET}"
	fi
	printf '\n'
}

menu() {
	local -a items=(
		"Dashboard|relay state, endpoints, certificate and resources"
		"Services|start, stop, restart, logs and unit checks"
		"Network|addresses, the API port and the firewall"
		"Domain policy|destinations the proxy may reach"
		"Certificates|certificate, deployment and automatic renewal"
		"Limits & performance|bandwidth, request rate and quotas"
		"Diagnostics|health checks and the verification suite"
		"Update|install another release"
		"Repair|fix permissions, units and the renewal timer"
		"Uninstall|remove Pishcord-relay"
		"Exit|leave the console"
	)
	while true; do
		printf '\n'
		console_status
		say ""
		menu_select "Menu" "${items[@]}" || return 0
		((MENU_SEL >= 0)) || return 0
		case "${MENU_SEL}" in
		0) dashboard ;;
		1) service_menu ;;
		2) network_menu ;;
		3) policy_menu ;;
		4) cert_menu ;;
		5) limits_menu ;;
		6) diagnostics ;;
		7) update_menu ;;
		8) repair_menu ;;
		9) uninstall_menu ;;
		10) return 0 ;;
		esac
		pause
	done
}

policy_menu() {
	# policy_show prints the heading; a second one here would print it twice
	policy_show
	say ""
	local -a items=(
		"Add a destination|allow one more host and its ports"
		"Remove a destination|stop allowing a host"
		"Validate|check both files and the Squid configuration"
		"Apply|write the ACLs and reload Squid"
	)
	menu_select "Domain policy" "${items[@]}" || return 0
	((MENU_SEL >= 0)) || return 0
	case "${MENU_SEL}" in
	0) policy_add ;;
	1) policy_remove ;;
	2) policy_check ;;
	3) policy_apply ;;
	esac
}

cert_menu() {
	cert_status
	say ""
	local -a items=(
		"Renew now|request a certificate if one is due"
		"Re-check renewal|re-read the certificate, timer and deploy state"
		"Renewal timer|systemd schedule and last result"
		"Renewal logs|the last 60 journal entries of the renewal service"
	)
	menu_select "Certificate actions" "${items[@]}" || return 0
	((MENU_SEL >= 0)) || return 0
	case "${MENU_SEL}" in
	0) cert_renew ;;
	1) cert_health || true ;;
	2) systemctl list-timers --all "${RENEW_TIMER}" --no-pager 2>/dev/null | sed 's/^/  /' || warn "timer not installed" ;;
	3) journalctl -u "${RENEW_SERVICE}" -n 60 --no-pager 2>/dev/null | sed 's/^/  /' || warn "no renewal service in the journal" ;;
	esac
}

firewall_info() {
	heading "Firewall"
	local missing=0 port api_p
	api_p="$(api_port)"
	if have ufw; then
		ufw status verbose 2>/dev/null | sed 's/^/  /' || true
	fi
	if have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
		for port in 80 "$(url_port PROXY)" "${api_p}" 3478 5349; do
			if ! ufw status | grep -qE "(^|[^0-9])${port}([/ ]|$)"; then
				warn "port ${port} does not appear in the ufw rules"
				missing=1
			fi
		done
		((missing)) || ok "the relay ports are allowed in ufw (API port ${api_p})"
		return 0
	fi
	if have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
		say ""
		firewall-cmd --list-all 2>/dev/null | sed 's/^/  /' || true
		if [[ "$(firewall_api_state "${api_p}")" == "allowed" ]]; then
			ok "firewalld allows the API port ${api_p}"
		else
			warn "firewalld does not allow the API port ${api_p}"
		fi
		return 0
	fi
	warn "no active ufw or firewalld found"
	say "  If your provider has a firewall (EC2 security groups, Hetzner, OVH), open:"
	say "    80/tcp, $(url_port PROXY)/tcp, ${api_p}/tcp, 3478/udp, 5349/tcp, 49152-65535/udp"
	say ""
	dim "The host firewall cannot open ports in a cloud security group for you."
}

# firewall_api_state prints allowed, missing or unmanaged for a TCP port.
firewall_api_state() {
	local port="$1"
	if have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
		if ufw status | grep -qE "^${port}/tcp[[:space:]]+ALLOW"; then
			printf 'allowed'
		else
			printf 'missing'
		fi
	elif have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
		if firewall-cmd --query-port="${port}/tcp" >/dev/null 2>&1; then
			printf 'allowed'
		else
			printf 'missing'
		fi
	else
		printf 'unmanaged'
	fi
}

# ufw_api_rule_numbers lists the numbered ufw rules this project added for a
# port, newest first. The comment tag means unrelated rules are never removed.
ufw_api_rule_numbers() {
	local port="$1"
	ufw status numbered 2>/dev/null |
		awk -v want="${port}/tcp" -v tag="pishcord-relay network config" '
			index($0, want) && index($0, tag) {
				line = $0
				sub(/^\[[[:space:]]*/, "", line)
				sub(/\].*/, "", line)
				print line
			}' | sort -rn
}

# firewall_set_api_port replaces the API port rule, leaving every unrelated rule
# (including Squid's and coturn's) alone. Returns non-zero if the new port is not
# allowed afterwards.
firewall_set_api_port() { # OLD NEW
	local old="$1" new="$2" n
	if have ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
		if [[ "${old}" != "${new}" ]]; then
			while read -r n; do
				[[ -n "${n}" ]] || continue
				ufw --force delete "${n}" >/dev/null || warn "could not remove the old ufw rule for ${old}/tcp"
			done < <(ufw_api_rule_numbers "${old}")
		fi
		ufw allow "${new}/tcp" comment 'pishcord-relay network config' >/dev/null || return 1
		[[ "$(firewall_api_state "${new}")" == "allowed" ]]
		return
	fi
	if have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
		firewall-cmd --permanent --add-port="${new}/tcp" >/dev/null || return 1
		if [[ "${old}" != "${new}" ]]; then
			firewall-cmd --permanent --remove-port="${old}/tcp" >/dev/null 2>&1 || true
		fi
		firewall-cmd --reload >/dev/null || return 1
		[[ "$(firewall_api_state "${new}")" == "allowed" ]]
		return
	fi
	warn "no active ufw/firewalld; open TCP ${new} in your provider firewall yourself"
	return 0
}

# api_reachable succeeds when the configured endpoint answers on PORT. The
# public host name is resolved locally, so no DNS lookup or external round trip
# is needed and the certificate is still verified for the real host name.
api_reachable() {
	local port="$1" url host
	url="$(api_url)"
	[[ "${url}" == *://* ]] || return 1
	host="${url#*://}"
	host="${host%%/*}"
	host="${host%%:*}"
	[[ -n "${host}" ]] || return 1
	curl -fsS --max-time 10 --resolve "${host}:${port}:127.0.0.1" -o /dev/null "${url}" 2>/dev/null
}

# write_api_port_config records PORT in config.env as the authoritative value
# and keeps the public URL and listen address on the same port.
write_api_port_config() {
	local port="$1" tmp url scheme rest host path listen owner mode
	url="$(api_url)"
	[[ -n "${url}" ]] || url="https://$(info_value PUBLIC_HOST)"
	scheme="${url%%://*}"
	rest="${url#*://}"
	host="${rest%%/*}"
	host="${host%%:*}"
	if [[ "${rest}" == */* ]]; then path="/${rest#*/}"; else path="/network-config"; fi
	url="${scheme}://${host}:${port}${path}"

	listen="$(api_listen_addr)"
	listen="${listen%:*}:${port}"

	tmp="$(mktemp)" || return 1
	awk -v port="${port}" -v url="${url}" -v listen="${listen}" '
		BEGIN { p = 0; u = 0; l = 0 }
		/^NETWORK_CONFIG_PORT=/ { print "NETWORK_CONFIG_PORT=" port; p = 1; next }
		/^NETWORK_CONFIG_URL=/ { print "NETWORK_CONFIG_URL=" url; u = 1; next }
		/^HTTPS_LISTEN=/ { print "HTTPS_LISTEN=" listen; l = 1; next }
		{ print }
		END {
			if (!p) print "NETWORK_CONFIG_PORT=" port
			if (!u) print "NETWORK_CONFIG_URL=" url
			if (!l) print "HTTPS_LISTEN=" listen
		}' "${CONFIG_FILE}" >"${tmp}" || {
		rm -f "${tmp}"
		return 1
	}
	owner="$(stat -c '%U:%G' "${CONFIG_FILE}" 2>/dev/null || printf 'root:root')"
	mode="$(stat -c '%a' "${CONFIG_FILE}" 2>/dev/null || printf '640')"
	chown "${owner}" "${tmp}" 2>/dev/null || true
	chmod "${mode}" "${tmp}" 2>/dev/null || true
	mv "${tmp}" "${CONFIG_FILE}"

	# install-info is informational, but its API_PORT should not disagree with
	# the configuration it describes.
	if [[ -r "${INFO_FILE}" ]]; then
		local itmp
		itmp="$(mktemp)" || return 0
		awk -v port="${port}" '
			/^API_PORT=/ { print "API_PORT=" port; seen = 1; next }
			{ print }
			END { if (!seen) print "API_PORT=" port }
		' "${INFO_FILE}" >"${itmp}" || {
			rm -f "${itmp}"
			return 0
		}
		mv "${itmp}" "${INFO_FILE}"
	fi
}

# network_change_port changes the API port in one guarded transaction: config,
# firewall, service restart and an end-to-end request. Any failure restores the
# previous configuration and listening state.
network_change_port() {
	need_root
	require_install
	[[ -t 0 ]] || die "changing the API port is interactive; run ${PROGRAM} in a terminal"

	local current port reason backup dir stamp
	current="$(api_port)"
	heading "Network Configuration API port"
	printf '  %-24s %s\n' "Configured port" "${current}"
	printf '  %-24s %s\n' "Listen address" "$(api_listen_addr)"
	say ""
	printf '  New port [%s]: ' "${current}"
	read -r port || die "cancelled"
	port="${port:-${current}}"
	port="${port//[[:space:]]/}"

	if reason="$(api_port_conflict "${port}")"; then
		warn "${reason}"
		return 1
	fi
	if [[ "${port}" == "${current}" ]]; then
		ok "the Network Configuration API already uses port ${current}"
		return 0
	fi

	say ""
	warn "the API will be briefly unavailable while its port changes"
	info "Pishcord profiles using https://$(info_value PUBLIC_HOST):${current}/network-config"
	info "must be updated to port ${port}; remote management also uses this port"
	confirm "Change the Network Configuration API port from ${current} to ${port}?" ||
		die "cancelled; nothing was changed"

	dir="$(policy_backup_dir)"
	mkdir -p "${dir}"
	chmod 0700 "${dir}"
	stamp="$(date +%Y%m%d-%H%M%S)"
	backup="${dir}/config.env.${stamp}"
	cp -a "${CONFIG_FILE}" "${backup}" || die "cannot back up ${CONFIG_FILE}; nothing was changed"
	dim "configuration backup: ${backup}"

	rollback_port() { # rollback_port OLD NEW
		cp -a "${backup}" "${CONFIG_FILE}" || warn "could not restore ${backup}"
		firewall_set_api_port "$2" "$1" || warn "could not restore the firewall rule for ${1}/tcp"
		systemctl restart "${API_UNIT}" >/dev/null 2>&1 || warn "could not restart ${API_UNIT}"
		if api_reachable "$1"; then
			ok "the previous configuration was restored; the API answers on ${1} again"
		else
			bad "the previous configuration was restored, but the API does not answer on ${1}"
			info "check: journalctl -u ${API_UNIT} -n 40 --no-pager"
		fi
		die "the port change failed and was rolled back"
	}

	info "updating ${CONFIG_FILE}"
	write_api_port_config "${port}" || rollback_port "${current}" "${port}"

	info "updating the firewall for TCP ${port}"
	firewall_set_api_port "${current}" "${port}" || rollback_port "${current}" "${port}"

	info "restarting ${API_UNIT}"
	if ! systemctl restart "${API_UNIT}"; then
		bad "${API_UNIT} failed to restart; recent log:"
		journalctl -u "${API_UNIT}" -n 20 --no-pager 2>/dev/null | sed 's/^/  /' || true
		rollback_port "${current}" "${port}"
	fi

	local ready=0
	for _ in $(seq 1 30); do
		if api_reachable "${port}"; then
			ready=1
			break
		fi
		sleep 1
	done
	if [[ ${ready} -eq 0 ]]; then
		bad "the API did not answer on https://$(info_value PUBLIC_HOST):${port}/network-config"
		journalctl -u "${API_UNIT}" -n 20 --no-pager 2>/dev/null | sed 's/^/  /' || true
		rollback_port "${current}" "${port}"
	fi

	say ""
	ok "the Network Configuration API now listens on port ${port}"
	info "update the Network Configuration URL in Pishcord to https://$(info_value PUBLIC_HOST):${port}/network-config"
}

network_menu() {
	network_info
	say ""
	local -a items=(
		"Active connections|established connections grouped by client address"
		"Change the API port|move the configuration endpoint and its firewall rule"
		"Firewall rules|what is open, and what still needs opening"
	)
	menu_select "Network" "${items[@]}" || return 0
	((MENU_SEL >= 0)) || return 0
	case "${MENU_SEL}" in
	0) network_clients ;;
	1) network_change_port ;;
	2) firewall_info ;;
	esac
}

# --- Dispatch ---------------------------------------------------------------
usage() {
	cat <<EOF
Pishcord-relay management console ${MANAGER_VERSION}

Usage: ${PROGRAM} [command]

  (no command)          Interactive menu (arrows or digits; q leaves a menu)
  dashboard             Services, certificate, endpoints, connections and load
  services status       Unit states for the relay services
  services start|stop|restart|reload UNIT
  services logs UNIT    Recent journal entries (add -f via 'services follow UNIT')
  services validate UNIT
  network               Endpoints, files and the document clients receive
  network clients       Established connections grouped by client address
  network port          Change the Network Configuration API port
  firewall              Open ports, and what still needs opening
  policy show           Current destinations with matching and ports
  policy add|remove     Edit the policy files (validated, then optionally applied)
  policy check|apply    Validate, or validate and reload Squid
  cert status|renew     Certificate details, manual renewal
  limits                Limits and performance (bandwidth, API rate, quotas)
  diagnostics           Health checks (optionally runs verify.sh)
  update                Download and install the newest version
  repair                Fix permissions, directories, stopped services
  uninstall             Remove Pishcord-relay (as uninstall.sh)
  version               Print the version
  help                  This text

Environment: NO_COLOR disables colour. The configuration is readable by root
only, so run the console with sudo; help and version work without it.
EOF
}

main() {
	local cmd="${1:-}"
	# Help and the version need nothing from the installation; everything else
	# reads the root-only configuration, so name that before a working relay is
	# reported as missing.
	case "${cmd}" in
	version | --version | help | -h | --help) ;;
	*)
		if installed_but_unreadable; then
			die "${PROGRAM} is installed on this server, but its configuration is only readable by root. Run it with sudo: sudo ${PROGRAM}"
		fi
		;;
	esac
	case "${cmd}" in
	"") menu ;;
	dashboard | status) dashboard ;;
	services)
		shift
		local action="${1:-status}" unit="${2:-}"
		case "${action}" in
		status) service_status ;;
		start | stop | restart | reload | logs | follow | validate)
			[[ -n "${unit}" ]] || die "usage: ${PROGRAM} services ${action} UNIT"
			service_action "${unit}" "${action}"
			[[ "${action}" == "follow" ]] || true
			;;
		*) die "usage: ${PROGRAM} services status|start|stop|restart|reload|logs|follow|validate [UNIT]" ;;
		esac
		;;
	network)
		shift
		case "${1:-}" in
		"") network_info ;;
		clients) network_clients ;;
		port) network_change_port ;;
		*) die "usage: ${PROGRAM} network [clients|port]" ;;
		esac
		;;
	policy)
		shift
		case "${1:-show}" in
		show | list) policy_show ;;
		add) policy_add ;;
		remove | rm) policy_remove ;;
		check | validate) policy_check ;;
		apply) policy_apply ;;
		*) die "usage: ${PROGRAM} policy show|add|remove|check|apply" ;;
		esac
		;;
	cert | certificate)
		shift
		case "${1:-status}" in
		status) cert_status ;;
		renew) cert_renew ;;
		*) die "usage: ${PROGRAM} cert status|renew" ;;
		esac
		;;
	limits | performance) limits_menu ;;
	diagnostics | doctor) diagnostics ;;
	update) update_menu ;;
	repair) repair_menu ;;
	uninstall) uninstall_menu ;;
	firewall) firewall_info ;;
	version | --version) printf '%s %s\n' "${PROGRAM}" "${MANAGER_VERSION}" ;;
	help | -h | --help) usage ;;
	*) usage; exit 1 ;;
	esac
}

# -policy-apply/renew/uninstall are the only things that need to be root, and
# they check for it themselves; everything else is safe to run read-only.
main "$@"
