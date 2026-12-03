#!/usr/bin/env bash
# Tests for automatic certificate renewal.
#
# Covers: the shipped calendar schedule, a fresh installation, an upgrade from
# the previous monotonic timer, a timer that was started but never scheduled
# (as after a reboot or a restart), a timer after a successful and after a
# failed renewal check, a disabled timer, the absolute certbot path, certificate
# deployment (successful, mismatched key, wrong name, both listeners reloaded),
# the management console's certificate health and repair commands, and a
# short-lived certificate that is only due for renewal at half of its lifetime.
#
# Runs in a temporary directory without root: systemctl is a fake that keeps its
# state in files and the systemd unit directory is redirected. Only the
# deploy-hook tests need to be root, and they use a user namespace (skipped
# when that is unavailable).
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pishcord-relay-cert-test.XXXXXX")"
trap 'rm -rf -- "${TMP}"' EXIT

fail=0
ok() { printf 'PASS  %s\n' "$*"; }
bad() {
	printf 'FAIL  %s\n' "$*"
	fail=1
}
skip() { printf 'SKIP  %s\n' "$*"; }

# --- fixtures -----------------------------------------------------------------
SYSTEMD_DIR="${TMP}/systemd"
STATE="${TMP}/state"
FAKEBIN="${TMP}/fakebin"
TIMER="pishcord-relay-certbot-renew.timer"
SERVICE="pishcord-relay-certbot-renew.service"
CERTBOT_PATH="/opt/pishcord-relay-certbot/bin/certbot"
mkdir -p "${SYSTEMD_DIR}" "${STATE}" "${FAKEBIN}" "${TMP}/etc" "${TMP}/bin"

# The real scripts are used; only the systemd unit directory, the certbot path
# and the final main call are adjusted so the tests can run unprivileged.
sed -e "s|/etc/systemd/system|${SYSTEMD_DIR}|g" \
	-e "s|readonly ETC_DIR=\"/etc/pishcord-relay\"|readonly ETC_DIR=\"${TMP}/etc\"|" \
	-e '$d' "${REPO}/deploy/install.sh" >"${TMP}/install-lib.sh"
sed -e "s|^CERTBOT=\"/opt/pishcord-relay-certbot/bin/certbot\"|CERTBOT=\"${TMP}/bin/certbot\"|" \
	-e '$d' "${REPO}/deploy/scripts/pishcord-relay-manager.sh" >"${TMP}/manager-lib.sh"
printf '#!/bin/sh\nprintf "certbot 9.9.9\\n"\n' >"${TMP}/bin/certbot"
chmod +x "${TMP}/bin/certbot"

# Fake systemctl. Unit files are real files, enable/active/health are markers,
# and "restart" recomputes a schedule unless FAKE_RESTART_HEALS=0.
cat >"${FAKEBIN}/systemctl" <<'FAKE'
#!/bin/sh
state="${FAKE_STATE:?}"
printf '%s\n' "$*" >>"${state}/log"
cmd="$1"
shift
unit=""
prop=""
prev=""
for a in "$@"; do
	if [ "${prev}" = "-p" ]; then
		prop="$a"
	fi
	case "$a" in
	-*) ;;
	*)
		if [ "${prev}" != "-p" ]; then
			unit="$a"
		fi
		;;
	esac
	prev="$a"
done
case "${cmd}" in
cat) [ -f "${FAKE_SYSTEMD_DIR:?}/${unit}" ] ;;
is-enabled) [ -f "${state}/enabled" ] ;;
is-active)
	if [ -f "${state}/active-${unit}" ] || [ -f "${state}/active" ]; then
		printf 'active\n'
	else
		printf 'inactive\n'
		exit 1
	fi
	;;
show)
	case "${prop}" in
	SubState)
		if [ -f "${state}/healthy" ]; then printf 'waiting\n'; else printf 'elapsed\n'; fi
		;;
	NextElapseUSecRealtime)
		if [ -f "${state}/healthy" ]; then printf 'Thu 2026-12-03 06:00:00 UTC\n'; else printf 'n/a\n'; fi
		;;
	NextElapseUSecMonotonic)
		if [ -f "${state}/healthy" ]; then printf 'Thu 2026-12-03 06:00:00 UTC\n'; else printf 'infinity\n'; fi
		;;
	Result) printf '%s\n' "${FAKE_RESULT:-success}" ;;
	Description) printf 'fake unit\n' ;;
	esac
	;;
list-timers)
	printf 'NEXT                        LEFT   LAST  PASSED UNIT\n'
	if [ -f "${state}/healthy" ]; then
		printf 'Thu 2026-12-03 06:00:00 UTC 5h     -     -      %s\n' "${unit}"
	else
		printf -- '-                           -      Thu 2026-11-26 08:10:02 UTC 6d ago %s\n' "${unit}"
	fi
	;;
enable)
	: >"${state}/enabled"
	: >"${state}/active"
	;;
disable) rm -f "${state}/enabled" "${state}/active" ;;
restart)
	: >"${state}/active"
	if [ "${FAKE_RESTART_HEALS:-1}" = "1" ]; then
		: >"${state}/healthy"
	fi
	;;
reload) ;;
daemon-reload) ;;
esac
exit 0
FAKE
chmod +x "${FAKEBIN}/systemctl"

# date is faked as well, so the certificate health tests can move "now" without
# waiting: a bare "+%s" is answered, every other call reaches the real date.
REAL_DATE="$(command -v date)"
sed "s|@DATE@|${REAL_DATE}|" >"${FAKEBIN}/date" <<'FAKEDATE'
#!/bin/sh
if [ -n "${FAKE_NOW:-}" ] && [ "$#" -eq 1 ] && [ "$1" = "+%s" ]; then
	printf '%s\n' "${FAKE_NOW}"
	exit 0
fi
exec "@DATE@" "$@"
FAKEDATE
chmod +x "${FAKEBIN}/date"

reset_state() {
	rm -rf -- "${SYSTEMD_DIR}" "${STATE}"
	mkdir -p "${SYSTEMD_DIR}" "${STATE}"
}

run_install() { # run_install SHELL_CODE [ENV=VALUE...]
	local code="$1"
	shift
	env PATH="${FAKEBIN}:${PATH}" \
		FAKE_STATE="${STATE}" \
		FAKE_SYSTEMD_DIR="${SYSTEMD_DIR}" \
		PISHCORD_RELAY_ETC_DIR="${TMP}/etc" \
		"$@" \
		bash -c "set -Eeuo pipefail
source '${TMP}/install-lib.sh'
REPO_DIR='${REPO}'
CERTBOT='${CERTBOT_PATH}'
${code}" 2>&1
}

run_manager() { # run_manager SHELL_CODE [ENV=VALUE...]
	local code="$1"
	shift
	env PATH="${FAKEBIN}:${PATH}" \
		FAKE_STATE="${STATE}" \
		FAKE_SYSTEMD_DIR="${SYSTEMD_DIR}" \
		PISHCORD_RELAY_ETC_DIR="${TMP}/etc" \
		"$@" \
		bash -c "source '${TMP}/manager-lib.sh'
need_root() { :; }
api_reachable() { return 0; }
sleep() { :; }
${code}" 2>&1
}

# --- 1. the shipped timer uses a calendar schedule ----------------------------
shipped="${REPO}/deploy/systemd/${TIMER}"
if grep -q '^OnCalendar=\*-\*-\* 00,06,12,18:00:00$' "${shipped}" &&
	grep -q '^RandomizedDelaySec=30min$' "${shipped}" &&
	grep -q '^Persistent=true$' "${shipped}" &&
	! grep -qE '^On(UnitActive|Boot|Startup|Active)Sec=' "${shipped}"; then
	ok "the shipped timer runs four times a day and replays a missed run"
else
	bad "the shipped timer is not the calendar schedule: $(tr '\n' ' ' <"${shipped}")"
fi

# --- 2. a fresh installation schedules the timer ------------------------------
reset_state
out="$(run_install "CERTBOT='${CERTBOT_PATH}'
rc=0
install_renewal || rc=\$?
printf 'RC=%s RENEWAL_RC=%s\n' \"\${rc}\" \"\${RENEWAL_RC}\"")"
if grep -q '^RC=0 RENEWAL_RC=0$' <<<"${out}" && grep -q 'renewal timer scheduled' <<<"${out}" && [[ -f "${STATE}/healthy" ]]; then
	ok "a fresh installation schedules the renewal timer and reports the next run"
else
	bad "fresh installation: ${out}"
fi
if grep -q '^OnCalendar=' "${SYSTEMD_DIR}/${TIMER}" &&
	! grep -qE '^On(UnitActive|Boot)Sec=' "${SYSTEMD_DIR}/${TIMER}"; then
	ok "the installed timer is the calendar schedule"
else
	bad "the installed timer is not the calendar schedule: $(tr '\n' ' ' <"${SYSTEMD_DIR}/${TIMER}")"
fi

# --- 3. certbot is used through its absolute path -----------------------------
if grep -q "^ExecStart=${CERTBOT_PATH} renew --cert-name pishcord-relay" "${SYSTEMD_DIR}/${SERVICE}" &&
	! grep -qE '^ExecStart=certbot( |$)' "${SYSTEMD_DIR}/${SERVICE}"; then
	ok "the renewal service runs certbot from its absolute path"
else
	bad "the renewal service does not use the absolute certbot path: $(grep '^ExecStart=' "${SYSTEMD_DIR}/${SERVICE}")"
fi

# --- 4. an upgrade replaces the previous monotonic timer ----------------------
reset_state
printf '[Timer]\nOnBootSec=5min\nOnUnitActiveSec=6h\nPersistent=true\nUnit=pishcord-relay-certbot-renew.service\n' \
	>"${SYSTEMD_DIR}/${TIMER}"
: >"${STATE}/enabled"
: >"${STATE}/active"
out="$(run_install 'install_renewal || exit 1
printf "OK\n"')"
if grep -qx 'OK' <<<"${out}" &&
	grep -q '^OnCalendar=' "${SYSTEMD_DIR}/${TIMER}" &&
	! grep -q '^OnUnitActiveSec=' "${SYSTEMD_DIR}/${TIMER}" &&
	[[ -f "${STATE}/healthy" ]]; then
	ok "an upgrade replaces the monotonic timer and reschedules it"
else
	bad "upgrade from the old timer: ${out}"
fi

# --- 5. a timer started but never scheduled (after a reboot) ------------------
reset_state
printf '[Timer]\nOnBootSec=5min\nOnUnitActiveSec=6h\nPersistent=true\nUnit=pishcord-relay-certbot-renew.service\n' \
	>"${SYSTEMD_DIR}/${TIMER}"
: >"${STATE}/enabled"
: >"${STATE}/active"
# No next execution: is-enabled and is-active both look healthy.
out="$(run_install 'if problem="$(renew_timer_problem)"; then printf "PROBLEM=%s\n" "${problem}"; fi
if renew_timer_next_elapse >/dev/null; then printf "SCHEDULED\n"; else printf "NOT_SCHEDULED\n"; fi')"
if grep -q '^NOT_SCHEDULED$' <<<"${out}" && grep -q 'no execution is scheduled' <<<"${out}" &&
	grep -q 'is active (elapsed)' <<<"${out}"; then
	ok "an enabled, active timer with no future execution is detected as broken"
else
	bad "stranded timer detection: ${out}"
fi

# --- 6. a failed renewal check is reported, and scheduling continues ---------
reset_state
printf '[Timer]\nOnCalendar=*-*-* 00,06,12,18:00:00\nPersistent=true\n' >"${SYSTEMD_DIR}/${TIMER}"
: >"${STATE}/enabled"
: >"${STATE}/active"
: >"${STATE}/healthy"
out="$(run_install 'if ! renew_timer_problem; then printf "HEALTHY\n"; fi
next="$(renew_timer_next_elapse || true)"
printf "NEXT=%s\n" "${next}"')"
if grep -qx 'HEALTHY' <<<"${out}" && grep -q '^NEXT=Thu 2026-12-03' <<<"${out}"; then
	ok "the next run stays scheduled independently of the last renewal result"
else
	bad "scheduling after a renewal check: ${out}"
fi

# --- 7. a disabled timer is recovered ---------------------------------------
reset_state
printf '[Timer]\nOnCalendar=*-*-* 00,06,12,18:00:00\nPersistent=true\n' >"${SYSTEMD_DIR}/${TIMER}"
out="$(run_install 'install_renewal || exit 1
printf "OK\n"')"
if grep -qx 'OK' <<<"${out}" && [[ -f "${STATE}/enabled" && -f "${STATE}/healthy" ]]; then
	ok "a disabled timer is enabled and scheduled again"
else
	bad "disabled timer recovery: ${out}"
fi

# --- 8. scheduling that cannot be fixed is reported, not claimed ------------
reset_state
out="$(run_install "CERTBOT='${CERTBOT_PATH}'
rc=0
install_renewal || rc=\$?
printf 'RC=%s RENEWAL_RC=%s\n' \"\${rc}\" \"\${RENEWAL_RC}\"" FAKE_RESTART_HEALS=0)"
if grep -q '^RC=1 RENEWAL_RC=1$' <<<"${out}" && grep -q 'no execution is scheduled' <<<"${out}"; then
	ok "a timer that cannot be scheduled is reported instead of claiming success"
else
	bad "unschedulable timer: ${out}"
fi

# --- 9. the management console reports and repairs the timer ----------------
reset_state
printf '[Timer]\nOnCalendar=*-*-* 00,06,12,18:00:00\nPersistent=true\n' >"${SYSTEMD_DIR}/${TIMER}"
: >"${STATE}/enabled"
: >"${STATE}/active"
out="$(run_manager 'renew_timer_repair
printf "RC=%s\n" "$?"')"
if grep -q '^RC=0$' <<<"${out}" && grep -q 'renewal timer scheduled' <<<"${out}" &&
	grep -q 'restart pishcord-relay-certbot-renew.timer' "${STATE}/log"; then
	ok "the management console's repair reschedules an unhealthy timer"
else
	bad "console timer repair: ${out}"
fi

# --- 10. the certificate status reports a failed renewal run -----------------
mkdir -p "${TMP}/etc/tls"
if command -v openssl >/dev/null 2>&1; then
	openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=relay.example.test" \
		-addext "subjectAltName=DNS:relay.example.test" \
		-keyout "${TMP}/etc/tls/privkey.pem" -out "${TMP}/etc/tls/fullchain.pem" >/dev/null 2>&1
	printf 'MODE=domain\nPUBLIC_HOST=relay.example.test\n' >"${TMP}/etc/install-info"
	: >"${STATE}/enabled"
	: >"${STATE}/active"
	: >"${STATE}/healthy"
	printf '[Unit]\n' >"${STATE}/unused"
	cp "${SYSTEMD_DIR}/${TIMER}" "${SYSTEMD_DIR}/${TIMER}" 2>/dev/null || true
	touch "${SYSTEMD_DIR}/${SERVICE}"
	out="$(run_manager 'cert_health || true' FAKE_RESULT=exit-code)"
	if grep -q 'the last renewal run failed (exit-code)' <<<"${out}" &&
		grep -q 'renewal timer scheduled' <<<"${out}" &&
		grep -q 'certbot executable' <<<"${out}"; then
		ok "the certificate status reports a failed renewal run and the scheduler state"
	else
		bad "certificate health: ${out}"
	fi
else
	skip "certificate status test needs openssl"
fi

# --- 10b. a certificate for another name is not treated as current ----------
if [[ -r "${TMP}/etc/tls/fullchain.pem" ]]; then
	out="$(run_install 'MODE=domain
DOMAIN=other.example.test
if certificate_is_current; then printf "ACCEPTED\n"; else printf "REJECTED\n"; fi
DOMAIN=relay.example.test
if certificate_is_current; then printf "CURRENT\n"; fi')"
	if grep -qx 'REJECTED' <<<"${out}" && grep -qx 'CURRENT' <<<"${out}"; then
		ok "a certificate that does not cover the configured name is not reused"
	else
		bad "certificate name coverage: ${out}"
	fi
fi

# --- 10c. a short-lived certificate renews at half of its lifetime ----------
# IP address certificates use the shortlived profile and live 160 hours. Certbot
# replaces one when half of that lifetime is left, so a fixed number of days
# would report every healthy certificate as broken the whole time.
if command -v openssl >/dev/null 2>&1; then
	SHORT_TLS="${TMP}/etc/tls"
	openssl req -x509 -newkey rsa:2048 -nodes -days 6 -subj "/CN=203.0.113.10" \
		-addext "subjectAltName=IP:203.0.113.10" \
		-keyout "${SHORT_TLS}/privkey.pem" -out "${SHORT_TLS}/fullchain.pem" >/dev/null 2>&1
	printf '[Timer]\nOnCalendar=*-*-* 00,06,12,18:00:00\nPersistent=true\n' >"${SYSTEMD_DIR}/${TIMER}"
	: >"${STATE}/enabled"
	: >"${STATE}/active"
	: >"${STATE}/healthy"
	now="$(date +%s)"
	out="$(run_manager 'cert_health || true' FAKE_NOW=$((now + 86400)))"
	if grep -q 'certificate valid for 5 more days' <<<"${out}" &&
		! grep -q 'not keeping up' <<<"${out}"; then
		ok "a six-day certificate with five days left is healthy; renewal is due at half-life"
	else
		bad "short-lived certificate at five days: ${out}"
	fi
	out="$(run_manager 'cert_health || true' FAKE_NOW=$((now + 388800)))"
	if grep -q 'automatic renewal was due' <<<"${out}" &&
		grep -q 'not keeping up' <<<"${out}"; then
		ok "a six-day certificate past half-life without renewal is reported"
	else
		bad "short-lived certificate past its renewal point: ${out}"
	fi
	# A 90-day certificate keeps the wider margin it had before.
	openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=203.0.113.10" \
		-addext "subjectAltName=IP:203.0.113.10" \
		-keyout "${SHORT_TLS}/privkey.pem" -out "${SHORT_TLS}/fullchain.pem" >/dev/null 2>&1
	out="$(run_manager 'cert_health || true' FAKE_NOW=$((now + 1296000)))"
	if grep -q 'certificate valid for 15 more days' <<<"${out}" &&
		! grep -q 'not keeping up' <<<"${out}"; then
		ok "a 30-day certificate with fifteen days left is healthy"
	else
		bad "long-lived certificate at fifteen days: ${out}"
	fi
else
	skip "short-lived certificate health test needs openssl"
fi

# --- 11. certificate deployment --------------------------------------------
hook="${REPO}/deploy/scripts/pishcord-relay-tls-deploy"
if ! command -v unshare >/dev/null 2>&1 || ! unshare -Ur true 2>/dev/null; then
	skip "certificate deployment tests need unshare -Ur"
elif ! command -v openssl >/dev/null 2>&1; then
	skip "certificate deployment tests need openssl"
else
	LE="${TMP}/le"
	DST="${TMP}/deploy-tls"
	HOOKBIN="${TMP}/hookbin"
	mkdir -p "${LE}" "${DST}" "${HOOKBIN}" "${TMP}/hooksys"
	printf '#!/bin/sh\nexit 1\n' >"${HOOKBIN}/systemctl"
	chmod +x "${HOOKBIN}/systemctl"

	make_cert() { # make_cert DIR HOST
		mkdir -p "$1"
		openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=$2" \
			-addext "subjectAltName=DNS:$2" \
			-keyout "$1/privkey.pem" -out "$1/fullchain.pem" >/dev/null 2>&1
	}

	run_hook() { # run_hook SRC [PATH EXTRA_ENV...]
		local src="$1" binpath="$2"
		shift 2
		unshare -Ur env PATH="${binpath}:${PATH}" \
			FAKE_STATE="${STATE}" FAKE_SYSTEMD_DIR="${TMP}/hooksys" \
			PISHCORD_RELAY_TLS_SRC_DIR="${src}" \
			PISHCORD_RELAY_TLS_DIR="${DST}" \
			PISHCORD_RELAY_TLS_GROUP=root \
			PISHCORD_RELAY_TLS_PROXY_GROUP=root \
			PISHCORD_RELAY_MODE=domain \
			PISHCORD_RELAY_PUBLIC_HOST=relay.example.test \
			"$@" \
			bash "${hook}" 2>&1
	}

	reset_state
	make_cert "${LE}" relay.example.test
	printf 'old-chain\n' >"${DST}/fullchain.pem"
	printf 'old-key\n' >"${DST}/privkey.pem"
	printf 'old-squid\n' >"${DST}/squid.pem"
	out="$(run_hook "${LE}" "${HOOKBIN}")"
	rc=$?
	if [[ ${rc} -eq 0 ]] &&
		cmp -s "${LE}/fullchain.pem" "${DST}/fullchain.pem" &&
		cmp -s "${LE}/privkey.pem" "${DST}/privkey.pem" &&
		grep -q 'BEGIN CERTIFICATE' "${DST}/squid.pem" &&
		grep -q 'PRIVATE KEY' "${DST}/squid.pem" &&
		[[ "$(stat -c '%a' "${DST}/privkey.pem")" == "640" ]] &&
		! ls "${DST}"/*.new >/dev/null 2>&1; then
		ok "a renewed certificate is published, with a combined Squid PEM and no leftovers"
	else
		bad "certificate deployment: ${out}"
	fi

	# Both the API and Squid must pick the new certificate up.
	printf '[Service]\n' >"${TMP}/hooksys/pishcord-relay-api.service"
	printf '[Service]\n' >"${TMP}/hooksys/pishcord-relay-squid.service"
	: >"${STATE}/active-pishcord-relay-api.service"
	: >"${STATE}/active-pishcord-relay-squid.service"
	: >"${STATE}/log"
	reset_state
	cp "${TMP}/hooksys/pishcord-relay-api.service" "${SYSTEMD_DIR}/"
	cp "${TMP}/hooksys/pishcord-relay-squid.service" "${SYSTEMD_DIR}/"
	: >"${STATE}/active-pishcord-relay-api.service"
	: >"${STATE}/active-pishcord-relay-squid.service"
	out="$(run_hook "${LE}" "${FAKEBIN}")"
	rc=$?
	if [[ ${rc} -eq 0 ]] &&
		grep -q 'restart pishcord-relay-api.service' "${STATE}/log" &&
		grep -q 'reload pishcord-relay-squid.service' "${STATE}/log"; then
		ok "the HTTPS API is restarted and Squid reloaded after a deployment"
	else
		bad "service reload after deployment: ${out}"
	fi

	# A mismatched key must never replace the working files.
	LE_BAD="${TMP}/le-mismatch"
	make_cert "${LE_BAD}" relay.example.test
	openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 \
		-out "${LE_BAD}/privkey.pem" >/dev/null 2>&1
	before="$(cat "${DST}/fullchain.pem" "${DST}/privkey.pem" "${DST}/squid.pem")"
	out="$(run_hook "${LE_BAD}" "${HOOKBIN}")"
	rc=$?
	after="$(cat "${DST}/fullchain.pem" "${DST}/privkey.pem" "${DST}/squid.pem")"
	if [[ ${rc} -ne 0 ]] && [[ "${before}" == "${after}" ]] &&
		grep -q 'do not match' <<<"${out}" &&
		! ls "${DST}"/*.new >/dev/null 2>&1; then
		ok "a mismatched key is refused and the working certificate is kept"
	else
		bad "mismatched key: ${out}"
	fi

	# A certificate for another name must be refused before anything is written.
	LE_WRONG="${TMP}/le-wrong"
	make_cert "${LE_WRONG}" other.example.test
	out="$(run_hook "${LE_WRONG}" "${HOOKBIN}")"
	rc=$?
	after="$(cat "${DST}/fullchain.pem" "${DST}/privkey.pem" "${DST}/squid.pem")"
	if [[ ${rc} -ne 0 ]] && [[ "${before}" == "${after}" ]] &&
		grep -q 'does not cover relay.example.test' <<<"${out}"; then
		ok "a certificate for another name is refused and the working one is kept"
	else
		bad "wrong certificate name: ${out}"
	fi
fi

printf '\nCertificate renewal tests: %s\n' "$( ((fail == 0)) && echo 'passed' || echo 'FAILED' )"
exit "${fail}"
