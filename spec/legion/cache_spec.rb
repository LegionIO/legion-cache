# frozen_string_literal: true

require 'spec_helper'
require 'legion/cache'

RSpec.describe Legion::Cache do
  before do
    described_class.shutdown
    @mode = ENV.fetch('LEGION_MODE', nil)
    ENV['LEGION_MODE'] = 'lite'
    Legion::Settings[:cache][:enabled] = true
    described_class.setup
  end

  describe '.read_entries' do
    it 'requires named keys and accepts unrelated task context on each checked read' do
      expect(described_class.read_entries(keys: ['one'], task_id: 1)).to eq('one' => nil)
      expect { described_class.read_entries(['one']) }.to raise_error(ArgumentError)
      [Legion::Cache::Memory, Legion::Cache::Local, Legion::Cache::Redis, Legion::Cache::Memcached].each do |driver|
        expect { driver.checked_mget(['one']) }.to raise_error(ArgumentError)
      end
    end

    it 'keeps an explicit miss distinct from false and an incomplete batch' do
      described_class.set_sync('first', false)
      expect(described_class.read_entries(keys: %w[first absent])).to eq('first' => false, 'absent' => nil)
      allow(Legion::Cache::Memory).to receive(:checked_mget).and_return('first' => false)
      expect(described_class.read_entries(keys: %w[first absent])).to be_nil
    end

    it 'rejects a suppressed Memory failure even when still connected' do
      allow(Legion::Cache::Memory.instance_variable_get(:@store)).to receive(:mget).and_raise(IOError, 'interrupted')
      expect(described_class.read_entries(keys: ['one'])).to be_nil
      expect(described_class.connected?).to be(true)
    end
  end

  after do
    described_class.shutdown
    @mode ? ENV['LEGION_MODE'] = @mode : ENV.delete('LEGION_MODE')
  end

  it 'caches false values without recomputing them' do
    expect(described_class.fetch('key') { false }).to be(false) # rubocop:disable Style/RedundantFetchBlock
    expect(described_class.fetch('key') { raise 'unexpected recomputation' }).to be(false)
  end

  it 'propagates application fetch errors without writing a value' do
    expect { described_class.fetch('key') { raise IOError, 'application failure' } }.to raise_error(IOError, 'application failure')
    expect(described_class.get('key')).to be_nil
    expect(described_class.connected?).to be(true)
  end

  it 'atomically updates the cached value through cas' do
    described_class.set_sync('counter', 4)
    expect(described_class.cas('counter') { |current| current + 3 }).to eq(7)
    expect(described_class.get('counter')).to eq(7)
  end

  it 'does not commit a failing cas block' do
    described_class.set_sync('counter', 4)
    expect { described_class.cas('counter') { raise IOError, 'application failure' } }.to raise_error(IOError, 'application failure')
    expect(described_class.get('counter')).to eq(4)
  end
end
