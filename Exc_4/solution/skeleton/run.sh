#!/bin/bash

# start the database
bash scripts/start-db.sh

# wait until postgres accepts connections
until docker exec postgres-db pg_isready -U docker > /dev/null 2>&1; do
  echo "waiting for database..."
  sleep 1
done

# build and run the orderservice
bash scripts/build-and-run-app.sh
