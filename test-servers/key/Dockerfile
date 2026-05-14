FROM alpine:3.20

RUN apk add --no-cache openssh-server bash tmux \
 && ssh-keygen -A \
 && adduser -D -s /bin/bash testuser \
 && passwd -u testuser || true \
 && sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config \
 && sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config \
 && sed -i 's/^#\?PubkeyAuthentication.*/PubkeyAuthentication yes/' /etc/ssh/sshd_config

COPY --chown=testuser:testuser --chmod=700 authorized_keys /home/testuser/.ssh/authorized_keys
RUN chmod 600 /home/testuser/.ssh/authorized_keys \
 && chmod 700 /home/testuser/.ssh

EXPOSE 22
CMD ["/usr/sbin/sshd", "-D", "-e"]
