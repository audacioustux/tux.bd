# The jumpbox: an ssh client and nothing else. See README.md.
FROM alpine:3.21
RUN apk add --no-cache openssh-client \
 && adduser -D -u 1000 -s /bin/sh jump
COPY ssh_config /etc/ssh/ssh_config
COPY ssh_known_hosts /etc/ssh/ssh_known_hosts
COPY entrypoint.sh /usr/local/bin/entrypoint
USER jump
WORKDIR /home/jump
ENTRYPOINT ["/usr/local/bin/entrypoint"]
CMD ["sleep", "infinity"]
