# subnetcreate — one-shot subnet/chain creator (wallet SDK, ewoq-signed).
# golang:1.24 is required: avalanchego v1.14.0 genesis init() panics under
# Go >= 1.25 stdlib encoding/json. CGO needed for BLS (blst).
FROM golang:1.24-bookworm AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY runtime ./runtime
COPY cmd ./cmd
RUN CGO_ENABLED=1 go build -trimpath -o /subnetcreate ./cmd/subnetcreate

FROM gcr.io/distroless/base-debian12
COPY --from=build /subnetcreate /usr/local/bin/subnetcreate
ENTRYPOINT ["/usr/local/bin/subnetcreate"]
