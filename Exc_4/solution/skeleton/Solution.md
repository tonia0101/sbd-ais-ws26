## Todo
- [x] Start a PostgreSQL docker container (`postgres:18`) using plain docker commands
    - Use environment variables in db
    - Map the PostgreSQL storage (`/var/lib/postgresql/18/docker`) to a Docker volume to make it persistent
    - Connect a database viewer to the db ([GoLand](https://www.jetbrains.com/help/go/quick-start-with-database-functionality.html), [VSCode](https://marketplace.visualstudio.com/items?itemName=ms-ossdata.vscode-pgsql), [DBeaver](https://dbeaver.io/))
- [x] Prepopulate database in code
- [x] Create multi-stage Dockerfile
    - First stage (`builder`) should compile the application
        - Use `golang:1.27` as base image for the `builder` stage
        - During the first stage copy all contents to `/app` directory and execute the `scripts/build-application.sh` script
        - The `script/build-application.sh` creates a binary located at `/app/ordersystem`
      - Second stage should copy the compiled binary from `builder` and start the application on container run
          - Use `alpine` as base image for the `run` stage
- [x] Build & run Orderservice container
  - Use environment variables in oderservice
- [x] Create scripts containing all commands you needed to build and run the orderservice as container and start the database.

Environment variables:

```env
POSTGRES_DB=order
POSTGRES_USER=docker
POSTGRES_PASSWORD=docker
PGPORT=5432
DB_HOST=127.0.0.1
```

# Start the DB with plain docker commands

```sh
docker volume create pgdata
```

- creates a named volumne, a storage place that is managed by Docker, so that the data survives when the container is deleted.

```sh
docker run -d \
  --name postgres-db \
  --network host \
  --env-file debug.env \
  -v pgdata:/var/lib/postgresql/18/docker \
  postgres:18
```
- `docker run` creates + starts a new container from an image
- the `-d`means **detached**: the container runs in the background (long form: `--detach`). Running the command without -d would mean it runs in the foreground by default and therefore occupy our terminal while it is running.

- `--name postgres-db` gives container fixed name, so we don't have to use a random id
- `--network host` uses machine's network directly, so Postgres is reachable. 
- `--env-file debug.env` loads all variables from `debug.env`into the container. The Postgres image reads them on first start: `POSTGRES_DB=order` creates that DB, `POSTGRES_USER` and `POSTGRES_PASSWORD` create the login and `PGPORT`sets the port.
- `-v pgdata:/var/lib/postgresql/18/docker` mounts a volume. `pgdata`is the Docker volume; right side is the folder inside the container where Postgres stores its data. Because the data lives in the volume, it survives when we delete and recreate the container.
- `postgres:18` the image to use: official Postgres version 18. Docker pulls it from Docker Hub if it is not there yet.

**Run file start-db.sh**
```sh
bash scripts/start-db.sh
```
```
pgdata
7b93f1d47de96bc47258ca49c6fb12d8d91148a22334d485a8771e9d4271d118
```


```sh
docker ps
```
```
CONTAINER ID   IMAGE         COMMAND                  CREATED         STATUS         PORTS     NAMES
7b93f1d47de9   postgres:18   "docker-entrypoint.s…"   4 seconds ago   Up 4 seconds             postgres-db
```

```sh
docker logs postgres-db   (excerpt)
```
```
CREATE DATABASE
...
PostgreSQL init process complete; ready for start up.
...
LOG:  listening on IPv4 address "0.0.0.0", port 5432
LOG:  database system is ready to accept connections
```

**DB viewer (VS Code PostgreSQL extension)**

Connection with the values from `debug.env`: host `127.0.0.1`, port `5432`, user `docker`, password `docker`, database `order`.

![DB viewer connection](connected-db.png)

> **Note:** the first connection attempt failed with `connect ECONNREFUSED 127.0.0.1:5432`. On Docker Desktop , `--network host` only works after enabling *Settings → Resources → Network → Enable host networking*. After enabling it and recreating the container, the connection worked.

# Prepopulate database in code

In `repository/db.go`, `prepopulate()` inserts three drinks and three orders with GORM, but only if the `drinks` table is still empty (so restarting the app does not insert the data twice).

```go
	// create drink menu
	lemonade := model.Drink{
		Name:        "Lemonade",
		Price:       2.7,
		Description: "Cold and refreshing",
	}
	err = dbConn.Create(&lemonade).Error
	if err != nil {
		return err
	}
	// ... water and applejuice created the same way

	// create orders
	order1 := model.Order{
		Amount:  2,
		DrinkID: lemonade.ID,
	}
	err = dbConn.Create(&order1).Error
	if err != nil {
		return err
	}
	// ... order2 (5x water) and order3 (4x apple juice) the same way
```

- `dbConn.Create(&lemonade)` inserts the row. The pointer lets GORM write the generated `ID` back into the struct.
- That is why the orders can use `lemonade.ID` etc. as `DrinkID` (foreign key).
- `ID`, `CreatedAt`, `UpdatedAt` come from the embedded `Base` struct and are filled in automatically.

# Multi-stage Dockerfile

```dockerfile
FROM golang:1.27 AS builder
WORKDIR /app
COPY . .
RUN sh scripts/build-application.sh

FROM alpine
COPY --from=builder /app/ordersystem /app/ordersystem
CMD ["/app/ordersystem"]
```

**Stage 1 (`builder`)**
- `FROM golang:1.27 AS builder` uses the Go image (with compiler) and names the stage `builder`.
- `WORKDIR /app` creates `/app` inside the image and makes it the current folder.
- `COPY . .` copies the whole project from the build context (`skeleton/`) into `/app`.
- `RUN sh scripts/build-application.sh` compiles the application at build time; the binary ends up at `/app/ordersystem`.

**Stage 2 (run)**
- `FROM alpine` starts a new, small image. Nothing from stage 1 is included automatically.
- `COPY --from=builder ...` copies only the compiled binary from the `builder` stage. Source code, Go compiler and build script stay behind, so the final image is small.
- `CMD ["/app/ordersystem"]` starts the application when the container is run.

# Build & run Orderservice container

**Build the image**
```sh
docker build -t orderservice .
```
```
[+] Building 35.1s (14/14) FINISHED                                    docker:desktop-linux
 ...
 => [builder 2/4] WORKDIR /app                                                      0.1s
 => [builder 3/4] COPY . .                                                          0.0s
 => [builder 4/4] RUN sh scripts/build-application.sh                              11.4s
 => [stage-1 2/2] COPY --from=builder /app/ordersystem /app/ordersystem             0.0s
 => exporting to image                                                              0.7s
 => => exporting layers                                                             0.6s
 => => naming to docker.io/library/orderservice:latest                              0.0s
 => => unpacking to docker.io/library/orderservice:latest                           0.1s
```

**Run the container**
```sh
docker run -d \
    --name orderservice \
    --network host \
    --env-file debug.env \
    orderservice
```
```
b626f2b994176dd044d299ed6896cfd8e51d0f711cc9094fbf3352cca74f028f
```

- `--network host` lets the app reach the DB at `DB_HOST=127.0.0.1` and makes port 3000 reachable on the host.
- `--env-file debug.env` passes the environment variables into the container. The app reads them in `getDsn()` (`os.LookupEnv("POSTGRES_USER")` etc.) to build the DB connection string, so no credentials are hard-coded in the code or the image.
- No volume needed: the app itself stores no data, the DB does.

```sh
docker ps
```
```
CONTAINER ID   IMAGE          COMMAND                  CREATED          STATUS          PORTS     NAMES
b626f2b99417   orderservice   "/app/ordersystem"       16 seconds ago   Up 15 seconds             orderservice
0eea55bda122   postgres:18    "docker-entrypoint.s…"   53 minutes ago   Up 53 minutes             postgres-db
```

```sh
docker logs orderservice
```
```
2026/12/15 14:47:18 INFO Order System starting
2026/12/15 14:47:18 INFO Connecting to database
2026/12/15 14:47:18 INFO ⚡⚡⚡ Order System is up and running ⚡⚡⚡
```

**Check the result**

`GET /api/menu` (via Swagger at `http://localhost:3000/openapi/index.html`):

```json
[
  {"id": 1, "name": "Lemonade",    "price": 2.7, "description": "Cold and refreshing", ...},
  {"id": 2, "name": "Water",       "price": 1.5, "description": "Still mineral water", ...},
  {"id": 3, "name": "Apple Juice", "price": 2.5, "description": "Fresh apple juice with sparkling water", ...}
]
```



Tables in the DB viewer after the app started:

`drinks` (`SELECT * FROM drinks;`)
| id | created_at | updated_at | deleted_at | name | price | description |
|---|---|---|---|---|---|---|
| 1 | 2026-12-15 14:47:18.086678+00 | 2026-12-15 14:47:18.086678+00 | NULL | Lemonade | 2.700000047683716 | Cold and refreshing |
| 2 | 2026-12-15 14:47:18.087884+00 | 2026-12-15 14:47:18.087884+00 | NULL | Water | 1.5 | Still mineral water |
| 3 | 2026-12-15 14:47:18.088613+00 | 2026-12-15 14:47:18.088613+00 | NULL | Apple Juice | 2.5 | Fresh apple juice with sparkling water |

`orders` (`SELECT * FROM orders;`)
| id | created_at | updated_at | deleted_at | amount | drink_id |
|---|---|---|---|---|---|
| 1 | 2026-12-15 14:47:18.089486+00 | 2026-12-15 14:47:18.089486+00 | NULL | 2 | 1 |
| 2 | 2026-12-15 14:47:18.090189+00 | 2026-12-15 14:47:18.090189+00 | NULL | 5 | 2 |
| 3 | 2026-12-15 14:47:18.090613+00 | 2026-12-15 14:47:18.090613+00 | NULL | 4 | 3 |

> `2.700000047683716`: `Price` is a `float32`, which cannot store 2.7 exactly, so the DB shows the closest representable value.

# Scripts

**`scripts/start-db.sh`** creates the volume and starts the DB (removes an old container first, so it can run more than once; the data stays in the volume):
```sh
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
```

**`scripts/build-and-run-app.sh`** builds the image and starts the orderservice:
```sh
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
```

**`run.sh`** runs everything in the right order. The DB must start first, because the app connects to it immediately on startup; `pg_isready` waits until Postgres accepts connections:
```sh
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
```

**Output of `bash run.sh`** (run from the `skeleton` folder):
```
pgdata
postgres-db
51ddcd1a450990740abf12603080e422864329c228b55a43348b141c12746024
[+] Building 12.2s (14/14) FINISHED                                    docker:desktop-linux
 ...
 => CACHED [builder 2/4] WORKDIR /app                                               0.0s
 => [builder 3/4] COPY . .                                                          0.0s
 => [builder 4/4] RUN sh scripts/build-application.sh                              11.1s
 => CACHED [stage-1 2/2] COPY --from=builder /app/ordersystem /app/ordersystem      0.0s
 => exporting to image                                                              0.0s
 => => naming to docker.io/library/orderservice:latest                              0.0s
orderservice
f026527c688997f0f7a97324d47cf47a29b6a81e1d9e66b4b1821eee44933edc
```

```sh
docker ps
```
```
CONTAINER ID   IMAGE          COMMAND                  CREATED          STATUS          PORTS     NAMES
f026527c6889   orderservice   "/app/ordersystem"       6 seconds ago    Up 5 seconds              orderservice
51ddcd1a4509   postgres:18    "docker-entrypoint.s…"   19 seconds ago   Up 18 seconds             postgres-db
```

```sh
docker logs orderservice
```
```
2026/12/15 14:58:35 INFO Order System starting
2026/12/15 14:58:35 INFO Connecting to database
2026/12/15 14:58:35 INFO ⚡⚡⚡ Order System is up and running ⚡⚡⚡
```

The DB container was recreated, but the drinks and orders were still there (they are in the `pgdata` volume), and `prepopulate()` did not insert them a second time.
