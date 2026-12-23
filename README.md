# gitlab-vm-runner

Runs a GitLab runner in a KVM virtual machine, started with Docker Compose. On the first start it installs Debian 13 and Docker in the VM, copies `runner/` into it and starts the runner.

## Requirements

- x86_64 Linux with KVM (`/dev/kvm`)
- Docker 23 or newer with Compose v2
- Minimum VM: 4 threads, 4 GB memory (smallest size tested)
- Up to 100 GB of disk space in `vm/`

## Setup

1. Create a runner in GitLab and copy its `glrt-` token.
2. Set `url` and `token` in the config:
   ```bash
   cp runner/config/config.toml.example runner/config/config.toml
   chmod 600 runner/config/config.toml
   ```
3. Set `VM_THREADS` and `VM_MEMORY` in `docker-compose.yml`.
4. Start it and wait for `READY`:
   ```bash
   docker compose up -d --build
   docker compose logs -f
   ```

For a larger VM, also raise `concurrent` and the memory limits in `config.toml`.

## Commands

```bash
# Apply changes made in runner/
docker compose exec runner-vm sync-runner

# Shell in the VM
docker compose exec runner-vm vm

# Free disk space in the VM
docker compose exec runner-vm vm docker image prune -af

# Apply new VM_THREADS / VM_MEMORY (restarts the VM)
docker compose up -d

# Update QEMU, about once a month (restarts the VM)
docker compose build --pull --no-cache && docker compose up -d

# Reinstall the VM, deletes its caches and images
docker compose down && sudo rm vm/disk.qcow2 && docker compose up -d
```

## Docker in jobs

Use one of these under `[runners.docker]` in `config.toml`. Both give jobs root in the VM, including access to the runner token and other jobs' secrets, but not root on the host.

```toml
# Docker socket of the VM
volumes = ["/var/run/docker.sock:/var/run/docker.sock", "gitlab-runner-cache:/cache"]
```

```toml
# Docker-in-Docker (docker:dind service)
privileged = true
volumes = ["/certs/client", "gitlab-runner-cache:/cache"]
```

## Isolation

- QEMU runs as an unprivileged user in an unprivileged container.
- The VM can reach the internet, but no private IPv4 addresses, including the host and the LAN. The only exception is the address and port of `url` in `config.toml`.
- The VM uses the host's internet connection, including any VPN, and its DNS.
- `vm/` and `config.toml` contain secrets and are ignored by git.
