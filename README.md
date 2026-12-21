# Github Actions Runner

Self-hosted GitHub Actions runner on `debian:trixie-slim`, built for public repositories.

Environment variables:

- `REPO` for the repository, e.g. `simonhoellein/actions-runner`
- `ACCESS_TOKEN` for a Personal Access Token with access to `repo`, `workflow`, and `admin:org` scopes
- `ACCESS_TOKEN_FILE` (optional) path to a file containing the token, e.g. a Docker secret. Use it instead of `ACCESS_TOKEN`. The file must be owned by root with mode `0400`, otherwise jobs could read it and the container refuses to start.
- `RUNNER_NAME` (optional) runner name, defaults to the container hostname

Images: [simonhoellein/actions-runner](https://hub.docker.com/r/simonhoellein/actions-runner)

The image contains `build-essential`, `git`, `gh`, `curl`, `jq`, `python3`, `python3-venv` and Node.js with `npm`, `npx`, `yarn` and `pnpm` (through corepack). amd64 and arm64 get Node.js 24, armv7 gets Node.js 22 because Node.js 24 has no armv7 build. This is enough to build npm packages with native modules through `node-gyp`. `rpm` (`rpmbuild`) and `libarchive-tools` (`bsdtar`) let electron-builder build its deb, rpm, pacman and AppImage targets.

The image has no `sudo` and no Docker CLI. Jobs run as an unprivileged user and cannot use `apt-get`. Use setup actions such as `actions/setup-node` for other tool versions. `npm install -g` fails because the global prefix belongs to root, use `npx` or a project dependency instead.

## Security model

- The entrypoint starts as root, fetches a registration token with the access token and then runs the runner as the unprivileged `runner` user (UID 1001) with `no_new_privs`. Jobs cannot read the access token from the environment, `/proc` or the command line.
- Every runner is registered with `--ephemeral`, so it takes one job and exits. On restart the entrypoint deletes every file owned by `runner` before it registers again, so a job cannot leave anything behind for the next one.
- When the container stops, the entrypoint cancels a running job and removes the runner from the repository through the API. The runner ID is read from the API right after registration, so a job cannot redirect the removal to another runner.
- The runner binaries are owned by root and jobs cannot modify them.
- The image has no setuid binaries.

Never mount `/var/run/docker.sock` into this container and never run it with `privileged: true`. Either one gives every job root on the Docker host.

## Deploy with Docker Compose

```yaml
services:
  actions-runner-ci:
    image: simonhoellein/actions-runner:latest
    restart: always
    # time to cancel a running job and unregister before docker kills the container
    stop_grace_period: 1m
    environment:
      REPO: user/repository
      ACCESS_TOKEN_FILE: /run/secrets/github_pat
    secrets:
      - github_pat
    cap_drop:
      - ALL
    cap_add:
      - SETUID
      - SETGID
    security_opt:
      - no-new-privileges:true
    pids_limit: 512
    networks:
      - runners
    deploy:
      mode: replicated
      replicas: 2
      resources:
        limits:
          cpus: '0.35'
          memory: 300M
        reservations:
          cpus: '0.25'
          memory: 128M

secrets:
  github_pat:
    file: ./github_pat.txt

networks:
  runners:
    driver_opts:
      com.docker.network.bridge.name: br-runners
      com.docker.network.bridge.enable_icc: "false"
```

Create the secret file so that only root can read it:

```sh
sudo install -o root -g root -m 0400 /dev/null github_pat.txt
echo -n '<token>' | sudo tee github_pat.txt >/dev/null
```

`SETUID` and `SETGID` are the only capabilities the entrypoint needs to switch to the `runner` user. `enable_icc: "false"` stops runners from talking to each other.

For stronger isolation from the host kernel, run the containers with [gVisor](https://gvisor.dev) by adding `runtime: runsc`.

## Block access to the Docker host

A container can reach the Docker host and the local network through its bridge by default. Docker cannot turn this off from inside the image, so add these firewall rules on the Linux host. They use the bridge name `br-runners` from the compose file above.

```sh
# drop all traffic from runner containers to the Docker host itself
iptables -I INPUT -i br-runners -j DROP

# drop traffic to private networks and cloud metadata, the internet stays reachable
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10; do
  iptables -I DOCKER-USER -i br-runners -d "$net" -j DROP
done
```

If the host's DNS server has a private address, these rules block DNS. Set public resolvers on the service in that case, e.g. `dns: [1.1.1.1, 9.9.9.9]`. Save the rules with `iptables-persistent` or your distribution's equivalent so they survive a reboot. The network above has no IPv6. If you enable IPv6, add the same rules with `ip6tables`.

Check the rules from inside a runner container. The first command must fail, the second must succeed:

```sh
docker exec <container> curl -m 5 http://<host-ip>
docker exec <container> curl -m 5 -sI https://github.com
```
