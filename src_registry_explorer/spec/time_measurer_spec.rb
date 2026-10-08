require 'async'
require_relative '../utils/time_measurer'

RSpec.describe TimeMeasurer do
  it 'keeps measurements from concurrent threads separate' do
    request_measurer = described_class.start_measurement
    refresh_measurer = Thread.new do
      described_class.measure(:refresh) { :done }
      described_class.current_measurer
    end.value

    expect(refresh_measurer).not_to equal(request_measurer)
    expect(request_measurer.times_dict).to be_empty
    expect(refresh_measurer.times_dict).to have_key(:refresh)
  end

  it 'keeps overlapping request fibers separate' do
    first = Fiber.new do
      measurer = described_class.start_measurement
      Fiber.yield
      described_class.measure(:first_request) { :done }
      measurer
    end
    second = Fiber.new do
      measurer = described_class.start_measurement
      Fiber.yield
      described_class.measure(:second_request) { :done }
      measurer
    end

    first.resume
    second.resume
    first_measurer = first.resume
    second_measurer = second.resume

    expect(first_measurer).not_to equal(second_measurer)
    expect(first_measurer.times_dict.keys).to eq([:first_request])
    expect(second_measurer.times_dict.keys).to eq([:second_request])
  end

  it 'shares measurements with child Async tasks' do
    measurer = described_class.start_measurement

    Async do
      described_class.measure(:image) { :done }
    end.wait

    expect(measurer.times_dict).to have_key(:image)
  end

  it 'logs durations without overlap merging' do
    described_class.start_measurement
    described_class.measure(:serial, false) { :done }

    expect { described_class.log_measurers }.to output(/serial/).to_stdout
  end

  it 'logs a stable snapshot when another key is added during output' do
    described_class.start_measurement
    described_class.measure(:first) { :done }
    measurer = described_class.current_measurer
    output = []

    allow(measurer).to receive(:puts) do |line|
      output << line
      described_class.measure(:added_during_log) { :done } if line.include?('| first')
    end

    expect { described_class.log_measurers }.not_to raise_error
    expect(measurer.times_dict).to have_key(:added_during_log)
    expect(output.join).not_to include('added_during_log')
  end
end
