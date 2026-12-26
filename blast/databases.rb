# Keeps SequenceServer's in-memory database list in sync with individual
# database files in /db, without restarting the container.
#
# Loaded with: sequenceserver -r /opt/emobase.rb
#
# The genomics workers call:
#   PUT    /_emobase/databases/:name       -> publish/replace one database
#   DELETE /_emobase/databases             -> remove databases by name (JSON body)
#
# The public nginx entrypoint blocks /blast/_emobase/; only services on the
# internal Docker network can reach these routes.

require 'digest/md5'
require 'json'
require 'open3'
require 'time'
require 'rack/csrf'

module EMOBaseDatabases
  NAME_RE = /\Av\d+a\d+-(?:genome|protein|rna)\z/
  DB_PATH = File.expand_path(ENV.fetch('EMOBASE_BLAST_DB_PATH', '/db'))
  MUTEX = Mutex.new

  class << self
    def valid_name?(name)
      name.is_a?(String) && NAME_RE.match?(name)
    end

    def path_for(name)
      File.join(DB_PATH, name)
    end

    def database_for(name)
      path = path_for(name)
      stdout, stderr, status = Open3.capture3('blastdbcmd', '-db', path, '-metadata')
      unless status.success?
        raise "blastdbcmd -metadata failed for #{path}: #{stderr.strip}"
      end

      meta = JSON.parse(stdout)
      updated_on = begin
        Time.parse(meta.fetch('last-updated')).strftime('%b %e, %Y %l:%M %p')
      rescue ArgumentError, KeyError
        meta['last-updated'].to_s
      end

      SequenceServer::Database.new(
        path,
        meta.fetch('description').to_s,
        meta.fetch('dbtype').to_s.dup,
        meta.fetch('number-of-sequences').to_s,
        meta.fetch('number-of-letters').to_s,
        updated_on,
        meta.fetch('db-version').to_s,
        categories_for(path)
      )
    end

    def publish(name)
      db = database_for(name)
      MUTEX.synchronize do
        updated = collection.dup
        updated[db.id] = db
        replace_collection(updated)
      end
      db
    end

    def unpublish(names)
      ids = names.map { |name| Digest::MD5.hexdigest(path_for(name)) }
      MUTEX.synchronize do
        updated = collection.dup
        ids.each { |id| updated.delete(id) }
        replace_collection(updated)
      end
    end

    def collection
      SequenceServer::Database.send(:collection)
    end

    def replace_collection(updated)
      SequenceServer::Database.instance_variable_set(:@collection, updated)
    end

    private

    def categories_for(path)
      prefix = DB_PATH.end_with?('/') ? DB_PATH : "#{DB_PATH}/"
      rel = path.start_with?(prefix) ? path[prefix.length..] : path
      parts = rel.split('/')
      parts[0...-1] || []
    end
  end
end

unless SequenceServer::Database.respond_to?(:collection, true)
  raise 'blast/databases.rb: SequenceServer::Database no longer exposes collection; update the extension for this SequenceServer version'
end

unless SequenceServer::Routes.respond_to?(:before) && SequenceServer::Routes.respond_to?(:put)
  raise 'blast/databases.rb: SequenceServer::Routes no longer exposes routes; update the extension for this SequenceServer version'
end

# SequenceServer normally exits (or prompts in a terminal) when database_dir is
# empty at startup. A fresh deployment starts with an empty /db and receives
# databases later through the registry, so let it start with an empty collection.
module SequenceServerEmptyDatabase
  private

  def init_database
    super
  rescue SequenceServer::NO_BLAST_DATABASE_FOUND
    SequenceServer::Database.collection = []
  end
end

SequenceServer.singleton_class.prepend(SequenceServerEmptyDatabase)

# Internal POST/PUT/DELETE routes carry no browser CSRF token; nginx blocks
# public access to /_emobase/, so only internal services can call them.
Rack::Csrf.prepend(Module.new do
  def skip_checking(request)
    return true if request.path_info.start_with?('/_emobase/databases')
    super
  end
end)

SequenceServer::Routes.put '/_emobase/databases/:name' do
  content_type :json
  name = params[:name].to_s
  unless EMOBaseDatabases.valid_name?(name)
    halt 400, { error: "invalid BLAST database name: #{name}" }.to_json
  end

  begin
    db = EMOBaseDatabases.publish(name)
    {
      name: File.basename(db.name),
      id: db.id,
      title: db.title,
      type: db.type,
      nsequences: db.nsequences,
      ncharacters: db.ncharacters
    }.to_json
  rescue StandardError => e
    halt 500, { error: e.message }.to_json
  end
end

SequenceServer::Routes.delete '/_emobase/databases' do
  content_type :json
  begin
    payload = JSON.parse(request.body.read)
  rescue JSON::ParserError => e
    halt 400, { error: "invalid JSON body: #{e.message}" }.to_json
  end

  names = payload['names']
  unless names.is_a?(Array) && names.all? { |name| EMOBaseDatabases.valid_name?(name) }
    halt 400, { error: 'body must be {"names": ["v<version>a<assembly>-<type>", ...]}' }.to_json
  end

  EMOBaseDatabases.unpublish(names)
  status 204
  ''
end

SequenceServer::Routes.get '/_emobase/databases' do
  content_type :json
  EMOBaseDatabases.collection.values.sort_by(&:name).map do |db|
    {
      name: File.basename(db.name),
      path: db.name,
      id: db.id,
      title: db.title,
      type: db.type,
      nsequences: db.nsequences,
      ncharacters: db.ncharacters,
      updated_on: db.updated_on,
      format: db.format
    }
  end.to_json
end
