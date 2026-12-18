# Build environment for build.sh, for macOS or any machine without xorriso.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates coreutils cpio curl gzip openssl xorriso git \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /work/installer
ENTRYPOINT ["./build.sh"]
