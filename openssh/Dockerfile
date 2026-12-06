# Host-daemon build of OpenSSH portable, pinned per release. It is compiled on
# the same Ubuntu release as the deploy host, so the binaries link against the
# host's own libcrypto, PAM and audit libraries: there is no private OpenSSL to
# maintain, and the system OpenSSL keeps receiving its security updates.
#
# GSSAPI comes in through the Kerberos 5 switch, for the same reason: the
# distro's client configuration names its options, and a build without it warns
# on stderr at every start.
#
# The post-quantum primitives (ML-KEM-768, NTRU Prime, ML-DSA-44) are part of
# OpenSSH itself. The build asserts they are present rather than assuming.
#
# Output under /out: the installed tree in root/ (prefix /opt/openssh), the
# cipher policy, the host script, SHA256SUMS and a MANIFEST. Nothing under
# /etc and no host keys: the host keeps its own sshd_config, moduli and keys.
#
# The image is a package and is never run. Its /out is extracted on the host:
#   docker create --name openssh-extract <image> && docker cp openssh-extract:/out/. <dir>
#
# New release: bump OPENSSH_VERSION and OPENSSH_SHA256 together. The checksum
# is the base64 value published at https://www.openssh.org/releasenotes.html.

ARG UBUNTU_VERSION=24.04

FROM ubuntu:${UBUNTU_VERSION} AS build
ARG OPENSSH_VERSION
ARG OPENSSH_SHA256
ARG TARBALL_URL=https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable
ARG PREFIX=/opt/openssh
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential \
        ca-certificates \
        curl \
        libaudit-dev \
        libkrb5-dev \
        libpam0g-dev \
        libssl-dev \
        openssl \
        zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*
RUN curl -fsSLo /tmp/openssh.tar.gz "${TARBALL_URL}/openssh-${OPENSSH_VERSION}.tar.gz" \
    && [ "$(openssl dgst -sha256 -binary /tmp/openssh.tar.gz | base64)" = "${OPENSSH_SHA256}" ] \
    && mkdir -p /build \
    && tar -xzf /tmp/openssh.tar.gz -C /build
WORKDIR /build/openssh-${OPENSSH_VERSION}
RUN ./configure \
        --prefix="${PREFIX}" \
        --sysconfdir=/etc/ssh \
        --libexecdir="${PREFIX}/libexec" \
        --with-privsep-path=/run/sshd \
        --with-default-path=/usr/local/bin:/usr/bin:/bin \
        --with-superuser-path=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        --with-pam \
        --with-audit=linux \
        --with-kerberos5 \
    && make -j"$(nproc)" \
    && make install-nosysconf DESTDIR=/out/root \
    && rm -rf "/out/root${PREFIX}/share" \
    && cd "/out/root${PREFIX}/bin" \
    && ./ssh -Q kex | grep -qx mlkem768x25519-sha256 \
    && ./ssh -Q kex | grep -qx sntrup761x25519-sha512 \
    && ./ssh -Q key | grep -qx ssh-mldsa44-ed25519 \
    && printf 'GSSAPIAuthentication yes\nGSSAPIDelegateCredentials yes\n' > /tmp/gssapi.conf \
    && ./ssh -G -F /tmp/gssapi.conf localhost >/dev/null 2>/tmp/gssapi.err \
    && ! grep -q 'Unsupported option' /tmp/gssapi.err
RUN cd /out/root \
    && find . -type f -exec sha256sum {} + > /out/SHA256SUMS \
    && { \
        echo "openssh: ${OPENSSH_VERSION}"; \
        echo "built: $(date -u +%Y-%m-%dT%H:%M:%SZ)"; \
        echo "base: $(. /etc/os-release && echo "${PRETTY_NAME}")"; \
        for p in libssl3t64 libpam0g libaudit1 libcap-ng0 libgssapi-krb5-2 zlib1g; do \
            echo "${p}: $(dpkg-query -W -f='${Package} ${Version}' "${p}" 2>/dev/null || echo absent)"; \
        done; \
        cd "/out/root${PREFIX}/bin"; \
        echo "kex: $(./ssh -Q kex | paste -sd, -)"; \
        echo "key: $(./ssh -Q key | paste -sd, -)"; \
        cd /out/root; \
        for b in sbin/sshd libexec/sshd-session libexec/sshd-auth libexec/sftp-server; do \
            echo "--- ${PREFIX}/${b}"; \
            ldd ".${PREFIX}/${b}" | sed 's/^[[:space:]]*//'; \
        done; \
    } > /out/MANIFEST

FROM scratch AS export
COPY --from=build /out/ /out/
COPY openssh-host.sh /out/openssh-host.sh
COPY sshd_config.d/ /out/sshd_config.d/
# lets "docker create" open the image for extraction without extra arguments
CMD ["/bin/true"]
