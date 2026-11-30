# The devbox's only way out: HTTP(S) to public addresses. See ../README.md.
FROM alpine:3.21
RUN apk add --no-cache squid
COPY --chmod=644 squid.conf /etc/squid/squid.conf
USER squid
ENTRYPOINT ["squid", "-N", "-f", "/etc/squid/squid.conf"]
