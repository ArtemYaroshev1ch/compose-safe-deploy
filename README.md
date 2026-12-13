# Safe Docker Compose Deployment

This project demonstrates a small deployment workflow for one application on one Linux host. The Bash script deploys a Docker image with Docker Compose, waits for its health check, and restores the previous image when the new container does not become healthy.

It does not provide zero-downtime deployment. Compose recreates one container, so requests may fail briefly while the container is replaced.

## How deployment works

The script follows this sequence:

1. Pull the requested image, unless the local option is used.
2. Recreate only the selected Compose service.
3. Poll the container's Docker health status until it is healthy or the timeout expires.
4. Record the new image reference in .deploy-state only after a healthy result.
5. On failure, restore the previous image and check its health. If no previous image exists, stop and remove the failed service container.

The state file is replaced atomically. A failed deployment exits with a non-zero status even when rollback succeeds.

## Requirements

- Linux with Bash.
- Docker Engine with a running daemon.
- Docker Compose v2 (docker compose).
- For registry deployments, permission to pull the selected image.

The demo application uses only Python's standard library. The container runs as a non-root user and includes Python for its internal health check; curl is not required on the host.

## Build and run the demo

Build two local versions:

~~~sh
docker build --build-arg APP_VERSION=v1 -t safe-deploy-demo:v1 .
docker build --build-arg APP_VERSION=v2 -t safe-deploy-demo:v2 .
~~~

Deploy the first version from the local Docker image store:

~~~sh
./deploy.sh --local safe-deploy-demo:v1
~~~

Visit http://localhost:8080/ to see the version. The health endpoint is http://localhost:8080/health.

Deploy another local version to demonstrate an update:

~~~sh
./deploy.sh --local safe-deploy-demo:v2
~~~

To deploy an image from a registry, first make sure Docker is authenticated to that registry, then run:

~~~sh
./deploy.sh ghcr.io/example/my-app:1.2
~~~

Use distinct, immutable image tags when possible. If a mutable tag such as latest is moved to a different image, the saved reference may no longer identify the previous image.

Show the available options:

~~~sh
./deploy.sh --help
~~~

## Configuration

Set these variables in the shell before running the script:

- SERVICE_NAME: Compose service to deploy. Defaults to app; if you change the service key in compose.yaml, set this to the same name.
- DEPLOY_TIMEOUT: Seconds to wait for the health check. Defaults to 60.
- POLL_INTERVAL: Seconds between health checks. Defaults to 2.
- HOST_PORT: Host port mapped to container port 8080. Defaults to 8080.

For example:

~~~sh
HOST_PORT=9090 DEPLOY_TIMEOUT=90 ./deploy.sh --local safe-deploy-demo:v2
~~~

The script does not edit .env. Compose still reads that file according to its normal rules; values supplied by the script take precedence for APP_IMAGE and HOST_PORT.

## Deployment state

.deploy-state is stored beside deploy.sh and contains only the image reference for the currently healthy version. It is local deployment state and should not be committed. .gitignore excludes it and its temporary state files.

## Limitations

- One Linux host and one Compose service.
- Container recreation can cause brief downtime.
- Rollback restores an image reference; it does not reverse database migrations or changes in external dependencies.
- A mutable image tag can point to different content later. Prefer immutable version tags for reliable rollback.

## Possible future improvements

- Add a CI/CD workflow.
- Send deployment notifications.
- Check multiple application endpoints.
- Explore a blue-green deployment strategy.

