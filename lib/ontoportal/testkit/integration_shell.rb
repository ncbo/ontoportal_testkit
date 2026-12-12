require_relative "integration_config"

module Ontoportal
  module Testkit
    # Process and config helpers shared by the maintainer-only runners
    # (IntegrationTasks, StackWalk): run commands in a component copy, invoke
    # testkit tasks there, and read the integration config.
    module IntegrationShell
      private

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

      def integration_config
        @integration_config ||= Ontoportal::Testkit::IntegrationConfig.new
      end

      def testkit_root
        Ontoportal::Testkit.root
      end

      def run_testkit_task_or_abort!(task_name:, chdir:)
        cmd, env = testkit_task_invocation(task_name)
        run_or_abort!(cmd, chdir: chdir, env: env)
      end

      def run_testkit_task_or_warn!(task_name:, chdir:, env: {})
        cmd, task_env = testkit_task_invocation(task_name)
        run_or_warn!(cmd, chdir: chdir, env: env.merge(task_env))
      end

      # Loads the testkit through the component's bundle, i.e. the vendored copy
      # under OVERRIDES_DIR (callers check overrides_loaded? first). Adding this
      # checkout's lib/ to the load path as well would load version.rb twice.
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
          ["bundle", "exec", "ruby", "-e", ruby_cmd],
          {"OPTK_TASK" => task_name}
        ]
      end

      # The runners are themselves launched via `bundle exec rake` from the
      # testkit, so BUNDLE_GEMFILE, RUBYOPT=-rbundler/setup and a Ruby-pinned
      # PATH are set. Left in place, every child `bundle ...` in a component
      # copy would use the testkit's Gemfile and write `bundle config --local`
      # into the testkit's .bundle/config. Run children with Bundler's env
      # cleared. That restores the env from before Bundler loaded, so pass
      # anything a child needs through the explicit env hash, never ENV[]= in
      # this process.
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

      # Re-resolve only the overridden gems after their Gemfile entries were
      # rewritten to path: sources. --conservative keeps every other locked
      # version.
      def unlock_command(gem_names)
        ["bundle", "lock", "--update", *gem_names, "--conservative"]
      end

      def git_short_sha(path)
        sha = IO.popen(["git", "-C", path, "rev-parse", "--short", "HEAD"], err: File::NULL, &:read).to_s.strip
        sha.empty? ? "no-git" : sha
      end
    end
  end
end
