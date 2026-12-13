# syntax=docker/dockerfile:1
# Build from this directory: cd infra/lila-openingexplorer && docker build -t lila-openingexplorer:local .

FROM rust:1-bookworm AS builder

RUN apt-get update && apt-get install -y \
    build-essential \
    clang \
    libclang-dev \
    llvm-dev \
    pkg-config \
    libssl-dev \
    liburing-dev \
    cmake \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY Cargo.toml Cargo.lock ./
RUN mkdir -p src benches \
    && echo "fn main() {}" > src/main.rs \
    && echo "fn main() {}" > benches/benches.rs \
    && cargo fetch --locked \
    && rm -rf src benches
COPY src ./src
COPY benches ./benches
RUN cargo build --release --bin lila-openingexplorer

FROM golang:1.23-bookworm AS go-builder
WORKDIR /src
COPY stockfish-wrapper/go.mod stockfish-wrapper/go.sum ./stockfish-wrapper/
WORKDIR /src/stockfish-wrapper
RUN go mod download
COPY stockfish-wrapper/main.go ./
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o /stockfish-http-wrapper .

WORKDIR /src/lc0-wrapper
COPY lc0-wrapper/go.mod lc0-wrapper/go.sum ./
RUN go mod download
COPY lc0-wrapper/main.go ./
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o /lc0-http-wrapper .

# Build lc0 (CPU OpenBLAS) from a pinned release tag.
FROM debian:bookworm AS lc0-builder

ARG LC0_GIT_REF=v0.32.1

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    git \
    meson \
    ninja-build \
    g++ \
    pkg-config \
    libopenblas-dev \
    zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN git clone --branch "${LC0_GIT_REF}" --recurse-submodules \
      https://github.com/LeelaChessZero/lc0.git . \
    && ./build.sh \
    && install -m 755 build/release/lc0 /usr/local/bin/lc0

FROM debian:bookworm-slim

ARG STOCKFISH_RELEASE_TAG=sf_18
ARG STOCKFISH_OFFICIAL_ASSET=stockfish-ubuntu-x86-64-avx2
ARG CADDY_VERSION=2.8.4
ARG LC0_WEIGHTS_URL=https://storage.lczero.org/files/networks-contrib/t1-256x10-distilled-swa-2432500.pb.gz

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    liburing2 \
    libopenblas0 \
    curl \
    zstd \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL \
    "https://github.com/official-stockfish/Stockfish/releases/download/${STOCKFISH_RELEASE_TAG}/${STOCKFISH_OFFICIAL_ASSET}.tar" \
    -o /tmp/sf.tar \
    && tar -xf /tmp/sf.tar -C /tmp \
    && install -m 755 "/tmp/stockfish/${STOCKFISH_OFFICIAL_ASSET}" /usr/local/bin/stockfish \
    && rm -rf /tmp/sf.tar /tmp/stockfish \
    && curl -fsSL \
    "https://github.com/caddyserver/caddy/releases/download/v${CADDY_VERSION}/caddy_${CADDY_VERSION}_linux_amd64.tar.gz" \
    -o /tmp/caddy.tar.gz \
    && tar -xf /tmp/caddy.tar.gz -C /tmp caddy \
    && install -m 755 /tmp/caddy /usr/local/bin/caddy \
    && rm -f /tmp/caddy.tar.gz \
    && mkdir -p /usr/local/share/lc0 \
    && curl -fsSL "${LC0_WEIGHTS_URL}" -o /usr/local/share/lc0/weights.pb.gz

COPY --from=builder /app/target/release/lila-openingexplorer /usr/local/bin/lila-openingexplorer
COPY --from=go-builder /stockfish-http-wrapper /usr/local/bin/stockfish-http-wrapper
COPY --from=go-builder /lc0-http-wrapper /usr/local/bin/lc0-http-wrapper
COPY --from=lc0-builder /usr/local/bin/lc0 /usr/local/bin/lc0
COPY Caddyfile /etc/Caddyfile
COPY start-all.sh /start-all.sh
COPY ops/masters-db-prepare ops/masters-db-stage ops/masters-db-rollback /usr/local/bin/
RUN chmod +x /start-all.sh \
    /usr/local/bin/masters-db-prepare \
    /usr/local/bin/masters-db-stage \
    /usr/local/bin/masters-db-rollback \
    /usr/local/bin/stockfish-http-wrapper \
    /usr/local/bin/lc0-http-wrapper \
    /usr/local/bin/lila-openingexplorer \
    /usr/local/bin/lc0

EXPOSE 8080
ENV DISABLE_BLACKLIST_UPDATE=1

ENTRYPOINT ["/start-all.sh"]
