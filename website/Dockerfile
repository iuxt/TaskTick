FROM --platform=$BUILDPLATFORM alpine:3.22 AS build
ARG BUILDARCH
ARG HUGO_VERSION=0.168.0
RUN apk add --no-cache ca-certificates curl \
    && archive="hugo_${HUGO_VERSION}_linux-${BUILDARCH}.tar.gz" \
    && checksums="hugo_${HUGO_VERSION}_checksums.txt" \
    && release="https://github.com/gohugoio/hugo/releases/download/v${HUGO_VERSION}" \
    && cd /tmp \
    && curl --fail --silent --show-error --location --retry 3 "${release}/${archive}" -o "${archive}" \
    && curl --fail --silent --show-error --location --retry 3 "${release}/${checksums}" -o "${checksums}" \
    && awk -v file="$archive" '$2 == file {print; found = 1} END {if (!found) exit 1}' "$checksums" > hugo.sha256 \
    && sha256sum -c hugo.sha256 \
    && tar -xzf "${archive}" -C /usr/local/bin hugo \
    && rm "${archive}" "${checksums}" hugo.sha256

WORKDIR /src
COPY VERSION .
COPY website/ website/
COPY docs/guide/ docs/guide/
COPY docs/icon.png docs/icon.png
ARG VERSION
RUN test "$(tr -d '\r' < VERSION)" = "$VERSION" \
    && hugo --source website --baseURL / --destination /site --gc --minify --panicOnWarning

FROM nginx:stable-alpine
ARG VERSION
LABEL org.opencontainers.image.version="$VERSION"
COPY --from=build /site/ /usr/share/nginx/html/
