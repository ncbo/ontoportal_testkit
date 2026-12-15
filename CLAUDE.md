# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this gem is

`ontoportal_testkit` packages shared Docker-driven test tooling for OntoPortal component repos (`goo`, `ontologies_linked_data`, `ncbo_annotator`, `ncbo_recommender`, `ncbo_cron`, `ontologies_api`). Consumer components gain `test:docker:*` and `test:testkit:*` rake tasks by adding this gem as a dev dependency and loading it from their `Rakefile` or `rakelib/`. There is no application code — the deliverable is rake tasks, compose files, and init templates.

## Common commands

```bash
bundle install
bundle exec rake -T                      # list all tasks
bundle exec standardrb                   # lint (from standard/rake)
bundle exec standardrb --fix             # autofix
bundle exec rake test:testkit:init       # scaffold files in a consumer repo (run with [force] to skip prompts)
bundle exec rake test:testkit:config     # dump resolved ComponentConfig
bundle exec rake test:docker:up:all      # start all backends + dependency services
bundle exec rake "test:docker:down[all]"
bundle exec rake test:docker:fs          # 4store backend: host Ruby, or container if OPTK_RUN_MODE=container
bundle exec rake test:docker:fs:container        # tests inside linux container
bundle exec rake test:docker:fs:container:dev    # faster dev loop (mounted source, cached bundle)
bundle exec rake test:docker:all:container       # all backends in parallel (forks children)
bundle exec rake "test:docker:shell[fs]"         # interactive shell in the test container
```

Docker base-image build (arch + tag args are positional):

```bash
bundle exec rake "test:testkit:docker:build_base[3.4.13,bookworm,ontoportal/testkit-base:ruby3.4.13-bookworm,true]"
```

Maintainer integration smoke (this repo only — not shipped to consumers):

```bash
bundle exec rake test:testkit:integration:goo
bundle exec rake test:testkit:integration:configured   # iterates .ontoportal-testkit.integration.yml
OPTK_COMPONENT_PATH=../goo bundle exec rake test:testkit:integration:component
bundle exec rake test:testkit:integration:stack:ontologies_linked_data   # validate an OLD ref against its dependents
bundle exec rake test:testkit:integration:stack:goo
bundle exec rake test:testkit:integration:stack:sparql_client            # alias: test:testkit:integration:sparql_client
```

`test:testkit:integration:stack:<gem>` runs `StackWalk` (`stack_walk.rb`; vendoring in `override_vendoring.rb`,
process helpers shared with the smoke runner in `integration_shell.rb`). It walks every library above the gem in
`StackWalk::TARGETS` (sparql-client -> goo -> OLD), then `StackWalk::APPS`. For each component it vendors the gem under test and this testkit into the
copy under `.optk-overrides/`, rewrites their Gemfile entries to `path:`, unlocks just those gems,
checks `bundle info --path` resolves to the vendored copies, then runs the backend tasks. Components without `ontoportal_testkit` in
their Gemfile, or that don't source the gem from git, are reported as skipped rather than run
against the locked version. Env vars are `OPTK_<KEY>_*` with `<KEY>` from `StackWalk::TARGETS`
(`OLD`, `GOO`, `SPARQL_CLIENT`); see the README and `docs/cross-stack-testing-proposal.md`.
The plain smoke runner (`IntegrationTasks`, `integration_tasks.rb`) vendors just this testkit the same way.
Vendoring (not Bundler `local.<gem>` settings) is what lets `:container` tasks, the default, see the
overrides: the image's `bundle install` never reads host `.bundle/config`, so both runners also add
`COPY .optk-overrides` to the copy's rendered Dockerfile. Child processes run under
`Bundler.with_unbundled_env`; without it they inherit the testkit's own BUNDLE_GEMFILE.

This gem has no unit test suite. Behavior is validated two ways: the integration smoke tasks above, driven end-to-end through a cloned or copied consumer repo, and `test:testkit:integration:compose_ports` — a pure `docker compose config` contract check over the packaged compose files that needs no consumer, no containers, and no scaffold files. The contract check is the only guard on commit 895b01a (the `ports: !override []` fix) and on `base.yml` ↔ `BACKENDS` port drift; it lives in `ComposeContract` and calls `DockerTasks#published_ports_for`, the same derivation the port preflight uses, so the two cannot drift apart.

## Architecture

### Task loading boundary (important)

`lib/ontoportal/testkit/tasks.rb` defines `COMPONENT_TASK_FILES` — an explicit allowlist of `.rake` files loaded when a consumer does `require "ontoportal/testkit/tasks"`. Only `base_image.rake`, `config.rake`, `docker_based_test.rake`, `init.rake`, `ontology_debug.rake` cross that boundary. `integration_smoke.rake` is intentionally excluded and only loads in this repo via its own `rakelib/`. When adding a new task file, decide which side it belongs on and update `COMPONENT_TASK_FILES` if it's component-facing.

Prefer adding maintainer-only tasks to the existing `integration_smoke.rake` over creating a new `.rake` file — that keeps them off the allowlist by construction with no new decision to make (this is why `compose_ports` lives there). Note the corollary: `run_testkit_task_or_abort!` (`integration_shell.rb`, used by `integration_tasks.rb`) drives tasks inside a consumer via `require "ontoportal/testkit/tasks"`, so it can only invoke *allowlisted* tasks. A maintainer-only task has to run in this repo's own rake process.

Rake does not auto-discover task files inside a gem's `rakelib/`, so `tasks.rb` explicitly `add_import`s each allowlisted file and re-invokes `load_imports` (guarded via `send` for Capistrano compatibility — see 3725d29).

### Compose file layering

`rakelib/docker_based_test.rake` composes each invocation from four directories under `docker/compose/`:

- `base.yml` — always included; defines `test-container`, `redis-ut`, `solr-ut`, and all backend services gated by compose profiles (`fs`, `ag`, `vo`, `gd`, `container`). `test-container` lists `TESTKIT_BASE_IMAGE` as a bare build arg on purpose: it is only passed when set in the environment. `compose_base` sets it to the image picked from `.ruby-version` (see Base image below); when there is nothing to pass (a `.ruby-version` no official ruby image has), the consumer Dockerfile's own `ARG` default applies. Don't give it a fallback value in `base.yml` — that would hide that case behind one fixed Ruby. `compose_base` unsets it when empty, since an empty value would reach `FROM` as a blank image name.
- `backends/<key>.yml` — only added in `:container` mode; wires backend hostname/port env into `test-container`.
- `services/<name>.yml` — one per entry in `dependency_services` (e.g. `mgrep.yml`). Independent of backend choice.
- `runtime/no-ports.yml` + `runtime/no-ports-<service>.yml` — only in `:container` mode; strips host port bindings so parallel backend runs don't collide.

Compose **concatenates** sequence-valued keys across `-f` files rather than replacing them — this affects `ports`, `expose`, `external_links`, `dns`, `dns_search`, and `tmpfs`. An override that wants to *remove* one of those must tag it (`ports: !override []`, or `!reset` to drop the key entirely); a bare `ports: []` merges into the base list and silently does nothing. That was the bug in `runtime/no-ports*.yml`: the files existed and were passed to compose, but host ports stayed bound. `!override` needs Compose v2.24.0+ (see README requirements). Verify any change here with `docker compose -f ... config` and confirm no `published:` entries survive — nothing in CI binds these ports, so a regression only surfaces on a dev machine running two components at once.

Profile selection mirrors this: `selected_profiles(key, container:)` returns `[backend, "container"?, *dependency_services]`.

### Host port safety

`compose_up` is the single funnel for every task that starts containers, so the host-port preflight
lives there rather than at call sites. That is also what makes it *correct* for
`with_container_stack`, which passes a narrowed profile list (`profiles - ["container"]`) — deriving
the port set from `compose_up`'s own `profiles:` argument is automatically right, where deriving it
at the call site would use the wrong list.

- `configured_port_bindings` gets the expected ports from `docker compose config --format json` over
  the same file set and profiles. So `base.yml` stays the single source of truth, and `:container`
  mode is inert by construction — `runtime/no-ports*.yml` strip every `ports` entry, so the set is
  empty and the preflight returns early.
- **Preflight** (`ensure_host_ports_available!`): a `TCPServer` bind probe on both `0.0.0.0` and
  `[::]`, counting **only** `EADDRINUSE` as a conflict — IPv6 being unavailable or a sandboxed bind
  means "unknown, allow through", because a false positive blocks a legitimate run while a false
  negative just defers to compose's own bind error. `docker ps --filter publish=` attributes each
  conflict, and **suppresses it when the holder's `com.docker.compose.project` equals our
  `compose_scope`** — without that, `up[fs]` → `test:docker:fs` would abort on its own stack.

Why it matters: [moby/moby#51758](https://github.com/moby/moby/issues/51758) (open as of Engine
29.x). A container whose first start fails on a port conflict has `NetworkSettings.Networks` wiped by
the daemon's rollback, and every later start attaches no networking at all; the container-local
healthchecks in `base.yml` still pass, so `up --wait` reports the stack healthy while nothing is
reachable from the host. The preflight keeps that first failure from happening, and
`remove_created_containers!` removes any container of the project still in `created` state before
the next `up`, so one that does fail can't be resurrected. Only `created` containers go: they never
ran, so no logs are lost, and a failed run's exited containers stay for inspection. An earlier
version tore down the whole project after a failed `up` and re-checked published ports after `up`
with a `--force-recreate` retry; both were dropped as more machinery than the trigger needs.

**Never pass `--remove-orphans` by default.** `with_container_stack` calls `compose_up` without the
`container` profile, which makes `test-container` an orphan candidate; compose excludes
`com.docker.compose.oneoff=True` containers today, but that is an undocumented implementation
detail, not a contract.

### Compose project scoping

`compose_scope_name(key:, container:)` returns something like `goo-fs-container`, used as `docker compose -p <scope>`. This is what allows `test:docker:all:container` to fork one child process per backend and have them run in parallel without container/network name collisions. Any new task that brings up containers must derive its scope the same way, or concurrent runs will clobber each other.

`compose_base` also exports `OPTK_TESTKIT_ROOT` so compose files can mount gem-packaged fixtures (e.g. `docker/fixtures/backends/virtuoso_initdb_d`) using an absolute path resolved at the gem's install location, not the consumer's CWD.

### Run mode

The bare `test:docker:<backend>` task goes through `DockerTasks#run_backend`, which runs host Ruby unless `OPTK_RUN_MODE=container`, in which case it runs the `:container` path. Values match the CI workflow's `OPTK_CI_RUN_MODE` (`native` | `container`), but the default here stays `native` so nothing changes for anyone who doesn't set it; CI and the integration runners call `:container` tasks explicitly and don't depend on it.

### Dev-mode flags

`container_dev_mode?` (via `OPTK_TEST_DOCKER_CONTAINER_DEV_MODE=1`, set by `*:container:dev` wrappers) is a meta-flag that flips three others to their dev defaults:

- `OPTK_TEST_DOCKER_CONTAINER_BUILD=0` (skip `--build`)
- `OPTK_TEST_DOCKER_CONTAINER_MOUNT_WORKDIR=1` (bind-mount `$PWD:/app`)
- `OPTK_TEST_DOCKER_CONTAINER_BUNDLE_VOLUME=1` (named volume at `/usr/local/bundle`)

Each of these can be set individually when you want partial dev behavior.

### Config resolution

`Ontoportal::Testkit::ComponentConfig` reads `.ontoportal-testkit.yml` from the consumer's CWD; `IntegrationConfig` reads `.ontoportal-testkit.integration.yml` from *this gem's root* (maintainer-only). Both use `YAML.safe_load` with no permitted classes — keep configs to plain scalar/hash/array YAML.

### Init scaffolding

`test:testkit:init` renders five files into a consumer repo from `templates/init/`: the component config, a thin static `Dockerfile` that `FROM`s `${TESTKIT_BASE_IMAGE}` (written at the config's `dockerfile` path, default `Dockerfile`; skipped when `target:` is set, since that Dockerfile is the component's own), the `rakelib/ontoportal_testkit.rake` loader, a GitHub Actions workflow, and a `.github/dependabot.yml` that keeps that workflow's actions current. The Dependabot file is written only when missing, never overwritten (not even by `init[force]`), since it is repo-wide and may hold other ecosystems or a `target-branch`. This repo's own `.github/dependabot.yml` also watches `templates/init/.github/workflows/`, so the templates get the same bumps. Re-running init keeps the existing config's settings (init env vars such as `COMPONENT_NAME`, which the stack walk sets, still win). `required_scaffold_paths` (config + the `dockerfile` it names) are preflight-checked before any `test:docker:*` task runs; missing files abort with a pointer to `init`, and `warn_ruby_drift` warns about places that would use a Ruby other than `.ruby-version`.

### Base image

`BaseImage` (`base_image.rb`) owns the `ontoportal/testkit-base:ruby<version>-<distro>` naming and the `docker buildx build` command. `ComponentConfig#base_image` is `base_image:` or the tag for the exact `.ruby-version` (bookworm); `DockerTasks#base_image` lets a non-empty `TESTKIT_BASE_IMAGE` env win, and `compose_base` passes the result as the `TESTKIT_BASE_IMAGE` build arg. `ensure_base_image!` runs before container tasks (once in the parent for `all:container`, which sets `OPTK_BASE_IMAGE_READY` so the children skip it): local image, else `docker pull`, else a local build from `docker/base/Dockerfile`. Docker Hub is a cache, not a requirement; only our own tags are pulled/built, other images are left to Docker, and nothing happens when the test Dockerfile has no `ARG TESTKIT_BASE_IMAGE`. A locally built image only reaches compose through a buildx builder with the `docker` driver (`docker-container` builders read FROM images from the registry, not the local store), so `ensure_base_image!` checks the active driver and aborts before a local build that compose couldn't use.

Running `init` without `[force]` prints a diff against existing files and prompts interactively before overwriting. Integration smoke runs pass `[force]` to avoid the prompt.

### Backend matrix

`BACKENDS` (in `docker_based_test.rake`) is the single source of truth for the four backends and the host-side env vars (`GOO_BACKEND_NAME`, `GOO_PORT`, `GOO_PATH_*`) that `run_host_tests` exports before invoking `Rake::Task["test"]`. `backend_label` maps keys to display names. Changing a backend means touching this hash, the matching `docker/compose/backends/<key>.yml`, and the service definition in `base.yml`.

## Conventions

- Ruby 3.1+ (`required_ruby_version`).
- Lint with `standardrb` — the `Rakefile` loads `standard/rake`, so `rake standard` also works.
- Shell out via the helpers on `DockerTasks`: `shell!` echoes and aborts on failure, and `capture` returns `[stdout, success, stderr]` without echoing (for the preflight and `created`-container sweep, which run on every `up`). There is deliberately no `capture!` — every caller wants its own failure policy. Use `Shellwords.escape` for any path interpolated into a compose command.
- **Any** raw compose invocation must go through `compose_base`, which exports `OPTK_TESTKIT_ROOT`. `base.yml` declares `${OPTK_TESTKIT_ROOT:?…}`, so a bare `docker compose` call hard-fails with `error while interpolating services.virtuoso-ut.volumes.[]: required variable OPTK_TESTKIT_ROOT is missing a value`.
- Env-var overrides are prefixed `OPTK_` (testkit) or `GOO_` (backend wiring consumed by the component's test code).
