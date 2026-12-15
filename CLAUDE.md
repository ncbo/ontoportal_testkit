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

This gem has no test suite of its own; the integration smoke tasks above are how behavior gets validated, driven end-to-end through a cloned or copied consumer repo.

## Architecture

### Task loading boundary (important)

`lib/ontoportal/testkit/tasks.rb` defines `COMPONENT_TASK_FILES` — an explicit allowlist of `.rake` files loaded when a consumer does `require "ontoportal/testkit/tasks"`. Only `base_image.rake`, `config.rake`, `docker_based_test.rake`, `init.rake` cross that boundary. `integration_smoke.rake` is intentionally excluded and only loads in this repo via its own `rakelib/`. When adding a new task file, decide which side it belongs on and update `COMPONENT_TASK_FILES` if it's component-facing.

Rake does not auto-discover task files inside a gem's `rakelib/`, so `tasks.rb` explicitly `add_import`s each allowlisted file and re-invokes `load_imports` (guarded via `send` for Capistrano compatibility — see 3725d29).

### Compose file layering

`rakelib/docker_based_test.rake` composes each invocation from four directories under `docker/compose/`:

- `base.yml` — always included; defines `test-container`, `redis-ut`, `solr-ut`, and all backend services gated by compose profiles (`fs`, `ag`, `vo`, `gd`, `container`). `test-container` lists `TESTKIT_BASE_IMAGE` as a bare build arg on purpose: it is only passed when set in the environment. `compose_base` sets it to the image picked from `.ruby-version` (see Base image below); when there is nothing to pass (a `.ruby-version` no official ruby image has), the consumer Dockerfile's own `ARG` default applies. Don't give it a fallback value in `base.yml` — that would hide that case behind one fixed Ruby. `compose_base` unsets it when empty, since an empty value would reach `FROM` as a blank image name.
- `backends/<key>.yml` — only added in `:container` mode; wires backend hostname/port env into `test-container`.
- `services/<name>.yml` — one per entry in `dependency_services` (e.g. `mgrep.yml`). Independent of backend choice.
- `runtime/no-ports.yml` + `runtime/no-ports-<service>.yml` — only in `:container` mode; strips host port bindings so parallel backend runs don't collide.

Compose **concatenates** sequence-valued keys across `-f` files rather than replacing them — this affects `ports`, `expose`, `external_links`, `dns`, `dns_search`, and `tmpfs`. An override that wants to *remove* one of those must tag it (`ports: !override []`, or `!reset` to drop the key entirely); a bare `ports: []` merges into the base list and silently does nothing. That was the bug in `runtime/no-ports*.yml`: the files existed and were passed to compose, but host ports stayed bound. `!override` needs Compose v2.24.0+ (see README requirements). Verify any change here with `docker compose -f ... config` and confirm no `published:` entries survive — nothing in CI binds these ports, so a regression only surfaces on a dev machine running two components at once.

Profile selection mirrors this: `selected_profiles(key, container:)` returns `[backend, "container"?, *dependency_services]`.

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

`test:testkit:init` renders four files into a consumer repo from `templates/init/`: the component config, a thin static `Dockerfile` that `FROM`s `${TESTKIT_BASE_IMAGE}` (written at the config's `dockerfile` path, default `Dockerfile`; skipped when `target:` is set, since that Dockerfile is the component's own), the `rakelib/ontoportal_testkit.rake` loader, and a GitHub Actions workflow. Re-running init keeps the existing config's settings (init env vars such as `COMPONENT_NAME`, which the stack walk sets, still win). `required_scaffold_paths` (config + the `dockerfile` it names) are preflight-checked before any `test:docker:*` task runs; missing files abort with a pointer to `init`, and `warn_ruby_drift` warns about places that would use a Ruby other than `.ruby-version`.

### Base image

`BaseImage` (`base_image.rb`) owns the `ontoportal/testkit-base:ruby<version>-<distro>` naming and the `docker buildx build` command. `ComponentConfig#base_image` is `base_image:` or the tag for the exact `.ruby-version` (bookworm); `DockerTasks#base_image` lets a non-empty `TESTKIT_BASE_IMAGE` env win, and `compose_base` passes the result as the `TESTKIT_BASE_IMAGE` build arg. `ensure_base_image!` runs before container tasks (once in the parent for `all:container`, which sets `OPTK_BASE_IMAGE_READY` so the children skip it): local image, else `docker pull`, else a local build from `docker/base/Dockerfile`. Docker Hub is a cache, not a requirement; only our own tags are pulled/built, other images are left to Docker, and nothing happens when the test Dockerfile has no `ARG TESTKIT_BASE_IMAGE`. A locally built image only reaches compose through a buildx builder with the `docker` driver (`docker-container` builders read FROM images from the registry, not the local store), so `ensure_base_image!` checks the active driver and aborts before a local build that compose couldn't use.

Running `init` without `[force]` prints a diff against existing files and prompts interactively before overwriting. Integration smoke runs pass `[force]` to avoid the prompt.

### Backend matrix

`BACKENDS` (in `docker_based_test.rake`) is the single source of truth for the four backends and the host-side env vars (`GOO_BACKEND_NAME`, `GOO_PORT`, `GOO_PATH_*`) that `run_host_tests` exports before invoking `Rake::Task["test"]`. `backend_label` maps keys to display names. Changing a backend means touching this hash, the matching `docker/compose/backends/<key>.yml`, and the service definition in `base.yml`.

## Conventions

- Ruby 3.1+ (`required_ruby_version`).
- Lint with `standardrb` — the `Rakefile` loads `standard/rake`, so `rake standard` also works.
- Shell out via the `shell!` helper in `docker_based_test.rake`; it echoes the command and aborts on failure. Use `Shellwords.escape` for any path interpolated into a compose command.
- Env-var overrides are prefixed `OPTK_` (testkit) or `GOO_` (backend wiring consumed by the component's test code).
