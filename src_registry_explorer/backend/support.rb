require 'set'
require 'json'
require 'digest'
require 'fileutils'
require 'time'

module RegistryExplorer
  class InvalidInput < StandardError; end
  class UnsafeOperation < StandardError; end
  class ReadOnlyError < StandardError; end

  def self.freeze_data(value)
    return value if value.frozen?
    case value
    when Hash
      value.each { |key, item| freeze_data(key); freeze_data(item) }
    when Array, Set
      value.each { |item| freeze_data(item) }
    end
    value.freeze
  end

  def self.measure(stats, phase)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if respond_to?(:otl_span, true)
      otl_span("registry.#{phase}") do |span|
        result = yield
        attributes = stats.select { |_, value| value.is_a?(Numeric) || value == true || value == false }.transform_keys(&:to_s)
        span&.add_attributes(attributes)
        result
      end
    else
      yield
    end
  ensure
    stats[:"#{phase}_ms"] = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(2)
  end

  def self.log(message, data, level: :info)
    LOGGER.public_send(level, message, data) if defined?(LOGGER)
  end
end
