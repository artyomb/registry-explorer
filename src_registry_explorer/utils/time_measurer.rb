require 'set'
require_relative 'common_utils'
class TimeMeasurer
  @order_mutex = Mutex.new
  @total_measurers_count = 0

  def times_dict
    @times_dict
  end

  def order
    @order
  end

  def self.start_measurement
    measurer = new
    Fiber[:registry_explorer_time_measurer] = [Thread.current, measurer]
    measurer
  end

  def self.measure(key, one_simultaneous = true, &block)
    current_measurer.send(:measure, key, one_simultaneous, &block)
  end

  def self.current_measurer
    # Fiber storage is inherited by Async children and can also be inherited by new threads.
    context = Fiber[:registry_explorer_time_measurer]
    return context[1] if context && context[0].equal?(Thread.current)

    start_measurement
  end

  def self.log_measurers
    current_measurer.send(:log_measurers)
  end

  def self.next_order
    @order_mutex.synchronize { @total_measurers_count += 1 }
  end
  private_class_method :next_order

  private

  def initialize
    @times_dict = {}
    @mutex = Mutex.new
    @order = self.class.send(:next_order)
  end

  def measure(key, one_simultaneous, &block)
    @mutex.synchronize do
      @times_dict[key] ||= { time_ranges: Set.new, one_simultaneous: one_simultaneous }
    end
    start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    end_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @mutex.synchronize do
      @times_dict[key][:time_ranges].add({ start: start_time, end: end_time })
    end
    result
  end

  def log_measurers
    measurements = @mutex.synchronize do
      @times_dict.map do |key, value|
        [key, value[:time_ranges].to_a, value[:one_simultaneous]]
      end
    end
    if ENV['CACHE_DIAGNOSTICS'] != 'true' && ENV['RACK_ENV'] != 'test'
      unless measurements.empty?
        durations = measurements.to_h do |key, time_ranges, one_simultaneous|
          ["#{key}_ms", (calculate_duration(time_ranges, one_simultaneous) * 1000).round(2)]
        end
        LOGGER.info('Registry page phases', durations) if defined?(LOGGER)
      end
      return
    end
    puts "Measurers in #{@order} set:"
    puts "-" * 80
    puts "| %-60s | %-15s |" % ["Operation", "Time (ms)"]
    puts "-" * 80
    measurements.each do |key, time_ranges, one_simultaneous|
      puts "| %-60s | %15.2f |" % [key, calculate_duration(time_ranges, one_simultaneous) * 1000]
    end
    puts "-" * 80
  end

  def calculate_duration(time_ranges, one_simultaneous)
    if one_simultaneous
      calculate_unique_duration(time_ranges)
    else
      time_ranges.sum do |range|
        range[:end] - range[:start]
      end
    end
  end
end
