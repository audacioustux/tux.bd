# The Mac devbox: a login and work container with no privileges. See ../README.md.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends bubblewrap build-essential ca-certificates \
      curl git jq less openssh-server procps ripgrep rsync unzip xz-utils zsh \
 && rm -rf /var/lib/apt/lists/* /etc/ssh/ssh_host_* \
 && useradd --create-home --uid 1000 --shell /bin/zsh vscode \
 # "*": no password can match, and sshd does not treat the account as locked
 && usermod -p '*' vscode \
 && install -d -m 755 /etc/macbox \
 && install -d -o vscode -g vscode /workspaces
COPY --chmod=644 sshd_config authorized_keys /etc/macbox/
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint
USER vscode
WORKDIR /home/vscode
ENTRYPOINT ["/usr/local/bin/entrypoint"]
