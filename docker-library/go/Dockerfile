# The Go container: `forge go on <folder>` turns it on. One image for every Go
# project; the version is fixed at build time, like Node in the PHP images.
ARG GO_VERSION=1.27
FROM golang:${GO_VERSION}-bookworm

# sqlite3 for looking inside a project's database by hand; git, gcc and
# ca-certificates already come with the official image.
RUN apt-get update \
    && apt-get install -y --no-install-recommends sqlite3 \
    && rm -rf /var/lib/apt/lists/*

# UID/GID 1000 here, remapped to PUID/PGID at start (the same as the PHP images),
# so what `go build` writes into your project is yours on the host.
RUN groupadd -g 1000 devforge \
    && useradd -m -u 1000 -g 1000 -s /bin/bash devforge

# Downloads and the build cache live in one named volume (/go-cache), so they
# survive a recreate and are not written into your projects folder.
# GOTOOLCHAIN=local: never download another Go behind your back because a
# go.mod asks for a newer one; say so instead.
ENV GOPATH=/go-cache/gopath \
    GOMODCACHE=/go-cache/mod \
    GOCACHE=/go-cache/build \
    GOTOOLCHAIN=local \
    PATH=/go-cache/gopath/bin:/usr/local/go/bin:$PATH

COPY config_files/forge-go-entrypoint /usr/local/bin/forge-go-entrypoint
RUN chmod 755 /usr/local/bin/forge-go-entrypoint

ENTRYPOINT ["forge-go-entrypoint"]
# Nothing to serve by itself: `forge run` executes inside it.
CMD ["sleep", "infinity"]
