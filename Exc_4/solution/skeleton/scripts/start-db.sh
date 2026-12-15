#!/bin/bash
docker volume create pgdata

# remove an old postgres container if one exists (data stays in the pgdata volume)
docker rm -f postgres-db 2>/dev/null

docker run -d \
  --name postgres-db \
  --network host \
  --env-file debug.env \
  -v pgdata:/var/lib/postgresql/18/docker \
  postgres:18
