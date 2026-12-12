require "fileutils"
require "securerandom"
require "tmpdir"
require_relative "integration_config"

module Ontoportal
  module Testkit
    # Maintainer-only integration smoke runner. Clones or copies a consumer
    # component, points it at this testkit checkout, then invokes one or more
    # rake tasks inside the component. Not loaded by consumer repos via
    # `require "ontoportal/testkit/tasks"` — see COMPONENT_TASK_FILES.
    class IntegrationTasks
      REPO_TASKS = %i[goo ontologies_linked_data ontologies_api].freeze

      # Cross-stack validation targets, bottom of the chain first, each with its
      # env-var key (OPTK_<KEY>_PATH, _REPO_BRANCH, ...). The default walk for a
      # target is every library above it in this chain, then STACK_APPS.
      STACK_TARGETS = {
        "sparql-client" => "SPARQL_CLIENT",
        "goo" => "GOO",
        "ontologies_linked_data" => "OLD"
      }.freeze

      # Apps at the top of the chain; every target's walk ends with these.
      # Apps without ontoportal_testkit in their Gemfile are reported as skipped
      # rather than failing the walk, so they join once they adopt the testkit.
      STACK_APPS = %w[ontologies_api ncbo_annotator ncbo_ontology_recommender ncbo_cron].freeze

      # Where override checkouts are vendored inside each component copy. Inside
      # the build context, so container images see them too.
      OVERRIDES_DIR = ".optk-overrides"

      def component(component_path_env:)
        source_path = component_path_env.to_s
        abort("Set OPTK_COMPONENT_PATH (or GOO_PATH) to a local component checkout") if source_path.strip.empty?

        source_path = File.expand_path(source_path)
        abort("Component path does not exist: #{source_path}") unless Dir.exist?(source_path)
        gemfile = File.join(source_path, "Gemfile")
        abort("Expected Gemfile in component path: #{source_path}") unless File.exist?(gemfile)

        Dir.mktmpdir("optk-component-smoke-") do |tmpdir|
          workdir = File.join(tmpdir, File.basename(source_path))
          FileUtils.cp_r(source_path, workdir)
          checkout_repo_selector!(workdir: workdir, repo_ref: repo_ref, repo_branch: repo_branch)
          run_component_integration!(workdir: workdir)
        end
      end

      def repo(repo_name)
        url = (ENV["OPTK_COMPONENT_REPO_URL"] || "https://github.com/#{repo_org}/#{repo_name}").to_s.strip

        Dir.mktmpdir("optk-#{repo_name}-smoke-") do |tmpdir|
          workdir = File.join(tmpdir, "component")
          clone_component_repo!(repo_url: url, workdir: workdir)
          run_component_integration!(workdir: workdir)
        end
      end

      def configured
        components = integration_components
        abort("No integration components configured. Set components in .ontoportal-testkit.integration.yml") if components.empty?
        components.each { |name| repo(name) }
      end

      # Validate a ref of one stack gem (see STACK_TARGETS) across every
      # component that depends on it, directly or through the chain. For each
      # component in the walk, copy/clone it into a tmpdir, vendor the gem under
      # test (plus any co-overrides of other stack gems) and this testkit under
      # OVERRIDES_DIR as path: sources, then run the configured rake tasks
      # against the requested backends.
      #
      # The gem under test is resolved from (first match wins), with <KEY> from
      # STACK_TARGETS (SPARQL_CLIENT, GOO, OLD):
      #   OPTK_<KEY>_PATH            -> use this local checkout
      #   OPTK_<KEY>_REPO_BRANCH/REF -> clone (from OPTK_COMPONENT_REPO_ORG) and check out
      #   <stack base>/<gem>         -> sibling checkout next to the testkit
      # Other stack gems are overridden only when their OPTK_<KEY>_* vars are set
      # (for a change that spans repos).
      #
      # Each component is resolved the same way: a sibling checkout under the
      # stack base is preferred; otherwise it is cloned from the org.
      def stack(gem_name)
        gem_name = gem_name.to_s.strip
        unless STACK_TARGETS.key?(gem_name)
          abort("Unknown stack gem #{gem_name.inspect}. Expected one of: #{STACK_TARGETS.keys.join(", ")}")
        end

        tasks = stack_integration_tasks
        # Tags this run's compose projects so concurrent walks don't share them.
        run_id = SecureRandom.hex(3)
        Dir.mktmpdir("optk-xstack-") do |root|
          overrides = resolve_overrides!(target: gem_name, root: root)
          announce_overrides(target: gem_name, overrides: overrides)

          components = stack_components(gem_name)
          abort("No components to validate. Set #{stack_env(gem_name, "COMPONENTS")}.") if components.empty?

          results = {}
          components.each do |name|
            puts "\n===== cross-stack (#{gem_name}): #{name} =====\n"
            results[name] = run_stack_component!(name: name, target: gem_name, overrides: overrides, tasks: tasks, root: root, run_id: run_id)
            break if results[name] == :failed && fail_fast?
          end

          report_stack_results!(target: gem_name, results: results)
        end
      end

      def sparql_client
        stack("sparql-client")
      end

      private

      def integration_tasks
        integration_task_list(default: "test:docker:fs:container")
      end

      def integration_task_list(default:)
        raw = (ENV["OPTK_INTEGRATION_RAKE_TASKS"] || default).to_s
        tasks = raw.split(",").map(&:strip).reject(&:empty?)
        abort("No integration tasks resolved. Set OPTK_INTEGRATION_RAKE_TASKS.") if tasks.empty?
        tasks
      end

      def repo_org
        env_value = ENV["OPTK_COMPONENT_REPO_ORG"].to_s.strip
        return env_value unless env_value.empty?

        integration_config.repo_org
      end

      def repo_ref
        ENV["OPTK_COMPONENT_REPO_REF"].to_s.strip
      end

      def repo_branch
        ENV["OPTK_COMPONENT_REPO_BRANCH"].to_s.strip
      end

      def integration_components
        integration_config.components.map(&:to_s).map(&:strip).reject(&:empty?).uniq
      end

      def integration_config
        @integration_config ||= Ontoportal::Testkit::IntegrationConfig.new
      end

      def testkit_root
        Ontoportal::Testkit.root
      end

      def clone_component_repo!(repo_url:, workdir:)
        run_or_abort!(["git", "clone", "--depth", "1", repo_url, workdir], chdir: Dir.pwd)
        checkout_repo_selector!(workdir: workdir, repo_ref: repo_ref, repo_branch: repo_branch)
      end

      def checkout_repo_selector!(workdir:, repo_ref:, repo_branch:)
        if !repo_ref.empty?
          run_or_abort!(["git", "fetch", "--depth", "1", "origin", repo_ref], chdir: workdir)
          run_or_abort!(["git", "checkout", repo_ref], chdir: workdir)
          return
        end
        return if repo_branch.empty?

        run_or_abort!(["git", "fetch", "--depth", "1", "origin", repo_branch], chdir: workdir)
        run_or_abort!(["git", "checkout", "-B", repo_branch, "FETCH_HEAD"], chdir: workdir)
      end

      def run_component_integration!(workdir:)
        point_bundler_at_local_testkit!(workdir: workdir)
        run_or_abort!(unlock_command(%w[ontoportal_testkit]), chdir: workdir)
        run_or_abort!(%w[bundle install], chdir: workdir)
        run_testkit_task_or_abort!(task_name: "test:testkit:init[force]", chdir: workdir)

        integration_tasks.each do |task_name|
          run_testkit_task_or_abort!(task_name: task_name, chdir: workdir)
        end
      end

      # Force the temp component copy to use this testkit checkout instead of
      # whatever git source its Gemfile declares. Uses Bundler's native
      # `local.<gem>` override so we don't rewrite the Gemfile. Requires the
      # consumer Gemfile to already declare ontoportal_testkit via a git/github
      # source on the same branch this checkout is on.
      def point_bundler_at_local_testkit!(workdir:)
        gemfile = File.join(workdir, "Gemfile")
        unless File.read(gemfile).match?(/^\s*gem\s+["']ontoportal_testkit["']/)
          abort(
            "Component Gemfile does not declare ontoportal_testkit. " \
            "Add `gem 'ontoportal_testkit', github: '<org>/ontoportal_testkit', branch: '<branch>'` " \
            "before running integration smoke: #{gemfile}"
          )
        end

        run_or_abort!(
          ["bundle", "config", "--local", "local.ontoportal_testkit", testkit_root],
          chdir: workdir
        )
      end

      def run_testkit_task_or_abort!(task_name:, chdir:)
        cmd, env = testkit_task_invocation(task_name)
        run_or_abort!(cmd, chdir: chdir, env: env)
      end

      def run_testkit_task_or_warn!(task_name:, chdir:, env: {})
        cmd, task_env = testkit_task_invocation(task_name)
        run_or_warn!(cmd, chdir: chdir, env: env.merge(task_env))
      end

      def testkit_task_invocation(task_name)
        ruby_cmd = <<~RUBY
          require "rake"
          require "ontoportal/testkit/tasks"
          raw = ENV.fetch("OPTK_TASK")
          match = raw.match(/\\A([^\\[]+)\\[(.*)\\]\\z/)
          if match
            name = match[1]
            args = match[2].to_s.split(",").map(&:strip)
            Rake::Task[name].invoke(*args)
          else
            Rake::Task[raw].invoke
          end
        RUBY

        [
          ["bundle", "exec", "ruby", "-I", File.join(testkit_root, "lib"), "-e", ruby_cmd],
          {"OPTK_TASK" => task_name}
        ]
      end

      # This runner is itself launched via `bundle exec rake` from the testkit, so
      # BUNDLE_GEMFILE, RUBYOPT=-rbundler/setup and a Ruby-pinned PATH are set.
      # Left in place, every child `bundle ...` in a component copy would use
      # the testkit's Gemfile and write `bundle config --local` into the
      # testkit's .bundle/config. Run children with Bundler's env cleared. That
      # restores the env from before Bundler loaded, so pass anything a child
      # needs through the explicit env hash, never ENV[]= in this process.
      def unbundled(&block)
        defined?(Bundler) ? Bundler.with_unbundled_env(&block) : yield
      end

      def run_or_abort!(cmd, chdir:, env: {})
        cmd_display = cmd.join(" ")
        puts "Running in #{chdir}: #{cmd_display}"
        ok = unbundled { system(env, *cmd, chdir: chdir) }
        abort("Command failed (#{cmd_display})") unless ok
      end

      # Non-aborting variant: warns and returns false so a cross-stack walk can
      # record the failure and keep going (unless OPTK_INTEGRATION_FAIL_FAST).
      def run_or_warn!(cmd, chdir:, env: {})
        cmd_display = cmd.join(" ")
        puts "Running in #{chdir}: #{cmd_display}"
        ok = unbundled { system(env, *cmd, chdir: chdir) }
        warn("Command failed (#{cmd_display})") unless ok
        ok
      end

      # ---- cross-stack validation helpers ----

      def stack_env(gem_name, suffix)
        "OPTK_#{STACK_TARGETS.fetch(gem_name)}_#{suffix}"
      end

      # Container tasks are the default: they bind no host ports, so the walk
      # can run beside other test stacks. Host tasks work too.
      def stack_integration_tasks
        integration_task_list(default: "test:docker:fs:container")
      end

      def stack_components(gem_name)
        raw = ENV[stack_env(gem_name, "COMPONENTS")].to_s.strip
        return raw.split(",").map(&:strip).reject(&:empty?).uniq unless raw.empty?

        STACK_TARGETS.keys.drop_while { |g| g != gem_name }.drop(1) + STACK_APPS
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

        STACK_TARGETS.each_key do |gem_name|
          next if gem_name == target

          selectors = %w[PATH REPO_REF REPO_BRANCH REPO_URL].map { |suffix| ENV[stack_env(gem_name, suffix)].to_s.strip }
          next if selectors.all?(&:empty?)

          overrides[gem_name] = resolve_target_source!(gem_name: gem_name, root: root)
        end

        overrides
      end

      def resolve_target_source!(gem_name:, root:)
        path_var = stack_env(gem_name, "PATH")
        explicit = ENV[path_var].to_s.strip
        unless explicit.empty?
          full = File.expand_path(explicit)
          abort("#{path_var} does not exist: #{full}") unless Dir.exist?(full)
          return full
        end

        ref = ENV[stack_env(gem_name, "REPO_REF")].to_s.strip
        branch = ENV[stack_env(gem_name, "REPO_BRANCH")].to_s.strip
        url = ENV[stack_env(gem_name, "REPO_URL")].to_s.strip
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
          "or #{stack_env(gem_name, "REPO_BRANCH")} / #{stack_env(gem_name, "REPO_REF")}, " \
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

      def git_short_sha(path)
        sha = IO.popen(["git", "-C", path, "rev-parse", "--short", "HEAD"], err: File::NULL, &:read).to_s.strip
        sha.empty? ? "no-git" : sha
      end

      # Returns :passed, :failed or :skipped. A component is skipped (not
      # failed) when it can't exercise the target: it isn't on the testkit yet,
      # or its Gemfile doesn't source the target gem from git, so there is no
      # entry to rewrite to the vendored copy and a green run would test the
      # locked version instead.
      def run_stack_component!(name:, target:, overrides:, tasks:, root:, run_id:)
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

      def report_stack_results!(target:, results:)
        by_status = results.group_by { |_, status| status }.transform_values { |pairs| pairs.map(&:first) }
        passed = by_status.fetch(:passed, [])
        failed = by_status.fetch(:failed, [])
        skipped = by_status.fetch(:skipped, [])
        not_run = stack_components(target) - results.keys

        puts "\nCross-stack #{target} validation summary:"
        puts "  passed:  #{passed.join(", ")}" unless passed.empty?
        puts "  failed:  #{failed.join(", ")}" unless failed.empty?
        puts "  skipped: #{skipped.join(", ")}" unless skipped.empty?
        puts "  not run (fail-fast): #{not_run.join(", ")}" unless not_run.empty?

        abort("Cross-stack #{target} validation FAILED for: #{failed.join(", ")}") unless failed.empty?
        abort("Cross-stack #{target} validation tested nothing: every component was skipped") if passed.empty?

        puts "\nCross-stack #{target} validation PASSED for: #{passed.join(", ")}"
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

      # Re-resolve only the overridden gems after their source changed (the
      # walk's path: rewrite, or the smoke runner's local.ontoportal_testkit,
      # which Bundler rejects while the lock pins a revision the checkout lacks).
      # --conservative keeps every other locked version.
      def unlock_command(gem_names)
        ["bundle", "lock", "--update", *gem_names, "--conservative"]
      end

      # Point the component copy at each override by vendoring the override's
      # working tree under OVERRIDES_DIR and rewriting its Gemfile entry to a
      # `path:` source. Unlike a Bundler `local.<gem>` setting in .bundle/config,
      # this survives into the container: the lock records PATH sources and the
      # image build gets the files (see stage_overrides_in_dockerfile!).
      def vendor_overrides!(name:, workdir:, sources:)
        gemfile = File.join(workdir, "Gemfile")
        content = File.read(gemfile)

        sources.each do |gem_name, src|
          pattern = /^[ \t]*gem\s+["']#{Regexp.escape(gem_name)}["'][^\n]*$/
          line = content[pattern]
          unless line&.match?(/(?:github|git):/) && !line.sub(/#.*/, "").rstrip.end_with?(",")
            warn("#{name}: can't rewrite the Gemfile entry for #{gem_name} (expected a one-line git/github declaration)")
            return false
          end

          copy_working_tree!(src: src, dest: File.join(workdir, OVERRIDES_DIR, gem_name))
          rel = File.join(OVERRIDES_DIR, gem_name)
          rewritten = line
            .gsub(/,\s*(?:github|git|branch|ref|tag):\s*(["'])[^"']*\1/, "")
            .sub(/(gem\s+["']#{Regexp.escape(gem_name)}["'])/) { "#{Regexp.last_match(1)}, path: #{rel.inspect}" }
          content = content.sub(pattern) { rewritten }
          puts("#{name}: #{gem_name} -> #{rel} (from #{src} @ #{git_short_sha(src)})")
        end

        File.write(gemfile, content)
        true
      end

      # Copy what the override's working tree holds: tracked files as they are
      # on disk (uncommitted edits included) plus untracked, non-ignored files.
      # Skips .git, ignored build/test junk and nested worktrees or repos.
      def copy_working_tree!(src:, dest:)
        listing = IO.popen(["git", "-C", src, "ls-files", "-z", "--cached", "--others", "--exclude-standard"], err: File::NULL, &:read)
        unless $?.success?
          FileUtils.mkdir_p(File.dirname(dest))
          FileUtils.cp_r(src, dest)
          return
        end

        listing.split("\0").uniq.each do |rel|
          from = File.join(src, rel)
          next if rel.end_with?("/") || !File.file?(from) # nested repo, or tracked but deleted

          to = File.join(dest, rel)
          FileUtils.mkdir_p(File.dirname(to))
          FileUtils.cp(from, to, preserve: true)
        end
      end

      # The rendered Dockerfile copies only Gemfile*/*.gemspec before its
      # `bundle install`; path gems must be in the image by then. Patch the
      # throwaway copy's Dockerfile, not the shared template, so consumer repos
      # are unaffected.
      def stage_overrides_in_dockerfile!(name:, workdir:)
        dockerfile = File.join(workdir, "Dockerfile")
        content = File.read(dockerfile)
        anchor = /^COPY Gemfile\*[^\n]*$/
        unless content.match?(anchor)
          warn("#{name}: Dockerfile has no `COPY Gemfile* ...` line to stage #{OVERRIDES_DIR} after")
          return false
        end

        File.write(dockerfile, content.sub(anchor) { |m| "#{m}\nCOPY #{OVERRIDES_DIR} ./#{OVERRIDES_DIR}" })
        true
      end

      # Confirm the component's bundle loads each vendored override, so a green
      # run can't mean "tested the locked version". The lock now records PATH
      # sources, so the container's `bundle install` resolves the same way.
      def overrides_loaded?(name:, workdir:, gem_names:)
        gem_names.all? do |gem_name|
          expected = File.join(workdir, OVERRIDES_DIR, gem_name)
          path = unbundled { IO.popen(["bundle", "info", gem_name, "--path"], chdir: workdir, err: File::NULL, &:read) }.to_s.strip
          if File.directory?(path) && File.realpath(path) == File.realpath(expected)
            puts "#{name}: #{gem_name} loads from #{path}"
            true
          else
            warn("#{name}: #{gem_name} loads from #{path.empty? ? "(unknown)" : path}, not the override #{expected}")
            false
          end
        end
      end

      def declares_gem?(gemfile_content, gem_name)
        gemfile_content.match?(/^\s*gem\s+["']#{Regexp.escape(gem_name)}["']/)
      end

      def declares_git_gem?(gemfile_content, gem_name)
        gemfile_content.match?(/^\s*gem\s+["']#{Regexp.escape(gem_name)}["'].*(?:github:|git:)/)
      end
    end
  end
end
