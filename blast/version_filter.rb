# Version-scopes the databases SequenceServer serves.
#
# Loaded with: sequenceserver -r /opt/emobase.rb
#
# SequenceServer has no notion of an EMOBase Database Version: it serves every
# BLAST database in database_dir and accepts any of their ids on POST. The
# species site embeds it for one selected version at a time — the same way it
# embeds JBrowse2 for one selected assembly — so blast.astro puts
# ?version=<numeric version id> on the iframe URL.
#
# This extension reads that id and hides the databases of every other version:
#
#   * Database.all  -> the picker (and tree, if enabled) lists one version.
#   * BLAST::Job#validate_databases -> a POST naming another version's
#     database is rejected.
#   * Database[] and Database.ids are left untouched, so existing jobs and
#     sequence downloads keep resolving after a version switch.
#
# The query string is enough for the normal flow: SequenceServer's form.js
# forwards location.search to searchdata.json and POSTs to
# window.location.href. It is lost on reload (search.js strips the query) and
# after the POST redirect, so the first request that carries it also stores it
# in a small Path=/blast cookie.
#
# Database files are named {blastDBPath}/v{versionID}a{assemblyID}-{type}
# (emobase-genomics SetupBlastHandler), so the version comes from the basename.
# Files that no longer exist are filtered out too: that is how deleting a
# version or assembly stops it being offered without restarting the container.

require 'rack/utils'

module EMOBase
  VERSION_RE = /\Av(\d+)a\d+-(?:genome|protein|rna)\z/
  COOKIE = 'blast-version'.freeze
  COOKIE_PATH = '/blast'.freeze
  DB_PATH = ENV.fetch('EMOBASE_BLAST_DB_PATH', '/db')

  class << self
    # The unfiltered collection, i.e. SequenceServer's original Database.all.
    def unscoped_all
      SequenceServer::Database.emobase_unscoped_all
    end

    def version_of(database)
      File.basename(database.name)[VERSION_RE, 1]
    end

    # A BLAST database's name is the base path, not a file: makeblastdb writes
    # <name>.nsq, <name>.nin, ... next to it. Never call File.exist? on it.
    def present?(database)
      dir = File.dirname(database.name)
      base = File.basename(database.name)
      entries(dir).any? { |entry| entry.start_with?("#{base}.") }
    end

    def available?(version)
      version = version.to_s
      return false unless version.match?(/\A\d+\z/)

      unscoped_all.any? { |db| version_of(db) == version && present?(db) }
    end

    # The ids a search may select from. BLAST::Job#validate_databases is
    # prepended below to use this instead of Database.ids, so a POST cannot
    # name another version's database. Database.ids itself stays global: a
    # result page opened after switching versions must still download its own
    # hits (Sequence::Retriever validates against Database.ids).
    def scoped_ids
      SequenceServer::Database.all.map(&:id)
    end

    # Written by emobase-genomics finalizeBlastRelease. Used only when the
    # request carries neither ?version= nor a valid cookie (e.g. the portal's
    # own /blast/ URL, which has no Astro page to resolve a version).
    def default_version
      value = File.read(File.join(DB_PATH, '.default-version')).strip
      value.match?(/\A\d+\z/) ? value : nil
    rescue SystemCallError
      nil
    end

    def set_cookie(response, version)
      cookie(response, version)
    end

    def clear_cookie(response)
      cookie(response, '', max_age: 0)
    end

    def reset_request_cache!
      Thread.current[:emobase_blast_version] = nil
      Thread.current[:emobase_blast_dirs] = {}
    end

    private

    def cookie(response, value, max_age: nil)
      options = {
        value: value,
        path: COOKIE_PATH,
        httponly: true,
        same_site: :lax
      }
      options[:max_age] = max_age unless max_age.nil?

      if response.respond_to?(:set_cookie)
        response.set_cookie(COOKIE, options)
      else
        header = Rack::Utils.set_cookie_header(COOKIE, options)
        existing = response.headers['set-cookie']
        response.headers['set-cookie'] = [existing, header].compact.join("\n")
      end
    end

    def entries(dir)
      Thread.current[:emobase_blast_dirs] ||= {}
      Thread.current[:emobase_blast_dirs][dir] ||= begin
        Dir.children(dir)
      rescue SystemCallError
        []
      end
    end
  end
end

module SequenceServer
  # Fail fast rather than silently serving every version's databases if a
  # SequenceServer bump renames the methods this extension hooks into. The
  # image is pinned, so this should only fire when someone bumps it without
  # updating the extension.
  unless Database.respond_to?(:all) && Database.respond_to?(:ids)
    raise 'blast/version_filter.rb: SequenceServer::Database no longer exposes all/ids; update the extension for this SequenceServer version'
  end
  unless Routes.respond_to?(:before)
    raise 'blast/version_filter.rb: SequenceServer::Routes no longer exposes before; update the extension for this SequenceServer version'
  end

  class Database
    class << self
      unless method_defined?(:emobase_unscoped_all)
        alias_method :emobase_unscoped_all, :all
      end

      # Version-scoped and file-lifecycle-aware database list. Everything that
      # enumerates databases (the picker, the tree, Database.each) goes through
      # here; Database[] and Database.ids still use the full collection on
      # purpose, so old result pages keep working after a version switch.
      def all
        list = emobase_unscoped_all.select { |db| EMOBase.present?(db) }
        version = Thread.current[:emobase_blast_version]
        return list if version.nil?

        list.select { |db| EMOBase.version_of(db) == version }
      end
    end
  end

  # Scope only search submission, not sequence retrieval/downloads.
  module BLAST
    class Job
      unless method_defined?(:validate_databases) || private_method_defined?(:validate_databases)
        raise 'blast/version_filter.rb: SequenceServer::BLAST::Job#validate_databases not found; update the extension for this SequenceServer version'
      end

      prepend(Module.new do
        private

        def validate_databases(database_ids)
          ids = EMOBase.scoped_ids
          return true if database_ids.is_a?(Array) && !database_ids.empty? &&
                         (ids & database_ids).length == database_ids.length

          fail SequenceServer::InputError,
               "Database id should be one of: #{ids.join("\n")}."
        end
      end)
    end
  end
end

unless EMOBase.const_defined?(:ROUTES_PATCHED, false)
  EMOBase::ROUTES_PATCHED = true

  SequenceServer::Routes.before do
    EMOBase.reset_request_cache!

    requested = begin
      request.GET['version'].to_s.strip
    rescue StandardError
      ''
    end
    requested = nil unless requested.match?(/\A\d+\z/)

    selected = nil
    # TODO(blast): an explicit ?version=N that exists in genomics but has no
    # BLAST database files yet falls through to the cookie/.default-version
    # below and serves another version's databases. A requested numeric version
    # should stay selected even when no databases are present (so Database.all
    # is empty and the page shows "not ready" instead of the wrong version).
    # Deferred: current versions all have BLAST databases built. Revisit when
    # adding/deleting versions or if BLAST DB files can be missing temporarily.
    # See emobase-blast-version-fallback-2026-12-21 note in the workspace plan
    # directory for the proposed fix and test cases.
    if requested && EMOBase.available?(requested)
      selected = requested
      EMOBase.set_cookie(response, requested)
    else
      cookie = request.cookies[EMOBase::COOKIE].to_s.strip
      if cookie.match?(/\A\d+\z/) && EMOBase.available?(cookie)
        selected = cookie
      else
        selected = EMOBase.default_version
        selected = nil unless selected && EMOBase.available?(selected)
        EMOBase.clear_cookie(response) if requested || cookie.match?(/\A\d+\z/)
      end
    end

    Thread.current[:emobase_blast_version] = selected
  end
end
