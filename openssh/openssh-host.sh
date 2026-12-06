#!/bin/bash
# Installs and switches the host sshd to the OpenSSH build from openssh/Dockerfile.
# Additive by design: the distro sshd, its binaries and sshd_config stay
# untouched, so "rollback" restores the previous state exactly.
#
#   install     copy the tree to /opt/openssh, verify checksums and shared
#               libraries, create the post-quantum host key, link the client
#               programs into /usr/local/bin
#   stage       run the new sshd on an alternate port with the real config
#   stage-stop  stop the stage instance
#   switch      make the new sshd the system daemon (standalone ssh.service) and
#               arm a guard that rolls back unless "confirm" is run in time
#   confirm     disarm the rollback guard
#   tighten     drop the classical key-exchange fallback (reload, no restart)
#   status      what is running and with which algorithms
#   rollback    undo switch and tighten, back on the distro sshd
#
#   --with-classical-fallback   stage, switch: keep curve25519-sha256 as the last
#                               key exchange while clients are still upgraded
#   --listen ADDRESS:PORT       stage: where the test instance listens; default is
#                               the primary address, port 2223
#
# "switch" does everything that can fail before it touches the listening
# socket, then arms the guard: if the script dies or the new daemon does not
# come up, the guard puts the distro sshd back. GUARD_SECONDS (default 120)
# sets how soon.
#
# Paths on the host: tree /opt/openssh; policy
# /etc/ssh/sshd_config.d/10-crypto-policy.conf; unit drop-in
# /etc/systemd/system/ssh.service.d/10-openssh.conf; guard unit
# openssh-rollback-guard. The script reads its inputs from the directory it
# sits in, which is /out of the image after extraction.

set -euo pipefail

PREFIX=/opt/openssh
SYSCONF=/etc/ssh
POLICY_DIR="${SYSCONF}/sshd_config.d"
POLICY_NAME=10-crypto-policy.conf
UNIT_DIR=/etc/systemd/system/ssh.service.d
UNIT_FILE="${UNIT_DIR}/10-openssh.conf"
GUARD=openssh-rollback-guard
GUARD_SECONDS="${GUARD_SECONDS:-120}"
STAGE_DIR=/run/openssh-stage
STAGE_PORT=2223
CLASSICAL=curve25519-sha256
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# The inputs sit next to this script after extraction, or in the installed tree
# when the script is run through its /usr/local/sbin link.
if [ ! -d "${SRC}/sshd_config.d" ] && [ -d "${PREFIX}/sshd_config.d" ]; then
    SRC="${PREFIX}"
fi

FALLBACK=0
LISTEN=""
AUTO=0

die() { echo "openssh-host: $*" >&2; exit 1; }
info() { echo "openssh-host: $*"; }
usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; }
need_root() { [ "$(id -u)" -eq 0 ] || die "run as root"; }
is_switched() { [ -f "${UNIT_FILE}" ]; }

# The policy with an optional extra key exchange appended to the final list.
policy_text() {
    sed "s/^KexAlgorithms \(.*\)$/&${1:+,$1}/" "${SRC}/sshd_config.d/${POLICY_NAME}"
}

verify_src() {
    [ -x "${SRC}/root${PREFIX}/sbin/sshd" ] || die "no installed tree under ${SRC}/root${PREFIX}"
    [ -f "${SRC}/SHA256SUMS" ] || die "no SHA256SUMS in ${SRC}"
    [ -f "${SRC}/openssh-host.sh" ] || die "no openssh-host.sh in ${SRC}"
    [ -f "${SRC}/sshd_config.d/${POLICY_NAME}" ] || die "no ${POLICY_NAME} in ${SRC}"
    (cd "${SRC}/root" && sha256sum --quiet -c ../SHA256SUMS) || die "checksum verification failed"
}

write_unit() {
    # ExecStartPre and ExecReload are reset too: the distro unit validates the
    # configuration with its own sshd, which does not know the policy's
    # post-quantum signature algorithm.
    cat > "${UNIT_FILE}" <<EOF
[Service]
Type=simple
ExecStartPre=
ExecStartPre=${PREFIX}/sbin/sshd -t
ExecStart=
ExecStart=${PREFIX}/sbin/sshd -D \$SSHD_OPTS
ExecReload=
ExecReload=${PREFIX}/sbin/sshd -t
ExecReload=/bin/kill -HUP \$MAINPID
EOF
    chmod 0644 "${UNIT_FILE}"
}

disarm_guard() {
    systemctl stop "${GUARD}.timer" >/dev/null 2>&1 || true
    systemctl reset-failed "${GUARD}.timer" "${GUARD}.service" >/dev/null 2>&1 || true
}

arm_guard() {
    disarm_guard
    systemd-run --unit="${GUARD}" --on-active="${GUARD_SECONDS}" \
        "${PREFIX}/openssh-host.sh" rollback --auto >/dev/null
}

do_install() {
    need_root
    verify_src
    local tmp old b key
    tmp="$(mktemp -d "${PREFIX}.new.XXXXXX")"
    cp -a "${SRC}/root${PREFIX}/." "${tmp}/"
    install -m 0755 "${SRC}/openssh-host.sh" "${tmp}/openssh-host.sh"
    install -d -m 0755 "${tmp}/sshd_config.d"
    install -m 0644 "${SRC}/sshd_config.d/${POLICY_NAME}" "${tmp}/sshd_config.d/${POLICY_NAME}"
    chown -R root:root "${tmp}"
    find "${tmp}" -type d -exec chmod 0755 {} +
    find "${tmp}" -type f -exec chmod go-w {} +
    for b in sbin/sshd libexec/sshd-session libexec/sshd-auth libexec/sftp-server; do
        [ -x "${tmp}/${b}" ] || { rm -rf "${tmp}"; die "${b} missing from the build"; }
    done
    if ldd "${tmp}/sbin/sshd" "${tmp}/libexec/sshd-session" "${tmp}/libexec/sshd-auth" | grep -q 'not found'; then
        rm -rf "${tmp}"
        die "the build needs a shared library this host does not have"
    fi
    if ! "${tmp}/bin/ssh" -Q kex | grep -qx mlkem768x25519-sha256; then
        rm -rf "${tmp}"
        die "the build lacks mlkem768x25519-sha256"
    fi
    old="${PREFIX}.previous"
    rm -rf "${old}"
    if [ -d "${PREFIX}" ]; then mv "${PREFIX}" "${old}"; fi
    mv "${tmp}" "${PREFIX}"
    rm -rf "${old}"

    key="${SYSCONF}/ssh_host_mldsa44_ed25519_key"
    if [ ! -f "${key}" ]; then
        "${PREFIX}/bin/ssh-keygen" -q -t mldsa44-ed25519 -f "${key}" -N '' -C "root@$(hostname -s)"
        chmod 0600 "${key}"
        chmod 0644 "${key}.pub"
        info "created ${key}"
    fi
    ln -sfn "${PREFIX}/openssh-host.sh" /usr/local/sbin/openssh-host
    for b in ssh scp sftp ssh-add ssh-agent ssh-keygen ssh-keyscan ssh-copy-id; do
        if [ -x "${PREFIX}/bin/${b}" ]; then ln -sfn "${PREFIX}/bin/${b}" "/usr/local/bin/${b}"; fi
    done
    "${PREFIX}/bin/ssh" -V
    # a running daemon keeps its old helper binaries until it is restarted
    if is_switched; then
        if ! systemctl restart ssh.service; then do_rollback; die "restart on the new build failed; rolled back"; fi
        info "ssh.service restarted on the new build"
    fi
    info "installed under ${PREFIX}"
}

do_stage() {
    need_root
    [ -x "${PREFIX}/sbin/sshd" ] || die "run install first"
    local addr port fallback f
    port="${STAGE_PORT}"
    addr="$(ip -4 -o route get 1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
    if [ -n "${LISTEN}" ]; then
        addr="${LISTEN%:*}"
        port="${LISTEN##*:}"
    fi
    [ -n "${addr}" ] || die "could not determine the primary address; pass --listen ADDRESS:PORT"
    fallback=""
    if [ "${FALLBACK}" -eq 1 ]; then fallback="${CLASSICAL}"; fi
    do_stage_stop >/dev/null
    mkdir -m 0755 "${STAGE_DIR}"
    # the real configuration, drop-ins included, with the policy on top
    for f in "${POLICY_DIR}"/*.conf; do
        if [ -e "${f}" ]; then cp -p "${f}" "${STAGE_DIR}/"; fi
    done
    policy_text "${fallback}" > "${STAGE_DIR}/${POLICY_NAME}"
    {
        printf 'Port %s\nListenAddress %s:%s\nPidFile %s/sshd.pid\n' "${port}" "${addr}" "${port}" "${STAGE_DIR}"
        sed "s|^[[:space:]]*Include[[:space:]][[:space:]]*${POLICY_DIR//./\\.}/\*\.conf|Include ${STAGE_DIR}/*.conf|" "${SYSCONF}/sshd_config"
    } > "${STAGE_DIR}/sshd_config"
    if ! "${PREFIX}/sbin/sshd" -t -f "${STAGE_DIR}/sshd_config"; then
        rm -rf "${STAGE_DIR}"
        die "the new sshd rejects the staged configuration"
    fi
    setsid "${PREFIX}/sbin/sshd" -D -f "${STAGE_DIR}/sshd_config" -E "${STAGE_DIR}/sshd.log" </dev/null >/dev/null 2>&1 &
    sleep 1
    if ! ss -tln | grep -q " ${addr}:${port} "; then
        cat "${STAGE_DIR}/sshd.log" >&2 || true
        rm -rf "${STAGE_DIR}"
        die "the stage instance did not start"
    fi
    info "stage instance listening on ${addr}:${port}"
    echo "test it from a client, then run: ${0} stage-stop"
}

do_stage_stop() {
    need_root
    if [ -f "${STAGE_DIR}/sshd.pid" ]; then
        kill "$(cat "${STAGE_DIR}/sshd.pid")" 2>/dev/null || true
    fi
    pkill -f -- "-f ${STAGE_DIR}/sshd_config" 2>/dev/null || true
    rm -rf "${STAGE_DIR}"
    info "stage instance stopped"
}

do_confirm() {
    need_root
    disarm_guard
    info "rollback guard disarmed"
}

do_switch() {
    need_root
    [ -x "${PREFIX}/sbin/sshd" ] || die "run install first"
    [ -f "${SYSCONF}/ssh_host_mldsa44_ed25519_key" ] || die "run install first"
    local fallback=""
    if [ "${FALLBACK}" -eq 1 ]; then fallback="${CLASSICAL}"; fi

    # Everything that can fail happens while the old daemon is still listening.
    install -d -m 0755 "${POLICY_DIR}" "${UNIT_DIR}"
    policy_text "${fallback}" > "${POLICY_DIR}/${POLICY_NAME}"
    if ! "${PREFIX}/sbin/sshd" -t; then
        rm -f "${POLICY_DIR}/${POLICY_NAME}"
        die "the new sshd rejects the configuration; nothing was switched"
    fi
    write_unit
    if ! systemctl daemon-reload; then
        rm -f "${UNIT_FILE}" "${POLICY_DIR}/${POLICY_NAME}"
        die "daemon-reload failed; nothing was switched"
    fi
    systemctl enable ssh.service >/dev/null 2>&1 || true
    if ! arm_guard; then
        rm -f "${UNIT_FILE}" "${POLICY_DIR}/${POLICY_NAME}"
        systemctl daemon-reload || true
        die "could not arm the rollback guard; nothing was switched"
    fi
    info "rollback guard armed (${GUARD_SECONDS} s)"

    # From here on the guard undoes everything: a failure below, or this script
    # dying, ends with the distro sshd back on the port.
    # Upstream sshd has no systemd socket activation: the service binds the
    # port itself, so socket activation makes way for a standalone service.
    systemctl disable --now ssh.socket >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/ssh.service.requires/ssh.socket
    systemctl daemon-reload || true
    if ! systemctl restart ssh.service || ! systemctl is-active --quiet ssh.service; then
        info "the new ssh.service did not come up; rolling back now"
        do_rollback
        exit 1
    fi
    sleep 1
    info "switched. Connect afresh, then run: ${0} confirm"
    do_status
}

do_tighten() {
    need_root
    is_switched || die "nothing to tighten: the distro sshd is active"
    policy_text "" > "${POLICY_DIR}/${POLICY_NAME}"
    if ! "${PREFIX}/sbin/sshd" -t; then
        policy_text "${CLASSICAL}" > "${POLICY_DIR}/${POLICY_NAME}"
        die "the new sshd rejected the final policy; fallback kept"
    fi
    if ! systemctl reload ssh.service; then
        policy_text "${CLASSICAL}" > "${POLICY_DIR}/${POLICY_NAME}"
        systemctl reload ssh.service || true
        die "reload failed; fallback restored"
    fi
    info "classical fallback removed (reloaded, sessions kept)"
    do_status
}

do_rollback() {
    need_root
    disarm_guard
    rm -f "${UNIT_FILE}" "${POLICY_DIR}/${POLICY_NAME}"
    rmdir "${UNIT_DIR}" 2>/dev/null || true
    systemctl daemon-reload || true
    systemctl disable ssh.service >/dev/null 2>&1 || true
    systemctl stop ssh.service || true
    systemctl enable ssh.socket >/dev/null 2>&1 || true
    systemctl daemon-reload || true
    systemctl start ssh.socket || true
    systemctl start ssh.service || true
    if [ "${AUTO}" -eq 1 ]; then
        info "automatic rollback: the guard fired before confirm"
    else
        info "back on the distro sshd"
    fi
    do_status
}

do_status() {
    local banner daemon=/usr/sbin/sshd
    banner="$( ( (exec 3<>/dev/tcp/127.0.0.1/22 && head -n 1 <&3) 2>/dev/null || true ) | tr -d '\r' )"
    if is_switched; then
        daemon="${PREFIX}/sbin/sshd"
        echo "daemon:   self-built"
        echo "guard:    $(systemctl is-active "${GUARD}.timer" 2>/dev/null || true)"
    else
        echo "daemon:   distro"
    fi
    echo "units:    ssh.service $(systemctl is-active ssh.service 2>/dev/null || true) / $(systemctl is-enabled ssh.service 2>/dev/null || true), ssh.socket $(systemctl is-active ssh.socket 2>/dev/null || true) / $(systemctl is-enabled ssh.socket 2>/dev/null || true)"
    echo "banner:   ${banner:-none}"
    echo "listener: $(ss -tln 2>/dev/null | awk '$4 ~ /:22$/ { print $4 }' | paste -sd' ' - || true)"
    "${daemon}" -T 2>/dev/null | grep -i -E '^(kexalgorithms|hostkeyalgorithms|pubkeyacceptedalgorithms|ciphers|macs) ' || true
}

cmd="${1:-}"
if [ -z "${cmd}" ]; then usage; exit 1; fi
shift
while [ $# -gt 0 ]; do
    case "$1" in
        --with-classical-fallback) FALLBACK=1 ;;
        --listen) LISTEN="${2:-}"; shift ;;
        --listen=*) LISTEN="${1#--listen=}" ;;
        --auto) AUTO=1 ;;
        -h | --help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
    shift
done

case "${cmd}" in
    install) do_install ;;
    stage) do_stage ;;
    stage-stop) do_stage_stop ;;
    switch) do_switch ;;
    confirm) do_confirm ;;
    tighten) do_tighten ;;
    status) do_status ;;
    rollback) do_rollback ;;
    *) usage; die "unknown command: ${cmd}" ;;
esac
