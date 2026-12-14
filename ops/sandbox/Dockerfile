FROM debian:trixie-slim
ARG VERSION
COPY install.sh versions /opt/codeconnect/
# Provider commands run as user, including release updates through sudo.
RUN useradd -m user && \
    /opt/codeconnect/install.sh "$VERSION" user && \
    apt-get install -y --no-install-recommends sudo && \
    echo 'user ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/user
USER user
WORKDIR /home/user
ENV PATH="/home/user/.cargo/bin:${PATH}" CODECONNECT_SANDBOX_MODE=1
ENTRYPOINT ["/usr/local/bin/ccd"]
