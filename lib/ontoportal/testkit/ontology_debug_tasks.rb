require "shellwords"

module Ontoportal
  module Testkit
    # Local "debug an ontology end-to-end" workflow driven by ncbo_cron CLIs.
    #
    # Topology: fully-local stack (test:docker:up:all) + ncbo_cron's
    # bin/ncbo_ontology_{import,pull,process} scripts. Reprocessing happens
    # against a disposable local triplestore, with the ontology file pulled
    # over HTTPS from a remote BioPortal API via each submission's pullLocation.
    class OntologyDebugTasks
      DEFAULT_SOURCE_PORTAL_URL = "https://data.bioontology.org".freeze
      DEFAULT_ADMIN_USER = "admin".freeze
      DEFAULT_ADMIN_EMAIL = "admin@example.org".freeze

      def local_up
        Rake::Task["test:docker:up:all"].invoke
        seed_admin_user
      end

      def import(acronym)
        require_acronym!(acronym)
        cmd = [
          "bundle exec bin/ncbo_ontology_import",
          "-o #{Shellwords.escape(acronym)}",
          "--from #{Shellwords.escape(source_portal_url)}",
          "--from-apikey #{Shellwords.escape(source_portal_apikey)}",
          "--admin-user #{Shellwords.escape(admin_user)}"
        ].join(" ")
        in_ncbo_cron(cmd)
      end

      def process(acronym)
        require_acronym!(acronym)
        in_ncbo_cron("bundle exec bin/ncbo_ontology_pull -o #{Shellwords.escape(acronym)}")
        in_ncbo_cron("bundle exec bin/ncbo_ontology_process -o #{Shellwords.escape(acronym)}")
      end

      private

      def source_portal_url
        ENV.fetch("OPTK_SOURCE_PORTAL_URL", DEFAULT_SOURCE_PORTAL_URL)
      end

      def source_portal_apikey
        key = ENV["OPTK_SOURCE_PORTAL_APIKEY"].to_s.strip
        if key.empty?
          abort_with(
            "OPTK_SOURCE_PORTAL_APIKEY is required. Get an apikey from " \
            "#{source_portal_url}/account and export it before running this task."
          )
        end
        key
      end

      def admin_user
        ENV.fetch("OPTK_ADMIN_USER", DEFAULT_ADMIN_USER)
      end

      def ncbo_cron_path
        @ncbo_cron_path ||= resolve_ncbo_cron_path
      end

      def resolve_ncbo_cron_path
        candidates = []
        candidates << ENV["OPTK_NCBO_CRON_PATH"] if ENV["OPTK_NCBO_CRON_PATH"]
        candidates << Dir.pwd
        candidates << File.expand_path("../ncbo_cron", Dir.pwd)

        candidates.compact.each do |path|
          return File.expand_path(path) if ncbo_cron_checkout?(path)
        end

        abort_with(
          "Could not find an ncbo_cron checkout. Looked in: #{candidates.join(", ")}. " \
          "Set OPTK_NCBO_CRON_PATH to the absolute path of your ncbo_cron clone."
        )
      end

      def ncbo_cron_checkout?(path)
        File.file?(File.join(path, "bin", "ncbo_ontology_import")) &&
          File.file?(File.join(path, "bin", "ncbo_ontology_process")) &&
          File.file?(File.join(path, "bin", "ncbo_ontology_pull"))
      end

      def seed_admin_user
        script = <<~RUBY
          require_relative "config/config"
          username = #{admin_user.inspect}
          existing = LinkedData::Models::User.find(username).first
          if existing
            puts "[testkit] admin user '\#{username}' already exists"
          else
            role_value = LinkedData::Models::Users::Role::ADMIN
            role = LinkedData::Models::Users::Role.find(role_value).first
            role ||= LinkedData::Models::Users::Role.new(role: role_value).save
            user = LinkedData::Models::User.new(
              username: username,
              email: #{DEFAULT_ADMIN_EMAIL.inspect},
              password: "admin",
              role: [role]
            )
            if user.valid?
              user.save
              puts "[testkit] seeded admin user '\#{username}'"
            else
              abort "[testkit] failed to seed admin user: \#{user.errors}"
            end
          end
        RUBY
        in_ncbo_cron("bundle exec ruby -e #{Shellwords.escape(script)}")
      end

      def in_ncbo_cron(cmd)
        full = "cd #{Shellwords.escape(ncbo_cron_path)} && #{cmd}"
        puts "[testkit] (in #{ncbo_cron_path}) #{cmd}"
        system(full) || abort_with("Command failed: #{cmd}")
      end

      def require_acronym!(acronym)
        return unless acronym.nil? || acronym.to_s.strip.empty?

        abort_with("Ontology acronym is required, e.g. rake 'test:testkit:ontology:import[DOID]'")
      end

      def abort_with(msg)
        warn(msg)
        exit(1)
      end
    end
  end
end
