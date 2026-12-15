#!/bin/bash

# build the orderservice image (multi-stage Dockerfile)
docker build -t orderservice .

# remove an old orderservice container if one exists
docker rm -f orderservice 2>/dev/null

# run the orderservice container with the env variables
docker run -d \
  --name orderservice \
  --network host \
  --env-file debug.env \
  orderservice
