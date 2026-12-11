# Proposal: Validating a `sparql-client` change across the whole OntoPortal stack

**Status:** Phases 1–2 implemented — `test:testkit:integration:sparql_client` exists (maintainer-only).
Phase 3 (env-driven Gemfile refs in each downstream repo + PR-label CI trigger) deferred.
**Author:** (drafted with Claude Code)
**Date:** 2026-06-21

> **Implemented.** The local runnable described in §4 ships as
> `test:testkit:integration:sparql_client` in `rakelib/integration_smoke.rake`
> (logic in `lib/ontoportal/testkit/integration_tasks.rb`). It is excluded from
> `COMPONENT_TASK_FILES`, so consumers never load it. The reusable GitHub Actions
> workflow (§4.5) and per-repo env-ref plumbing (§5 Phase 3) are not yet built.
> See "Usage" below.
>
> **Generalized.** The walk now takes any stack gem as the thing under test:
> `test:testkit:integration:stack:{sparql_client,goo,ontologies_linked_data}`
> (`sparql_client` above is an alias). Env vars follow `OPTK_<KEY>_*` with
> `<KEY>` = `SPARQL_CLIENT`, `GOO` or `OLD`; dependents that aren't on the
> testkit or don't source the gem from git are reported as skipped. See the
> README's "Cross-stack" section.
>
> **Vendored overrides, not `local.<gem>`.** Real runs showed the Bundler
> local-override design in §2.3/§4.3 doesn't hold: `:container` tasks build an
> image whose `bundle install` reads `Gemfile.lock` and never sees host
> `.bundle/config`, so they tested the locked version and could pass falsely;
> and Bundler refuses a local override whose checkout lacks the locked revision
> (e.g. OLD develop vs. a lock pinning master), which `disable_local_branch_check`
> doesn't cover. The walk now copies each override's working tree into the
> component copy under `.optk-overrides/`, rewrites the Gemfile entry to `path:`,
> stages it in the copy's Dockerfile, and checks `bundle info --path` before
> running. Sections 2.3 and 4.3 describe the superseded approach.

## Usage (implemented task)

```bash
# Local sibling mode (primary): test the ../sparql-client checkout against the
# whole stack. Components are auto-resolved to sibling checkouts under the parent
# dir; any not checked out locally are cloned from the org.
bundle exec rake test:testkit:integration:sparql_client

# Narrow the walk + pick the backend(s) run inside each component:
OPTK_SPARQL_CLIENT_COMPONENTS=goo,ontologies_linked_data \
OPTK_INTEGRATION_RAKE_TASKS=test:docker:fs:container,test:docker:vo:container \
bundle exec rake test:testkit:integration:sparql_client

# Clone-mode: validate a specific sparql-client branch/SHA (for CI):
OPTK_SPARQL_CLIENT_REPO_BRANCH=drop-dead-unions-with-bind \
bundle exec rake test:testkit:integration:sparql_client

# Co-test a goo / OLD branch the change depends on:
OPTK_GOO_PATH=../goo OPTK_OLD_PATH=../ontologies_linked_data \
bundle exec rake test:testkit:integration:sparql_client
```

Env vars: `OPTK_SPARQL_CLIENT_PATH` | `OPTK_SPARQL_CLIENT_REPO_BRANCH` / `_REF` /
`_URL` (ref selection), `OPTK_SPARQL_CLIENT_COMPONENTS` (walk order, default the
full five-repo chain), `OPTK_GOO_PATH` / `OPTK_OLD_PATH` (optional co-overrides),
`OPTK_STACK_BASE` (where sibling checkouts live, default the testkit's parent),
`OPTK_INTEGRATION_RAKE_TASKS` (tasks run per component, default
`test:docker:fs:container`), `OPTK_INTEGRATION_FAIL_FAST` (default off — the walk
runs every component and reports all failures at the end). Resolved override
paths + their git SHAs are printed up front so a green run can't silently mean
"tested against the wrong ref."

## 1. Problem

`sparql-client` (repo `ncbo/sparql-client`, default branch `main`) sits at the bottom of the
OntoPortal Ruby dependency chain:

```
sparql-client
   └── goo
        └── ontologies_linked_data (OLD)
              ├── ontologies_api
              ├── ncbo_annotator
              └── ncbo_cron
```

A change low in this chain can break anything above it, and today there is **no single command or
CI trigger** that says "take *this* `sparql-client` ref, resolve it through goo → OLD → the three
top-level apps, and run their test suites against real triplestores." Each repo is tested in
isolation, against whatever git branches its `Gemfile` happens to pin.

**Motivating change.** In `sparql-client/lib/sparql/client/query.rb` there is dead code:

- `add_union_with_bind` (helper, ~`query.rb:768`)
- the `if options[:unions_with_bind]` branch in the query serializer (~`query.rb:846`)

The public DSL writer that would set `:unions_with_bind` (`union_with_bind_as`) was dropped in a
past "reset to upstream / re-apply NCBO custom code" re-sync, so `:unions_with_bind` now has **no
writer** and the branch is unreachable. goo only uses the *sibling* path
`optional_union_with_bind_as` (`query.rb:512`), called from
`goo/lib/goo/sparql/query_builder.rb:71` (`union_bind_in_where`). We want to delete the dead branch
+ helper, but only after running the full stack against the patched gem.

Note that `union_bind_in_where` already branches on backend:

```ruby
# goo/lib/goo/sparql/query_builder.rb:71
if Goo.backend_4s? || Goo.backend_gb?
  # ... BIND-based patterns
else            # virtuoso / allegrograph
  # ... FILTER-based patterns
end
@query.optional_union_with_bind_as(*binding_as) unless binding_as.empty?
```

so the code path that is adjacent to the change behaves differently per triplestore. **Any harness
that claims to validate this change must run more than one backend** (see §6).

## 2. Current state

### 2.1 What `ontoportal_testkit` does today

The gem ships **no application code** — only rake tasks, compose files, and init templates. Consumer
repos add it as a dev/test dependency and load it. Key pieces:

| Area | File | What it provides |
|---|---|---|
| Task allowlist | `lib/ontoportal/testkit/tasks.rb` | `COMPONENT_TASK_FILES` — only `base_image`, `config`, `docker_based_test`, `init`, `ontology_debug` rake files cross into consumers. `integration_smoke.rake` is **excluded** (maintainer-only). |
| Docker orchestration | `lib/ontoportal/testkit/docker_tasks.rb` | `BACKENDS` hash (the four triplestores), compose-file layering, `test:docker:*` tasks, `OPTK_*` env flags. |
| Per-component config | `lib/ontoportal/testkit/component_config.rb` (`.ontoportal-testkit.yml`) | `component_name`, `app_service`, `backends`, `dependency_services`. |
| Integration smoke | `lib/ontoportal/testkit/integration_tasks.rb` + `rakelib/integration_smoke.rake` | **Clones/copies a consumer repo into a tmpdir, points Bundler at the local testkit, runs rake tasks inside it.** This is the closest existing pattern to what we want. |
| Scaffolding | `lib/ontoportal/testkit/init_tasks.rb` + `templates/init/` | Renders `.ontoportal-testkit.yml`, a thin `Dockerfile`, `rakelib/ontoportal_testkit.rake` loader, and a GitHub Actions workflow into a consumer. |

Compose layering (`docker/compose/`): `base.yml` (always) + `backends/<key>.yml` (container mode) +
`services/<name>.yml` (per dependency service, e.g. `mgrep`) + `runtime/no-ports*.yml` (container
mode, strips host ports for parallel-safe runs). Project scope is
`compose_scope_name(key:, container:)` → e.g. `goo-fs-container`, which is what lets
`test:docker:all:container` fork one child per backend without collisions.

### 2.2 How the stack pins dependencies (the override surface)

This is the crux. **Every repo independently declares `sparql-client` in its own `Gemfile`** via a
git source — the gemspecs only carry bare `add_dependency` lines with no version/branch.

| Repo | gemspec declares | `Gemfile` git pin for `sparql-client` | `Gemfile` git pin for `goo` / `OLD` |
|---|---|---|---|
| `sparql-client` | — (`gemspec` self) | n/a (default branch **`main`**, version `3.2.2`) | — |
| `goo` | `add_dependency("sparql-client")` (bare) | `github: 'ncbo/sparql-client', branch: 'ontoportal-lirmm-development'` | — |
| `ontologies_linked_data` | `add_dependency("goo")` (bare) | `github: 'ncbo/sparql-client', branch: 'development'` | `goo` → `branch: 'development'` |
| `ontologies_api` | (no gemspec; Sinatra app) | `github: 'ncbo/sparql-client', branch: 'development'` | `goo`→`development`, `OLD`→`feature/optimize-class-tree-has-children` |
| `ncbo_annotator` | `add_dependency("ontologies_linked_data")`, `add_dependency("goo")` | `github: 'ncbo/sparql-client', branch: 'development'` | `goo`→`development`, `OLD`→`develop` |
| `ncbo_cron` | `add_dependency("goo")`, `add_dependency("ontologies_linked_data")`, … | `github: 'ncbo/sparql-client', branch: 'development'` | `goo`→`development`, `OLD`→`develop` |

Two facts that shape the design:

1. **No repo uses env-driven git refs today.** Every `branch:`/`ref:` is a hardcoded literal. There
   is no `ENV[...]` interpolation in any `Gemfile`.
2. **Branch naming is inconsistent.** `sparql-client` is pinned at `ontoportal-lirmm-development`
   (in goo) vs `development` (everywhere else); OLD is pinned at `development` / `develop` /
   `feature/...` depending on who consumes it. There is no single coherent "stack branch set." Any
   harness must let the caller name the ref per repo, not assume one global branch.

Also: all six repos consume the testkit **identically** —
`gem 'ontoportal_testkit', github: 'alexskr/ontoportal_testkit', branch: 'main'` in a `:test` group,
loaded via a `rakelib/ontoportal_testkit.rake` that rescues `LoadError`.

### 2.3 The override mechanism already in use

Commit `5e65844` ("Replace Gemfile rewrite with Bundler local override for smoke tests") is the
decisive precedent. The smoke runner used to *rewrite* the temp copy's `Gemfile`; it now uses
**Bundler's native `local.<gem>` override** instead (`integration_tasks.rb:115`):

```ruby
# requires the Gemfile to already declare the gem via a git/github source
run_or_abort!(["bundle", "config", "--local", "local.ontoportal_testkit", testkit_root],
              chdir: workdir)
```

The commit message spells out *why* Gemfile rewriting was abandoned (tail-append escapes
`group :test`, regex replace mangles multi-line decls, comments mis-handled). **The harness in this
proposal should extend this same `bundle config --local local.<gem>` pattern to `sparql-client`
(and, when needed, `goo` / `OLD`) — not reintroduce Gemfile rewriting.**

## 3. Is `ontoportal_testkit` the right home?

**Mostly yes, with one new maintainer-only task file.** Reasoning:

- The testkit already owns (a) backend provisioning, (b) the clone/copy-into-tmpdir mechanism, (c)
  the Bundler-local-override pattern, and (d) the "run a named rake task inside a consumer copy"
  driver. A cross-stack `sparql-client` validator is those four things plus *one extra gem in the
  override set* and *a fixed walk order over the chain*. It is a natural extension of
  `integration_smoke.rake`, not a new system.
- It must stay **maintainer-only**, i.e. live alongside `integration_smoke.rake` and be **excluded
  from `COMPONENT_TASK_FILES`**. Consumers should never gain a "test sparql-client across the stack"
  task — it has no meaning inside a single component and would pull in clone/override logic they
  don't want.

**What does *not* belong in the testkit:**

- **Env-driven git refs in each repo's `Gemfile`.** If we decide the *production* CI of each repo
  should be able to swing its `sparql-client` ref via an env var (see §5, Phase 3), that is a
  per-repo `Gemfile` edit, not testkit code. The testkit can *drive* it but shouldn't *own* the
  Gemfile contents of six other repos.
- **The CI trigger surface.** Cross-repo dispatch (one button that fans out to all repos) is a
  GitHub Actions concern — a reusable workflow + `workflow_dispatch` / `repository_dispatch`, kept in
  `.github/`. The testkit provides the *local* runnable; CI calls into the same runnable.

So: **logic in the testkit, trigger in GitHub Actions, per-repo Gemfile ref-plumbing only if/when we
reach Phase 3.**

## 4. Proposed mechanism

### 4.1 Core idea

A new maintainer-only task — call it `test:testkit:integration:sparql_client` — that, for each
consumer in a chosen walk, does what `run_component_integration!` already does, **plus** injects a
`sparql-client` (and optionally `goo`/`OLD`) local override before `bundle install`.

```
for component in [goo, ontologies_linked_data, ontologies_api, ncbo_annotator, ncbo_cron]:
    clone/copy component -> tmpdir (at the component ref the caller names)
    bundle config --local local.ontoportal_testkit  <testkit_root>
    bundle config --local local.sparql-client        <sparql_client_checkout>   # NEW
    [bundle config --local local.goo                  <goo_checkout>]            # optional, for goo/OLD branch under test
    [bundle config --local local.ontologies_linked_data <old_checkout>]         # optional
    bundle config --local disable_local_branch_check true                        # NEW — see 4.3
    bundle install
    rake test:testkit:init[force]
    for backend in chosen matrix:
        rake test:docker:<backend>:container
```

The only genuinely new code over today's smoke runner is: the extra `local.<gem>` overrides, the
`disable_local_branch_check` flag, and a small config describing the walk + which gems to override.

### 4.2 How the `sparql-client` ref is selected

Reuse the existing env-var vocabulary, add a parallel set for the gem-under-test:

| Env var | Meaning | Precedent |
|---|---|---|
| `OPTK_SPARQL_CLIENT_PATH` | Local checkout of the sparql-client ref to test. Used as `bundle config local.sparql-client`. | mirrors `OPTK_COMPONENT_PATH` |
| `OPTK_SPARQL_CLIENT_REPO_URL` / `_REF` / `_BRANCH` | If no local path: clone `sparql-client` and check out this ref into a tmpdir, then local-override against it. | mirrors `OPTK_COMPONENT_REPO_URL`/`_REF`/`_BRANCH` |
| `OPTK_GOO_PATH`, `OPTK_OLD_PATH` | Optional local overrides when the change also needs a non-default goo/OLD branch. | new, same shape |
| `OPTK_INTEGRATION_RAKE_TASKS` | Tasks run inside each component (default `test:docker:fs:container`). Already exists. | existing |
| `OPTK_SPARQL_CLIENT_COMPONENTS` | Comma-separated walk order (default: full chain). | new, like `IntegrationConfig.components` |

Local-path mode is the primary workflow (you have the branch checked out next door); clone-mode
exists for CI where only a SHA/branch name is known.

### 4.3 The Bundler branch-check gotcha (important)

Bundler's `local.<gem>` override **requires the local checkout's current branch to match the
`branch:` declared in the consumer `Gemfile`**, or it refuses with a "Git error: branch ... does not
match" message. Our stack guarantees a mismatch: goo pins `sparql-client` at
`ontoportal-lirmm-development`, everyone else at `development`, and the checkout under test is
typically on `main` or a feature branch.

Two ways to handle it:

1. **`bundle config --local disable_local_branch_check true`** (recommended). One flag, scoped to the
   tmpdir's `.bundle/config`, torn down with the tmpdir. This is the least invasive and matches the
   "don't mutate the Gemfile" philosophy of `5e65844`.
2. Check the local override repo out onto the exact branch name each Gemfile expects. Impossible to
   do coherently when one physical checkout is shared and two consumers expect two different branch
   names — so (1) it is.

This is the single most important detail that makes the design work and the one most likely to be
missed in a naive first cut.

### 4.4 Local invocation (target UX)

```bash
# Test the working sparql-client checkout next door against goo + OLD on 4store:
OPTK_SPARQL_CLIENT_PATH=../sparql-client \
OPTK_SPARQL_CLIENT_COMPONENTS=goo,ontologies_linked_data \
OPTK_INTEGRATION_RAKE_TASKS=test:docker:fs:container \
bundle exec rake test:testkit:integration:sparql_client

# Full chain, two backends (BIND path + FILTER path), specific sparql-client branch via clone:
OPTK_SPARQL_CLIENT_REPO_BRANCH=drop-dead-unions-with-bind \
OPTK_INTEGRATION_RAKE_TASKS=test:docker:fs:container,test:docker:vo:container \
bundle exec rake test:testkit:integration:sparql_client
```

### 4.5 CI trigger

A **reusable workflow** in `ncbo/sparql-client/.github/workflows/cross-stack.yml`, triggered on
`workflow_dispatch` (and optionally PR label `cross-stack`). It would:

1. Take inputs: `sparql_client_ref` (defaults to the PR head SHA), `components`, `backends`.
2. Use a matrix over `{component} × {backend}` so each cell is an isolated runner.
3. In each cell: check out the testkit (or `gem install` it), check out the named `sparql-client`
   ref, and invoke the same rake task as §4.4 with `OPTK_SPARQL_CLIENT_PATH` pointed at the checkout.

Because each repo *already* ships a `testkit-unit-tests.yml` that reads its backend matrix from
`.ontoportal-testkit.yml`, the cross-stack workflow is the same shape with one extra checkout + two
extra `bundle config` lines. Cross-repo fan-out (a single dispatch in `sparql-client` that triggers
runs *in* each downstream repo) can be layered on later via `repository_dispatch`; the matrix-in-one-
workflow form is simpler and sufficient for Phase 1–2.

## 5. Phased rollout

**Phase 0 — local one-off (no new code).** Prove the mechanism by hand to de-risk before writing
the task: in a throwaway `goo` checkout, run
`bundle config --local local.sparql-client ../sparql-client`,
`bundle config --local disable_local_branch_check true`, `bundle install`, then
`bundle exec rake test:docker:fs:container`. Confirms the override + branch-check flag actually
resolve and the suite runs against the patched gem. *This alone is enough to validate the dead-code
deletion that motivated this proposal.*

**Phase 1 — single command, single backend, goo only.** Add
`test:testkit:integration:sparql_client` (maintainer-only, excluded from `COMPONENT_TASK_FILES`)
that wraps Phase 0 for `goo` on `fs`. Smallest useful automation: goo is where
`optional_union_with_bind_as` is actually exercised, so a green goo run is the highest-signal single
check.

**Phase 2 — full chain, two-backend matrix, local + CI.** Walk the whole chain
(`goo → OLD → ontologies_api, ncbo_annotator, ncbo_cron`), default matrix `{fs, vo}` (§6). Add the
`workflow_dispatch` reusable workflow in `sparql-client`. Add an
`.ontoportal-testkit.integration.yml`-style entry (or reuse `IntegrationConfig`) describing the walk.

**Phase 3 — env-driven refs in each repo + PR-label trigger.** Make each downstream `Gemfile`
honor an env-overridable `sparql-client` ref (e.g.
`gem 'sparql-client', github: 'ncbo/sparql-client', branch: ENV.fetch('OPTK_SPARQL_CLIENT_BRANCH', 'development')`)
so production CI of each repo can opt into a candidate ref without the testkit clone dance, and wire
a `cross-stack` PR label on `sparql-client` to auto-run the matrix. This is the only phase that edits
files outside the testkit and should be deferred until Phases 1–2 prove value.

## 6. Backend matrix recommendation

`sparql-client` behavior is backend-dependent, and the testkit supports four backends fully (`fs`
4store, `vo` Virtuoso, `ag` AllegroGraph, `gd` GraphDB) — each a profile-gated service in
`docker/compose/base.yml` with a `BACKENDS` host-env entry in `docker_tasks.rb`.

For the *motivating* change, the relevant split is in `union_bind_in_where`
(`goo/lib/goo/sparql/query_builder.rb:71`): **4store + GraphDB take the BIND path; Virtuoso +
AllegroGraph take the FILTER path.** So the matrix must cover both sides of that branch:

- **Minimum meaningful matrix: `fs` (4store, BIND path) + `vo` (Virtuoso, FILTER path).** 4store is
  fastest to stand up and is the default everywhere; Virtuoso exercises the other code path the
  change is adjacent to.
- **Thorough matrix: all four (`fs, vo, ag, gd`).** AllegroGraph and GraphDB are slower to boot
  (`ag` healthcheck allows 30s start + 20 retries) and heavier (GraphDB wants 5G heap), so reserve
  the full four for a pre-merge gate, not every push.

General rule for *future* `sparql-client` changes: pick at least one BIND-path backend (`fs`/`gd`)
and one FILTER-path backend (`vo`/`ag`); default to `fs`+`vo` for speed.

## 7. Open questions / risks

1. **Branch-set coherence.** There is no single "stack branch set" (§2.2). When testing a
   `sparql-client` change in isolation, leaving each consumer on its pinned default branches is
   correct — but if the change *requires* coordinated goo/OLD changes, the caller must name those
   refs too (`OPTK_GOO_PATH`/`OPTK_OLD_PATH`). The harness should make it loud which refs each
   component resolved, so a "green" run can't silently mean "tested against stale goo."
2. **`disable_local_branch_check` masks real drift.** Disabling the check is necessary (§4.3) but
   means Bundler won't warn if the local checkout is on an unexpected branch. Mitigation: have the
   task **log the resolved SHA** of every locally-overridden gem before running tests.
3. **Transitive `local.<gem>` resolution.** Confirm Bundler applies `local.sparql-client` even when
   `sparql-client` is only a *transitive* dep (e.g. it appears in OLD's Gemfile directly, but in
   `ncbo_cron` is it direct or only via goo?). The table in §2.2 shows every repo declares it
   directly, so this should hold — but verify on the first `ncbo_cron`/`ncbo_annotator` run, since
   `local.<gem>` only applies to gems declared with a git source in *that* Gemfile.
4. **Runner cost / flakiness.** A full `5 components × 4 backends` matrix is 20 cells, several with
   heavy triplestores. Start with `fs`+`vo` (§6) and `fail-fast: false` so one backend's flakiness
   doesn't mask another's signal.
5. **`alexskr/ontoportal_testkit` vs `ncbo/ontoportal_testkit`.** All six repos currently pin the
   testkit at `github: 'alexskr/ontoportal_testkit', branch: 'main'`. CI clone-mode must resolve the
   testkit from wherever it actually lives; local-path mode (`local.ontoportal_testkit`) sidesteps
   this. Worth settling the canonical testkit home before wiring CI.
6. **Where the walk config lives.** Reuse `IntegrationConfig` (`.ontoportal-testkit.integration.yml`)
   vs a new `sparql_client:` section vs pure env vars. Leaning toward extending `IntegrationConfig`
   so the walk order is version-controlled, with env vars overriding per-run.

## 8. Summary

- **Build on, don't reinvent:** the clone/copy + `bundle config --local local.<gem>` +
  run-named-rake-task machinery in `integration_tasks.rb` already does 90% of the work. Add
  `sparql-client` to the override set, add `disable_local_branch_check`, add a chain walk.
- **Keep it maintainer-only** (alongside `integration_smoke.rake`, excluded from
  `COMPONENT_TASK_FILES`).
- **Logic in testkit, trigger in GitHub Actions; per-repo Gemfile env-refs only at Phase 3.**
- **Start with `goo` on `fs` (Phase 1)**, grow to the full chain on a `fs`+`vo` matrix (Phase 2).
- The motivating dead-code deletion is unblocked by **Phase 0 alone** (a hand-run local override),
  so the risky change can be validated immediately while the automation is built out.
