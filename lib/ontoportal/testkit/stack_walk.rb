require "fileutils"
require "securerandom"
require "tmpdir"
require_relative "integration_shell"
require_relative "override_vendoring"

module Ontoportal
  module Testkit
    # Maintainer-only cross-stack walk: validates a ref of one stack gem across
    # every component that depends on it, directly or through the chain. For
    # each component in the walk, copy/clone it into a tmpdir, vendor the gem
    # under test (plus any co-overrides of other stack gems) and this testkit
    # under OVERRIDES_DIR as path: sources, then run the configured rake tasks
    # against the requested backends.
    #
    # The gem under test is resolved from (first match wins), with <KEY> from
    # TARGETS (SPARQL_CLIENT, GOO, OLD):
    #   OPTK_<KEY>_PATH            -> use this local checkout
    #   OPTK_<KEY>_REPO_BRANCH/REF -> clone (from OPTK_COMPONENT_REPO_ORG) and check out
    #   <stack base>/<gem>         -> sibling checkout next to the testkit
    # Other stack gems are overridden only when their OPTK_<KEY>_* vars are set
    # (for a change that spans repos).
    #
    # Each component is resolved the same way: a sibling checkout under the
    # stack base is preferred; otherwise it is cloned from the org.
    class StackWalk
      include IntegrationShell
      include OverrideVendoring

      # Stack libraries, bottom of the chain first, each with its env-var key
      # (OPTK_<KEY>_PATH, _REPO_BRANCH, ...). The default walk for a target is
      # every library above it in this chain, then APPS.
      TARGETS = {
        "sparql-client" => "SPARQL_CLIENT",
        "goo" => "GOO",
        "ontologies_linked_data" => "OLD"
      }.freeze

      # Apps at the top of the chain; every target's walk ends with these.
      # Apps without ontoportal_testkit in their Gemfile are reported as skipped
      # rather than failing the walk, so they join once they adopt the testkit.
      APPS = %w[ontologies_api ncbo_annotator ncbo_ontology_recommender ncbo_cron].freeze

      def run(gem_name)
        gem_name = gem_name.to_s.strip
        unless TARGETS.key?(gem_name)
          abort("Unknown stack gem #{gem_name.inspect}. Expected one of: #{TARGETS.keys.join(", ")}")
        end

        # Container tasks are the default: they bind no host ports, so the walk
        # can run beside other test stacks. Host tasks work too.
        tasks = integration_task_list(default: "test:docker:fs:container")
        # Tags this run's compose projects so concurrent walks don't share them.
        run_id = SecureRandom.hex(3)
        Dir.mktmpdir("optk-xstack-") do |root|
          overrides = resolve_overrides!(target: gem_name, root: root)
          announce_overrides(target: gem_name, overrides: overrides)

          components = components_for(gem_name)
          abort("No components to validate. Set #{env_name(gem_name, "COMPONENTS")}.") if components.empty?

          results = {}
          components.each do |name|
            puts "\n===== cross-stack (#{gem_name}): #{name} =====\n"
            results[name] = run_component!(name: name, target: gem_name, overrides: overrides, tasks: tasks, root: root, run_id: run_id)
            break if results[name] == :failed && fail_fast?
          end

          report_results!(target: gem_name, results: results)
        end
      end

      private

      def env_name(gem_name, suffix)
        "OPTK_#{TARGETS.fetch(gem_name)}_#{suffix}"
      end

      def components_for(gem_name)
        raw = ENV[env_name(gem_name, "COMPONENTS")].to_s.strip
        return raw.split(",").map(&:strip).reject(&:empty?).uniq unless raw.empty?

        TARGETS.keys.drop_while { |g| g != gem_name }.drop(1) + APPS
      end

      def fail_fast?
        %w[1 true yes].include?(ENV["OPTK_INTEGRATION_FAIL_FAST"].to_s.strip.downcase)
      end

      # Directory that holds the side-by-side component checkouts. Defaults to
      # the parent of this testkit checkout (the usual ../<repo> layout).
      def stack_base
        env = ENV["OPTK_STACK_BASE"].to_s.strip
        return File.expand_path(env) unless env.empty?

        File.expand_path("..", testkit_root)
      end

      # Resolve the gems we vendor into each component copy as path: overrides.
      # The gem under test is always overridden; the other stack gems only when
      # the caller sets one of their OPTK_<KEY>_PATH / _REPO_* vars (needed when
      # the change spans repos).
      def resolve_overrides!(target:, root:)
        overrides = {target => resolve_target_source!(gem_name: target, root: root)}

        TARGETS.each_key do |gem_name|
          next if gem_name == target

          selectors = %w[PATH REPO_REF REPO_BRANCH REPO_URL].map { |suffix| ENV[env_name(gem_name, suffix)].to_s.strip }
          next if selectors.all?(&:empty?)

          overrides[gem_name] = resolve_target_source!(gem_name: gem_name, root: root)
        end

        overrides
      end

      def resolve_target_source!(gem_name:, root:)
        path_var = env_name(gem_name, "PATH")
        explicit = ENV[path_var].to_s.strip
        unless explicit.empty?
          full = File.expand_path(explicit)
          abort("#{path_var} does not exist: #{full}") unless Dir.exist?(full)
          return full
        end

        ref = ENV[env_name(gem_name, "REPO_REF")].to_s.strip
        branch = ENV[env_name(gem_name, "REPO_BRANCH")].to_s.strip
        url = ENV[env_name(gem_name, "REPO_URL")].to_s.strip
        if !ref.empty? || !branch.empty? || !url.empty?
          url = "https://github.com/#{repo_org}/#{gem_name}" if url.empty?
          dest = File.join(root, "override-#{gem_name}")
          clone_at!(repo_url: url, ref: ref, branch: branch, dest: dest)
          return dest
        end

        sibling = File.join(stack_base, gem_name)
        return sibling if Dir.exist?(sibling)

        abort(
          "Could not resolve a #{gem_name} checkout. Set #{path_var}, " \
          "or #{env_name(gem_name, "REPO_BRANCH")} / #{env_name(gem_name, "REPO_REF")}, " \
          "or check out #{gem_name} next to the testkit (#{sibling})."
        )
      end

      def clone_at!(repo_url:, ref:, branch:, dest:)
        if branch.empty?
          run_or_abort!(["git", "clone", repo_url, dest], chdir: Dir.pwd)
        else
          run_or_abort!(["git", "clone", "--depth", "1", "--branch", branch, repo_url, dest], chdir: Dir.pwd)
        end
        return if ref.empty?

        run_or_abort!(["git", "fetch", "origin", ref], chdir: dest)
        run_or_abort!(["git", "checkout", ref], chdir: dest)
      end

      def announce_overrides(target:, overrides:)
        puts "Cross-stack #{target} validation — resolved gem overrides:"
        overrides.each do |gem_name, path|
          puts "  #{gem_name}: #{path} (#{git_short_sha(path)})"
        end
      end

      # Returns :passed, :failed or :skipped. A component is skipped (not
      # failed) when it can't exercise the target: it isn't on the testkit yet,
      # or its Gemfile doesn't source the target gem from git, so there is no
      # entry to rewrite to the vendored copy and a green run would test the
      # locked version instead.
      def run_component!(name:, target:, overrides:, tasks:, root:, run_id:)
        # A component that is itself overridden (the target, or a co-override)
        # runs its own suite on that ref, not on the sibling checkout.
        source = overrides[name] || resolve_component_source!(name: name, root: root)
        return :failed unless source

        workdir = File.join(root, "run-#{name}")
        FileUtils.cp_r(source, workdir)
        # Drop the source checkout's own Bundler settings (local.<gem>
        # overrides, BUNDLE_PATH, ...): they'd change what the walk tests
        # without being reported, and the walk needs none of its own.
        FileUtils.rm_rf(File.join(workdir, ".bundle"))

        gemfile_content = File.read(File.join(workdir, "Gemfile"))
        unless declares_gem?(gemfile_content, "ontoportal_testkit")
          puts("#{name}: SKIPPED — Gemfile does not declare ontoportal_testkit (not on the testkit yet)")
          return :skipped
        end

        applied = overrides.keys.select { |gem_name| gem_name != name && declares_git_gem?(gemfile_content, gem_name) }
        if name != target && !applied.include?(target)
          puts("#{name}: SKIPPED — Gemfile does not source #{target} from git, so the override can't apply")
          return :skipped
        end

        vendored = {"ontoportal_testkit" => testkit_root}.merge(overrides.slice(*applied))
        return :failed unless vendor_overrides!(name: name, workdir: workdir, sources: vendored)

        return :failed unless run_or_warn!(unlock_command(vendored.keys), chdir: workdir)
        return :failed unless run_or_warn!(%w[bundle install], chdir: workdir)
        return :failed unless overrides_loaded?(name: name, workdir: workdir, gem_names: vendored.keys)
        # init names the compose projects after COMPONENT_NAME; the run id keeps
        # them apart from another walk's copy of the same component.
        init_env = {"COMPONENT_NAME" => "#{name}-xs#{run_id}"}
        return :failed unless run_testkit_task_or_warn!(task_name: "test:testkit:init[force]", chdir: workdir, env: init_env)
        return :failed unless stage_overrides_in_dockerfile!(name: name, workdir: workdir)

        # Run every requested task even if one fails, so a single backend's
        # flakiness doesn't mask another's result; the component passes only if
        # all of them pass. Host tasks end in the component's own `test` task,
        # so go through `rake` to load its Rakefile (init has just rendered the
        # rakelib loader for the testkit tasks).
        ok = tasks.map { |task_name| run_or_warn!(["bundle", "exec", "rake", task_name], chdir: workdir) }.all?
        ok ? :passed : :failed
      end

      def resolve_component_source!(name:, root:)
        sibling = File.join(stack_base, name)
        if Dir.exist?(sibling)
          puts "#{name}: using local checkout #{sibling}"
          return sibling
        end

        url = "https://github.com/#{repo_org}/#{name}"
        dest = File.join(root, "clone-#{name}")
        puts "#{name}: no local checkout at #{sibling}; cloning #{url}"
        return dest if run_or_warn!(["git", "clone", "--depth", "1", url, dest], chdir: Dir.pwd)

        nil
      end

      def report_results!(target:, results:)
        by_status = results.group_by { |_, status| status }.transform_values { |pairs| pairs.map(&:first) }
        passed = by_status.fetch(:passed, [])
        failed = by_status.fetch(:failed, [])
        skipped = by_status.fetch(:skipped, [])
        not_run = components_for(target) - results.keys

        puts "\nCross-stack #{target} validation summary:"
        puts "  passed:  #{passed.join(", ")}" unless passed.empty?
        puts "  failed:  #{failed.join(", ")}" unless failed.empty?
        puts "  skipped: #{skipped.join(", ")}" unless skipped.empty?
        puts "  not run (fail-fast): #{not_run.join(", ")}" unless not_run.empty?

        abort("Cross-stack #{target} validation FAILED for: #{failed.join(", ")}") unless failed.empty?
        abort("Cross-stack #{target} validation tested nothing: every component was skipped") if passed.empty?

        puts "\nCross-stack #{target} validation PASSED for: #{passed.join(", ")}"
      end
    end
  end
end
