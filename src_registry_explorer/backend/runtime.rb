require_relative 'filesystem_registry'
require_relative 'snapshot_manager'
require_relative 'maintenance_service'
require_relative 'archive_reader'
require_relative 'registry_client'
require_relative 'auto_cleanup'

module RegistryExplorer
  class Runtime
    attr_reader :storage, :manager, :maintenance, :archives, :client, :read_only, :cleanup

    def initialize(root:, read_only: true, auto_refresh: true, registry_url: nil, lock_path: nil, interval: 1800, auto_cleanup: nil)
      configuration = AutoCleanup.parse(auto_cleanup)
      raise InvalidInput, 'REGISTRY_AUTO_CLEANUP requires READ_ONLY_MODE=false' if configuration && read_only
      @storage = FilesystemRegistry.new(root, lock_path: lock_path)
      @read_only = read_only
      @manager = SnapshotManager.new(storage, auto_refresh: auto_refresh, interval: interval)
      @client = RegistryClient.new(registry_url) if registry_url
      @maintenance = MaintenanceService.new(self)
      @archives = ArchiveReader.new(storage)
      @cleanup = AutoCleanup.new(self, configuration) if configuration
    end

    def start
      cleanup&.start
      self
    end

    def refresh = manager.refresh
    def browse = manager.refresh(full: false)
    def stop
      cleanup&.stop
      manager.stop
      client&.close
    end

    def self.default
      @default ||= begin
        base = ENV['REGISTRY_STORAGE_ROOT'] || (ENV['DBG'] ? File.expand_path('../../temp', __dir__) : '/var/lib/registry')
        root = ENV['REGISTRY_ROOT'] || File.join(base, 'docker/registry/v2')
        host = ENV['REGISTRY_HOST']
        url = host && (host.match?(/\Ahttps?:\/\//) ? host : "http://#{host}")
        instance = new(root: root, registry_url: url, read_only: ENV.fetch('READ_ONLY_MODE', ENV['DBG'] ? 'false' : 'true') != 'false',
            auto_refresh: ENV.fetch('CACHE_AUTO_REFRESH', 'true') == 'true', lock_path: ENV['STORAGE_LOCK_PATH'],
            interval: Integer(ENV.fetch('CACHE_REFRESH_INTERVAL', '1800')), auto_cleanup: ENV['REGISTRY_AUTO_CLEANUP'])
        at_exit { instance.stop }
        instance
      end
      @default.start
    end
  end
end
