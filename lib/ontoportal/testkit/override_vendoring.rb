require "fileutils"
require_relative "component_config"
require_relative "integration_shell"

module Ontoportal
  module Testkit
    # Points a throwaway component copy at local checkouts of gems it sources
    # from git: vendors each checkout's working tree under OVERRIDES_DIR and
    # rewrites the Gemfile entry to a `path:` source. Unlike a Bundler
    # `local.<gem>` setting in .bundle/config, this survives into the
    # container: the lock records PATH sources and the image build gets the
    # files (see stage_overrides_in_dockerfile!).
    module OverrideVendoring
      include IntegrationShell

      # Where override checkouts are vendored inside each component copy. Inside
      # the build context, so container images see them too.
      OVERRIDES_DIR = ".optk-overrides"

      private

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
      # are unaffected. Uses the copy's configured `dockerfile:` path, which the
      # test image is built from.
      def stage_overrides_in_dockerfile!(name:, workdir:)
        config_path = File.join(workdir, ComponentConfig::DEFAULT_PATH)
        dockerfile = File.expand_path(ComponentConfig.new(config_path).dockerfile, workdir)
        # Never patch a file outside the throwaway copy: an absolute or ../
        # `dockerfile:` would point back at a real checkout.
        unless dockerfile.start_with?(File.expand_path(workdir) + File::SEPARATOR)
          warn("#{name}: test Dockerfile #{dockerfile} is outside the copy at #{workdir}; refusing to patch it")
          return false
        end
        unless File.file?(dockerfile)
          warn("#{name}: test Dockerfile #{dockerfile} not found")
          return false
        end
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
