FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags '-s -w' -o /ghost-tag .

FROM alpine:3.23
COPY --from=build /ghost-tag /usr/local/bin/ghost-tag
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/ghost-tag"]
