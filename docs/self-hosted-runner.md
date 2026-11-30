# GitLab CI on a self-hosted runner

GitLab's CI (`.gitlab-ci.yml`) builds the image on your own Debian server rather than on GitLab's
hosted runners: no compute minutes, no 3-hour limit, and the server's Docker keeps the build cache
between runs, so a rebuild only redoes what changed. GitHub's workflow is unaffected.

One server builds both architectures: its own natively, the other under QEMU, which is much slower
(about a day for GCC from an empty cache; a rebuild that doesn't touch the toolchain hits the cache
and takes minutes).

Do the steps in order; each says where it's done.

## 1. The server: Docker (Debian)

Docker Engine from Docker's own repository (Debian's `docker.io` package works too, but is older):

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | sudo tee /etc/apt/sources.list.d/docker.list
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin
```

Docker's data (`/var/lib/docker`) needs about 60 GB free: the builder stage is about 25 GB per
architecture, and its cache stays there.

## 2. The server: QEMU, for the other architecture

```bash
sudo apt-get install -y qemu-user-static binfmt-support
```

(On Debian 13, if `qemu-user-static` isn't found, install `qemu-user-binfmt` instead.) Check that
Docker runs the other architecture; on an amd64 server:

```bash
sudo docker run --rm --platform linux/arm64 debian:stable uname -m
```

prints `aarch64` (on an arm64 server, use `linux/amd64`, which prints `x86_64`). It must keep
working after a reboot.

## 3. The server: GitLab Runner

From GitLab's package repository:

```bash
curl -fsSL https://packages.gitlab.com/install/repositories/runner/gitlab-runner/script.deb.sh | sudo bash
sudo apt-get install -y gitlab-runner
```

Already installed for another project? Skip this step; step 5 says what changes.

## 4. GitLab: create the runner

In the project: **Settings > CI/CD > Runners > New project runner**.

- **Tags:** `vitals-sdk-amd64,vitals-sdk-arm64`. One server carries both; the CI picks the
  architecture by tag, so a second, native arm64 machine can take `vitals-sdk-arm64` later.
- **Run untagged jobs:** off.
- **Protected:** on. Its jobs control the server's Docker, so it only takes pipelines from
  protected branches and tags (step 6), never from merge requests or other branches.
- **Maximum job timeout:** `108000` seconds (30 hours).

Create it, and copy the token it shows (`glrt-…`); GitLab shows it only once.

## 5. The server: register the runner

With the token from step 4, as a Docker executor that mounts the server's Docker socket:

```bash
sudo gitlab-runner register --non-interactive --url https://gitlab.com --token glrt-REPLACE-ME --executor docker --docker-image docker:28 --docker-volumes /var/run/docker.sock:/var/run/docker.sock
```

Use `sudo` if the runner runs as the system service (`sudo gitlab-runner list` shows
`ConfigFile=/etc/gitlab-runner/config.toml` and any runners already there); without it, the runner
is registered in your own `~/.gitlab-runner/config.toml`, which the service never reads.

Then, in `/etc/gitlab-runner/config.toml`:

- `concurrent`, at the top of the file, before the first `[[runners]]`: at least 2, so the slow
  emulated build doesn't hold the other up. It's the total for every runner in the file: with
  runners for other projects, set it to what they need plus 2, and add `limit = 2` in this runner's
  own `[[runners]]` section.
- Optionally, give this runner's `name` something that tells it apart, e.g. `seed-vitals-sdk`.

```bash
sudo systemctl restart gitlab-runner
```

The runner shows as online (green) in the project's **Settings > CI/CD > Runners**.

Registering a runner alongside one for another project leaves the existing one as it is. Don't
enable the existing runner for this project instead: its jobs would need the Docker socket too,
which would hand it to the other project's jobs. Registering with a `glrt-` token needs GitLab
Runner 15.10 or newer (`gitlab-runner --version`).

## 6. GitLab: the project's settings

- **Settings > CI/CD > Runners:** turn off **Enable instance runners for this project**, so no job
  goes to GitLab's hosted runners (and uses compute minutes).
- **Settings > CI/CD > General pipelines > Timeout:** `30h`.
- **Settings > Repository > Protected branches:** `main` is protected (it is by default).
- **Settings > Repository > Protected tags:** add `v*`, so tagged releases build on the runner.

## 7. The first build

Push the commit with the new CI to `main`. As it changes `.gitlab-ci.yml`, GitLab starts a
pipeline (**Build > Pipelines**): both architectures build on the server from an empty cache, so
the first run takes the longest. Once it passes:

```bash
docker buildx imagetools inspect registry.gitlab.com/nyirsh/vitals-ps3-sdk:latest
```

lists both architectures.

## Keeping it running

- **Disk:** the build cache only grows. To drop what no build has used for 90 days, now and then:

  ```bash
  sudo docker builder prune --force --filter until=2160h
  ```

- **Updates:** `sudo apt-get upgrade` keeps Docker and GitLab Runner current.
- **Back to GitLab's hosted runners:** set the jobs' tags back to `saas-linux-medium-amd64` and
  `saas-linux-medium-arm64`, the `.docker` job's `services` back to `["docker:28-dind"]` with
  `DOCKER_TLS_CERTDIR: "/certs"`, and the timeout to 3h (their limit), as in this file's history.
