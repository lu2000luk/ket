# ghcr.io/<org>/ket-krm (26 §11.2): scratch with the static musl binary and a CA bundle. Built only by
# .github/workflows/krm.yml from the release binaries (krm-linux-amd64, krm-linux-arm64 and ca-certificates.crt
# next to this file): docker buildx build --platform linux/amd64,linux/arm64 -f dist/Dockerfile <context>
FROM scratch
ARG TARGETARCH
COPY ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY krm-linux-${TARGETARCH} /usr/local/bin/krm
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
# the offline buffer and a saved enrollment token (/var/lib/krm/token) survive a recreated container
VOLUME /var/lib/krm
ENTRYPOINT ["/usr/local/bin/krm"]
CMD ["run"]
