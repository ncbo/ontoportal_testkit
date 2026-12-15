# OntoPortal Testkit

Shared development gem for Docker-driven backend dependencies across OntoPortal components.

## Scope

This toolkit is intended to reduce copy/paste across related repos by packaging common development tooling in one place:

- Reusable `rake test:docker:*` task logic
- Shared backend profile conventions (`fs`, `ag`, `vo`, `gd`)
- Per-component overrides via `.ontoportal-testkit.yml`

## Requirements

- Docker Compose **v2.24.0 or newer**. The `runtime/no-ports*.yml` overrides use the
  `!override` merge tag, which older versions do not understand — `test:docker:*:container`
  runs will fail with a YAML parse error on those files.

## Planned Usage

In consumer components (`goo`, `ontologies_linked_data`, `ncbo_annotator`, `ncbo_recommender`, `ncbo_cron`, `ontologies_api`):

1. Add this gem as a development dependency in `Gemfile`.
2. Initialize scaffold files in the component root:

```bash
bundle exec rake test:testkit:init
```

This creates `.ontoportal-testkit.yml`, `Dockerfile`, `rakelib/ontoportal_testkit.rake` (task loader), `.github/workflows/testkit-unit-tests.yml`, and `.github/dependabot.yml` (weekly grouped GitHub Actions updates) if missing.
Re-running it shows a diff for each file that differs and asks before overwriting (`init[force]` overwrites without asking), except `.github/dependabot.yml`: that file is the repo's own once it exists, so init never touches it again.
If `./Dockerfile` already builds something else (e.g. a production image), set `dockerfile:` in `.ontoportal-testkit.yml` (or `DOCKERFILE=` at init) to use another path for the test image.
If the test image is a stage of a multi-stage Dockerfile, name it with `target:`; without it the last stage is built.
With `target:` set, that Dockerfile is the component's own, so `init` keeps it rather than writing the template there.
Re-running `init` keeps the existing `component_name:`, `app_service:`, `dockerfile:`, `target:`, `base_image:`, `backends:` and `dependency_services:`; the init env vars (`COMPONENT_NAME`, `APP_SERVICE`, `DOCKERFILE`, `DEPENDENCY_SERVICES`) still override them.
If you do not want the `rakelib` loader file, you can instead add this in component `Rakefile`:

```ruby
require "ontoportal/testkit/tasks"
```

Requiring `ontoportal/testkit/tasks` loads the component-facing `ontoportal_testkit` rake tasks from this gem (init/config/base-image/docker tasks) into the consumer component.
The docker tasks use the compose files packaged inside this gem (`docker/compose/base.yml` and `docker/compose/**/*.yml`), not compose files from the consumer repo.
Compose commands use component name from `.ontoportal-testkit.yml` (`component_name`) via `docker compose -p`, so container/network names reflect the consumer component.
For backend-scoped runs, compose scope names are suffixed per backend (and `-container` for container runs) so different backend runs can execute in parallel without collisions.

This is intentionally a practical first step. It does not yet attempt to fully centralize all CI behavior for all components.

## Dependency Services

Component-specific dependency services (for example `mgrep`) are configured independently from triplestore backend selection.

- Backend remains one of: `fs`, `ag`, `vo`, `gd`
- Dependency services are listed in `.ontoportal-testkit.yml` under `dependency_services`
- Service override files are loaded from `docker/compose/services/<service>.yml`
- `test:testkit:init` scaffolds `dependency_services: [mgrep]` by default (set `DEPENDENCY_SERVICES=` to scaffold none)

## Base Image

Container runs build the component's test image `FROM ontoportal/testkit-base:ruby<version>-bookworm`, with
`<version>` taken from the component's `.ruby-version` (e.g. `3.4.13`). `.ruby-version` is the only place a
component sets its Ruby: a bump there changes the container's Ruby on the next `test:docker:*:container` run,
with no re-init and no image to publish first.

Before a container run the testkit makes sure that image exists: it uses a local copy, else pulls it from
Docker Hub, else builds it for this machine from the gem's `docker/base/Dockerfile` (a few minutes, once per
machine and Ruby version). Docker Hub is only a cache, so publishing a version saves that first build, which
matters most in CI where runners start empty.

The testkit doesn't refresh an image it finds locally. After a testkit release changes `docker/base/Dockerfile`,
or a tag is republished, remove the local copy (`docker image rm ontoportal/testkit-base:ruby3.4.13-bookworm`) or
rebuild it with `build_base` below.

A locally built base image only reaches the test build through a buildx builder with the `docker` driver (the
default). A `docker-container` builder (from `docker buildx create --use` or `docker/setup-buildx-action`) reads
`FROM` images from Docker Hub, not from the local image store. If `docker buildx ls` marks one as active, switch back
(`docker buildx use default`) or unset `BUILDX_BUILDER`; the testkit stops before building an image that builder
couldn't use.

The testkit only manages the base image when the test Dockerfile declares `ARG TESTKIT_BASE_IMAGE`. A Dockerfile
with its own `FROM` (e.g. a component's multi-stage Dockerfile used with `target:`) is left alone.

To use another image, set `base_image:` in `.ontoportal-testkit.yml` or export `TESTKIT_BASE_IMAGE`; the
environment wins. The testkit only pulls or builds its own `ontoportal/testkit-base` tags; other images are
left to Docker.

Without a `.ruby-version` the testkit uses Ruby 3.4.13 (`BaseImage::DEFAULT_RUBY_VERSION`).

Build a base image yourself (defaults to `.ruby-version` and bookworm; loads it into the local Docker):

```bash
bundle exec rake test:testkit:docker:build_base
bundle exec rake "test:testkit:docker:build_base[3.4.13]"
```

To push a multi-arch (`linux/amd64`, `linux/arm64/v8`) manifest to Docker Hub, pass `push=true`:

```bash
bundle exec rake "test:testkit:docker:build_base[3.4.13,bookworm,ontoportal/testkit-base:ruby3.4.13-bookworm,true]"
```

The JRE comes from Debian, which ships one Java LTS per release (bookworm: 17, trixie: 21). When building
for another distro, set `OPTK_JAVA_PACKAGE` to a JRE package that exists there, e.g.
`OPTK_JAVA_PACKAGE=openjdk-21-jre-headless` for trixie.

Published base images:

| Tag | Ruby | Debian | Java | Status |
|---|---|---|---|---|
| `ruby3.4-bookworm` | 3.4.13 | bookworm | OpenJDK 17 | legacy major.minor tag; no longer used by the testkit |
| `ruby3.2-bullseye` | 3.2.9 | bullseye | OpenJDK 11 | frozen: still pullable, but no longer rebuildable since bullseye's security repository moved off `deb.debian.org` |

GitHub Actions workflow:

- File: `.github/workflows/publish-base-image.yml`
- Publishes on GitHub Release (`published`) or manual dispatch
- Supports manual dispatch with `ruby_version` (exact, e.g. `3.4.13`), `distro`, `java_package`, `tag_latest`, `push_image`
- Docker Hub repo: `ontoportal/testkit-base`
- Tags `ruby<version>-<distro>` (e.g. `ruby3.4.13-bookworm`); a release also tags `<release>-ruby<version>-<distro>`
- `latest` (the plain `docker build` default in scaffolded Dockerfiles) moves on releases and on dispatches with `tag_latest=true`

Validation workflow:

- File: `.github/workflows/validate-base-image.yml`
- Runs on pull requests and only builds the base image (no push)

Required repository secrets:

- `DOCKERHUB_USERNAME`
- `DOCKERHUB_TOKEN`

Dependabot:

- File: `.github/dependabot.yml`
- Weekly grouped `github-actions` updates for this repo's own workflows and for the workflow templates under `templates/init/.github/workflows/`, so the files `test:testkit:init` scaffolds stay on current action versions

Consumer component `Dockerfile` pattern. It must take its base from the `TESTKIT_BASE_IMAGE` build arg; the
default only applies to a plain `docker build`:

```dockerfile
ARG TESTKIT_BASE_IMAGE=ontoportal/testkit-base:latest
FROM ${TESTKIT_BASE_IMAGE}

WORKDIR /app
COPY Gemfile* *.gemspec ./
RUN bundle install --jobs 4 --retry 3
COPY . ./
CMD ["bundle", "exec", "rake"]
```

Dockerfiles scaffolded by earlier versions (`ARG RUBY_VERSION=3.4` and a `TESTKIT_BASE_IMAGE` built from it)
keep working: the testkit passes `TESTKIT_BASE_IMAGE`, so their `RUBY_VERSION` default is no longer used.
The testkit also passes the full `.ruby-version` as the `OPTK_RUBY_VERSION` build arg for Dockerfiles that read it.

Docker tasks warn (without failing) when something would use a Ruby other than `.ruby-version`: a test
Dockerfile without `ARG TESTKIT_BASE_IMAGE`, or a workflow under `.github/workflows/` that sets its own
`ruby-version:` instead of `ruby-version: .ruby-version`.

## Local Development

Initialize scaffold files before running docker tasks in this repo:

```bash
bundle exec rake test:testkit:init
```

If the test Dockerfile or `.ontoportal-testkit.yml` is missing, `test:docker:*` tasks will stop and remind you to run init.

```bash
cd ontoportal_testkit
bundle install
bundle exec rake -T
bundle exec rake test:docker:up:all
bundle exec rake test:docker:all:container
bundle exec rake "test:docker:down[all]"
```

`test:docker:shell`, `shell:dev` and `up` use Virtuoso (`vo`) when you don't name a backend. Set `OPTK_TEST_DOCKER_BACKEND` to `ag`, `fs`, `vo` or `gd` to change that.

### Host Ruby or container

Each backend task comes in two modes:

- `test:docker:fs` runs the tests on your host Ruby against backends that publish fixed host ports (6379, 8983, 9000, ...). Two components can't run this way at the same time.
- `test:docker:fs:container` runs the tests inside the test container. Nothing is published on the host, so several components (and backends) can run at once. CI uses this mode.

To make the bare tasks run in a container on your machine, set:

```bash
export OPTK_RUN_MODE=container   # default: native (host Ruby)
```

`test:docker:fs` then behaves like `test:docker:fs:container`; add `OPTK_TEST_DOCKER_CONTAINER_DEV_MODE=1` for the dev loop below. The explicit `:container` tasks ignore the variable, and `up` and `up:all` always publish host ports. The values are the same as the CI workflow's `OPTK_CI_RUN_MODE`.

The variable reaches every bare backend task your shell runs, including ones named in `OPTK_INTEGRATION_RAKE_TASKS`. Unset it (or set `native`) when you mean to check host-Ruby compatibility.

### Faster Linux Docker test loop

By default, `test:docker:*:container` runs with `docker compose run --build`, which ensures a fresh image but adds rebuild overhead.
You can enable a faster dev loop with mounted source and cached gems using dedicated dev aliases:

```bash
bundle exec rake test:docker:fs:container:dev
bundle exec rake test:docker:all:container:dev
bundle exec rake "test:docker:shell:dev[fs]"
```

Dev aliases enable `OPTK_TEST_DOCKER_CONTAINER_DEV_MODE=1`, which implies:

- `OPTK_TEST_DOCKER_CONTAINER_BUILD=0` (skip `--build`)
- `OPTK_TEST_DOCKER_CONTAINER_MOUNT_WORKDIR=1` (mount current repo at `/app`)
- `OPTK_TEST_DOCKER_CONTAINER_BUNDLE_VOLUME=1` (named volume at `/usr/local/bundle`)

You can also set these flags independently if you only want part of the behavior.

Dev mode reuses the existing test image and its gem volume, so after a `.ruby-version` bump run one
`test:docker:<backend>:container` (without `:dev`) to rebuild the image on the new Ruby, and remove the gem
volume (`docker volume rm <component>-<backend>-container-bundle`) so gems are reinstalled for it.

### Host Port Conflicts

Host-Ruby tasks (`test:docker:fs`, `test:docker:up[fs]`, …) publish backend ports on the host so
your local Ruby can reach them. (`test:docker:<backend>` is a host-Ruby task unless it has been
switched to run in a container.) Running two OntoPortal components at once therefore collides:

| Task | Host ports published |
| --- | --- |
| `test:docker:fs` / `up[fs]` | 6379, 8983, 9000 |
| `test:docker:ag` / `up[ag]` | 6379, 8983, 10035 |
| `test:docker:vo` / `up[vo]` | 1111, 6379, 8890, 8983 |
| `test:docker:gd` / `up[gd]` | 6379, 7200, 7300, 8983 |
| `test:docker:up:all` | all eight of the above |
| `mgrep` dependency service | adds 55556 |

`compose_up` checks those ports before starting anything and aborts naming the container and
compose project holding each one, rather than letting compose fail with a bare bind error:

```
Host port conflict(s) detected before `docker compose up` (project ontologies_linked_data-fs):

  8983   held by container goo-fs-solr-ut-1 (compose project: goo-fs, service: solr-ut)

Free those ports, or stop the other stack(s):
  docker compose -p goo-fs down
```

Ports held by your own component's already-running stack are not treated as conflicts, so
`up[fs]` followed by `test:docker:fs` works as expected.

**Container-mode tasks publish nothing on the host and are the recommended way to run two
components at the same time:**

```bash
bundle exec rake test:docker:fs:container
```

or, to make the bare tasks do that, `export OPTK_RUN_MODE=container` (see [Host Ruby or container](#host-ruby-or-container)).

One escape hatch, off by default: `OPTK_TEST_DOCKER_SKIP_PORT_CHECKS=1` skips the preflight, and
`docker compose up` will then fail on bind instead.

#### Why the check exists

[moby/moby#51758](https://github.com/moby/moby/issues/51758) (unfixed as of Docker Engine 29.x): a
container whose first start fails on a port conflict loses its network config, and every later
start attaches no networking at all. Because the backend healthchecks in `base.yml` are
container-local, `docker compose up --wait` then reports the stack **healthy while nothing is
reachable from the host**. Catching the conflict before `up` keeps that from happening, and every
`up` first removes any of the project's containers still in that `created` state, so one that does
fail can't come back portless. Those containers never started, so no logs are lost.

## Debug an Ontology Against Real Data

These tasks let you troubleshoot `ontologies_linked_data` (or any component that participates in ontology processing) end-to-end against a real remote ontology, without rsyncing a production repository folder.

Topology: fully-local stack (triplestore + Redis + Solr from `test:docker:up:all`) plus `ncbo_cron`'s existing `bin/ncbo_ontology_{import,pull,process}` CLIs. The importer pulls the `Ontology` + `OntologySubmission` records from a remote BioPortal API into the local triplestore and points `pullLocation` at the remote download URL; a subsequent `pull` + `process` fetches the file over HTTPS and runs the full processing pipeline locally. Entirely isolated from the source portal — safe to mutate, repeatable, and driven by public APIs.

Requires a local `ncbo_cron` checkout (sibling to the consumer component by default) whose `config/config.rb` points at localhost for the triplestore / Redis / Solr ports used by `test:docker:up:all`.

### Daily loop

Run these from a consumer component repo (e.g. `ontologies_linked_data`):

```bash
export OPTK_SOURCE_PORTAL_APIKEY=<your-apikey>

bundle exec rake test:testkit:local:up                                   # once per session
bundle exec rake 'test:testkit:ontology:import[DOID]'                    # once per ontology
bundle exec rake 'test:testkit:ontology:process[DOID]'                   # repeat to iterate
```

Iterate on `ontologies_linked_data` changes by re-running `ontology:process` — no re-import needed.

Tear down with `bundle exec rake 'test:docker:down[all]'`; the triplestore is disposable.

### Env vars

- `OPTK_SOURCE_PORTAL_APIKEY` — **required**. An apikey for the remote BioPortal API.
- `OPTK_SOURCE_PORTAL_URL` — remote BioPortal API base URL. Default: `https://data.bioontology.org`.
- `OPTK_ADMIN_USER` — username that administers imported ontologies. Default: `admin` (seeded automatically by `test:testkit:local:up`).
- `OPTK_NCBO_CRON_PATH` — absolute path to your local `ncbo_cron` checkout. Default: sibling `../ncbo_cron` (and also probes the current working directory).

## Integration Smoke Test Against a Real Component

These integration smoke tasks are maintainer-focused for the `ontoportal_testkit` repo.
They are not loaded by default in consumer component repos via `require "ontoportal/testkit/tasks"`.

You can run an opt-in smoke test against a local component checkout (for example `goo`) using a temporary copy, so your original checkout is not modified:

```bash
OPTK_COMPONENT_PATH=../goo bundle exec rake test:testkit:integration:component
```

This testkit's working tree (uncommitted edits included) is vendored into the copy under `.optk-overrides/ontoportal_testkit`, the copy's `Gemfile` entry is rewritten to a `path:` source, and the copy's rendered `Dockerfile` gets a `COPY .optk-overrides` line, so container tasks test your local testkit without pushing it. The component's `Gemfile` must already declare `ontoportal_testkit` on one line from a `git:`/`github:` source.

By default, this runs `test:docker:fs:container` in the temporary component copy.
You can override the task list:

```bash
OPTK_COMPONENT_PATH=../goo \
OPTK_INTEGRATION_RAKE_TASKS=test:docker:fs,test:docker:ag \
bundle exec rake test:testkit:integration:component
```

If the component is not yet compatible with your host Ruby test stack, keep it container-only:

```bash
OPTK_INTEGRATION_RAKE_TASKS=test:docker:fs:container \
bundle exec rake test:testkit:integration:goo
```

You can also run smoke tests directly against fresh component clones:

```bash
bundle exec rake test:testkit:integration:goo
bundle exec rake test:testkit:integration:ontologies_linked_data
bundle exec rake test:testkit:integration:ontologies_api
```

Or run all components listed in `.ontoportal-testkit.integration.yml`:

```bash
bundle exec rake test:testkit:integration:configured
```

Config example:

```yaml
repo_org: ncbo
components:
  - goo
  - ontologies_linked_data
  - ontologies_api
```

This file is intended for maintaining `ontoportal_testkit` itself.
It is not required for regular component usage of testkit tasks.

### Compose Port Contract Check

Verifies the packaged compose files publish exactly the expected host ports for every backend in
both modes — in particular that `:container` mode publishes **nothing**, which is what keeps
parallel runs from colliding:

```bash
bundle exec rake test:testkit:integration:compose_ports
```

Pure `docker compose config`: creates no containers, binds no ports, pulls no images, and needs no
scaffold files, so it is safe to run anywhere docker is installed. It also catches drift between
`base.yml` and the `BACKENDS` matrix in `docker_tasks.rb`.

Config example:

```yaml
repo_org: ncbo
components:
  - goo
  - ontologies_linked_data
  - ontologies_api
```

This file is intended for maintaining `ontoportal_testkit` itself.
It is not required for regular component usage of testkit tasks.

### Cross-stack: test a change against its dependents

When you change `ontologies_linked_data`, `goo` or `sparql-client`, run the components that depend on it against your checkout:

```bash
bundle exec rake test:testkit:integration:stack:ontologies_linked_data   # api, annotator, recommender, cron
bundle exec rake test:testkit:integration:stack:goo                      # OLD + the above
bundle exec rake test:testkit:integration:stack:sparql_client            # goo + all of the above
```

Each component is copied (sibling checkout under `../`, else cloned) into a tmpdir. The gem under test and this testkit are vendored into the copy under `.optk-overrides/` (their working trees: uncommitted edits and untracked, non-ignored files included), the copy's `Gemfile` entries are rewritten to `path:` sources, and the copy's tests run. The walk prints where each overridden gem loads from and fails the component if it isn't the vendored copy. A component is **skipped**, not failed, when it isn't on the testkit yet or doesn't source the gem from git (the override can't reach it); the summary lists passed, failed and skipped separately, and a run where everything was skipped fails.

Env vars, with `<KEY>` = `OLD`, `GOO` or `SPARQL_CLIENT`:

- `OPTK_<KEY>_PATH` — checkout of the gem under test (default: sibling `../<gem>`)
- `OPTK_<KEY>_REPO_BRANCH` / `OPTK_<KEY>_REPO_REF` / `OPTK_<KEY>_REPO_URL` — clone a branch or SHA instead
- `OPTK_<KEY>_COMPONENTS` — comma-separated walk, overriding the default list (the libraries above the gem in `StackWalk::TARGETS`, then `StackWalk::APPS`)
- `OPTK_<OTHER_KEY>_PATH` (or `_REPO_BRANCH` / `_REPO_REF` / `_REPO_URL`) — also override another stack gem, for a change that spans repos
- `OPTK_STACK_BASE`, `OPTK_INTEGRATION_RAKE_TASKS` (default `test:docker:fs:container`), `OPTK_INTEGRATION_FAIL_FAST`

Container tasks are the default: the vendored overrides are in the build context and the walk adds a `COPY .optk-overrides` line to the copy's rendered `Dockerfile`, so the image's `bundle install` uses them, and no host ports are bound, so the walk can run beside other test stacks. Host tasks (`test:docker:<backend>`) also work but bind the backends' usual host ports (6379, 8983, 9000, ...). Either way the host runs `bundle install` for each component, since the rake tasks that drive Docker run there.

```bash
OPTK_OLD_REPO_BRANCH=my-feature \
OPTK_INTEGRATION_RAKE_TASKS=test:docker:fs:container,test:docker:ag:container \
bundle exec rake test:testkit:integration:stack:ontologies_linked_data
```

Optional clone controls:

- `OPTK_COMPONENT_REPO_ORG` (default: `ncbo`; for example set to `agroportal`)
- `OPTK_COMPONENT_REPO_URL` (explicit URL override; if set, takes precedence over org/repo naming)
- `OPTK_COMPONENT_REPO_REF` (branch/tag/commit to checkout; takes precedence)
- `OPTK_COMPONENT_REPO_BRANCH` (branch name to checkout when `OPTK_COMPONENT_REPO_REF` is not set)

Example using a branch:

```bash
OPTK_COMPONENT_REPO_ORG=agroportal \
OPTK_COMPONENT_REPO_BRANCH=my-feature-branch \
bundle exec rake test:testkit:integration:goo
```
