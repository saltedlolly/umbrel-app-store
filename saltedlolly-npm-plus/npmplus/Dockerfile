FROM docker.io/zoeyvid/npmplus:2026-12-09-r2@sha256:9a148e06f8e3a4d86dc5e41a692a430eca65f93d50db34bc841c1c2b4666e391

# Copy our entrypoint wrapper
COPY entrypoint-wrapper.sh /entrypoint-wrapper.sh
RUN chmod +x /entrypoint-wrapper.sh

# Override the entrypoint
ENTRYPOINT ["/entrypoint-wrapper.sh"]
