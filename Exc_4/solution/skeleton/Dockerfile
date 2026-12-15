  # todo
FROM golang:1.27 AS builder
WORKDIR /app
COPY . .

RUN sh scripts/build-application.sh

FROM alpine
COPY --from=builder /app/ordersystem /app/ordersystem
CMD ["/app/ordersystem"]