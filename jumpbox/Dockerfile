# The jumpbox: an ssh client and cloudflared, nothing else. See README.md.
FROM alpine:3.21
ARG TARGETARCH
# cloudflared is not packaged by Alpine; the official release binary, pinned by
# the checksums published in that release's notes.
ARG CLOUDFLARED_VERSION=2026.11.0
RUN apk add --no-cache openssh-client ca-certificates \
 && case "$TARGETARCH" in \
      arm64) sum=abe54a006acf9faf2d19ee9d953cb0d0804e92f59c5382a162e57b84d086f56f ;; \
      amd64) sum=51f7c68b57ed7269164075d7e789efce5b59355982f06392deeb037d982a51fd ;; \
      *) echo "unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac \
 && wget -q -O /usr/local/bin/cloudflared \
      "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-${TARGETARCH}" \
 && echo "$sum  /usr/local/bin/cloudflared" | sha256sum -c - \
 && chmod 755 /usr/local/bin/cloudflared \
 && adduser -D -u 1000 -s /bin/sh jump
COPY ssh_config /etc/ssh/ssh_config
COPY ssh_known_hosts /etc/ssh/ssh_known_hosts
COPY entrypoint.sh /usr/local/bin/entrypoint
USER jump
WORKDIR /home/jump
ENTRYPOINT ["/usr/local/bin/entrypoint"]
CMD ["sleep", "infinity"]
