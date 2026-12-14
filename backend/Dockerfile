ARG GO=1.26

FROM golang:${GO}-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 go build -trimpath -o /backend .

FROM golang:${GO}-alpine
RUN adduser -D -u 10001 lgtm
USER 10001
ENV HOME=/home/lgtm GOCACHE=/home/lgtm/go-build
RUN GOOS=wasip1 GOARCH=wasm CGO_ENABLED=0 go build std
COPY --from=build /backend /usr/local/bin/backend
EXPOSE 8080
ENTRYPOINT ["backend"]
