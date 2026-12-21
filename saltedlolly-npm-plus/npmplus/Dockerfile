FROM docker.io/zoeyvid/npmplus:2026-12-19-r1@sha256:86ca6aa6fac2fa0c9070ac7a4097f4e1588f99a72c0c8973efee05784170531a

# Copy our entrypoint wrapper
COPY entrypoint-wrapper.sh /entrypoint-wrapper.sh
RUN chmod +x /entrypoint-wrapper.sh

# Override the entrypoint
ENTRYPOINT ["/entrypoint-wrapper.sh"]
