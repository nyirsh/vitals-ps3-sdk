# GitLab CI on a self-hosted runner

GitLab's CI (`.gitlab-ci.yml`) builds the image on your own Debian server rather than on GitLab's
hosted runners: no compute minutes, no 3-hour limit, and the server's Docker keeps the build cache
between runs, so a rebuild only redoes what changed. It's the project's only CI: GitHub mirrors it.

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
- `output_limit = 65536` in this runner's own `[[runners]]` section: a GCC build logs far more
  than the default 4 MB, after which GitLab stops collecting the log ("Job's log exceeded limit"),
  and a failure's error would be in the part that's lost. The value is in kilobytes.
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

## Docker Hub, and GitHub as a mirror

GitLab is the project's home. The GitHub repository only mirrors it, with no CI of its own, and
GitLab's `publish` job copies each image to Docker Hub and GitHub's registry (`ghcr.io`).

1. **The mirror:** in GitLab, **Settings > Repository > Mirroring repositories > Add new**: URL
   `https://github.com/nyirsh/vitals-ps3-sdk.git`, direction **Push**, username and password your
   GitHub username and a fine-grained token for that repository with **Contents: Read and write**;
   **Keep divergent refs** off. Then **Update now**.
2. **Docker Hub:** in GitLab, **Settings > CI/CD > Variables**: `DOCKERHUB_USERNAME` (Visible) and
   `DOCKERHUB_TOKEN` (a Docker Hub access token with Read & Write; Masked and hidden), both
   **Protected**. Delete the same two secrets from the GitHub repository (**Settings > Secrets and
   variables > Actions**), which nothing reads any more.
3. **GitHub's registry:** GitHub's registry takes only classic tokens: **github.com > Settings >
   Developer settings > Personal access tokens > Tokens (classic)**, with the `write:packages`
   scope only. In GitLab: `GHCR_USERNAME` (your GitHub username, Visible) and `GHCR_TOKEN` (the
   token, Masked and hidden), both **Protected**.
4. **Your clone:** push to GitLab only, and let the mirror bring it to GitHub:

   ```bash
   git remote set-url origin git@gitlab.com:nyirsh/vitals-ps3-sdk.git
   ```

   ```bash
   git remote set-url --delete --push origin git@github.com:nyirsh/vitals-ps3-sdk.git
   ```

Without a registry's variables, `publish` skips it. A commit that only changes the CI file or the
docs needs no new image: `[skip ci]` in its message keeps it from starting a build.

## arm64 on an Apple silicon Mac

Under QEMU, arm64 takes about a day whenever the toolchain stages change. A Mac with Apple silicon
builds it natively, in a few hours from an empty cache and minutes from a warm one. The Mac then
carries the `vitals-sdk-arm64` tag instead of the server: while it's off or asleep, `build-arm64`
(and `publish`, which needs it) waits for it, and GitLab may fail it as stuck after some hours.
Retry it from the pipeline once the Mac is back (**Build > Pipelines**, the job's **Retry**).

1. **Docker Desktop** (Settings > Resources): give it most CPUs, at least 8 GB of memory, and a
   virtual disk limit of at least 100 GB. The builder stage needs about 25 GB, and the Mac's own
   disk needs that much free too. `docker system df` shows what Docker holds;
   `docker image prune -a` and `docker volume prune` free what nothing uses.
2. **GitLab Runner:** `brew install gitlab-runner`.
3. **GitLab:** in the project's **Settings > CI/CD > Runners**, create a new project runner as in
   step 4, but tagged `vitals-sdk-arm64` only, and copy its token. Then edit the server's runner
   (its pencil icon) and take `vitals-sdk-arm64` out of its tags, so it only builds amd64.
4. **Register it**, as yourself (no `sudo`: Homebrew's runner runs as your user). Docker Desktop's
   socket is in your home folder; inside its VM, job containers still get `/var/run/docker.sock`:

   ```bash
   gitlab-runner register --non-interactive --url https://gitlab.com --token glrt-REPLACE-ME --executor docker --docker-image docker:28 --docker-host "unix://$HOME/.docker/run/docker.sock" --docker-volumes /var/run/docker.sock:/var/run/docker.sock
   ```

   In `~/.gitlab-runner/config.toml`, set `concurrent = 1` (one build at a time is all the Mac
   needs), `output_limit = 65536` in its `[[runners]]` section (as on the server, step 5), and
   optionally `name = "mac-vitals-sdk-arm64"`. Registered interactively instead
   (`gitlab-runner register` asking each question; executor `docker`, image `docker:28`), the
   runner's `[runners.docker]` section needs the two Docker lines added by hand, or every job fails
   with "failed to connect to the docker API at unix:///var/run/docker.sock":

   ```toml
   host = "unix:///Users/<you>/.docker/run/docker.sock"
   volumes = ["/var/run/docker.sock:/var/run/docker.sock", "/cache"]
   ```
5. **Start it:** `brew services start gitlab-runner` (installed from GitLab's own binary instead:
   `gitlab-runner install` then `gitlab-runner start`; `gitlab-runner restart` after a config
   change). It starts again at each login, and shows online in **Settings > CI/CD > Runners**
   while the Mac is on and Docker Desktop is running.
6. **Sleep:** a Mac that sleeps mid-build fails the job. While a build runs, keep it awake: plugged
   in, with **System Settings > Battery > Options > Prevent automatic sleeping when the display is
   off** on, or `caffeinate -i` in a Terminal until it's done.

## Keeping it running

- **Disk:** the build cache only grows. To drop what no build has used for 90 days, now and then:

  ```bash
  sudo docker builder prune --force --filter until=2160h
  ```

- **Updates:** `sudo apt-get upgrade` keeps Docker and GitLab Runner current.
- **Back to GitLab's hosted runners:** set the jobs' tags back to `saas-linux-medium-amd64` and
  `saas-linux-medium-arm64`, the `.docker` job's `services` back to `["docker:28-dind"]` with
  `DOCKER_TLS_CERTDIR: "/certs"`, and the timeout to 3h (their limit), as in this file's history.
