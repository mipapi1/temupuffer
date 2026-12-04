# Build in a Go image, ship only the binary on distroless (no shell, no package manager), as a
# non-root user. No Go needed on the Mac: publish.sh builds this with docker buildx
# (--platform linux/amd64 for AKS; Go cross-compiles, so no emulation).
FROM --platform=$BUILDPLATFORM golang:1.23 AS build
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH go build -trimpath -ldflags="-s -w" -o /agent .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /agent /agent
USER 65532:65532
ENTRYPOINT ["/agent"]
