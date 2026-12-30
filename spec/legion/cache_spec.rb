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

  describe '.set' do
    it 'writes and expires a positional TTL through the Memory backend' do
      store = Legion::Cache::Memory.instance_variable_get(:@store)
      allow(store).to receive(:monotonic_now).and_return(0)

      expect(described_class.set('positional', 'value', 5, async: false)).to be(true)
      expect(described_class.get('positional')).to eq('value')
      allow(store).to receive(:monotonic_now).and_return(5)
      expect(described_class.get('positional')).to be_nil
    end

    it 'gives explicit keyword TTLs precedence including nil, false and zero' do
      previous_ttl = Legion::Settings[:cache][:default_ttl]
      Legion::Settings[:cache][:default_ttl] = 20
      store = Legion::Cache::Memory.instance_variable_get(:@store)
      allow(store).to receive(:monotonic_now).and_return(0)
      { 'nil' => nil, 'false' => false, 'zero' => 0, 'keyword' => 3 }.each do |key, ttl|
        expect(described_class.set(key, 'value', 1, ttl: ttl, async: false)).to be(true)
      end

      allow(store).to receive(:monotonic_now).and_return(2)
      expect(described_class.mget('nil', 'false', 'zero', 'keyword').values).to eq(['value'] * 4)
      allow(store).to receive(:monotonic_now).and_return(3)
      expect(described_class.get('keyword')).to be_nil
      allow(store).to receive(:monotonic_now).and_return(20)
      expect(described_class.mget('nil', 'false', 'zero')).to eq('nil' => nil, 'false' => nil, 'zero' => 'value')
    ensure
      Legion::Settings[:cache][:default_ttl] = previous_ttl
    end

    it 'preserves synchronous backend failures for both TTL calling styles' do
      allow(Legion::Cache::Memory).to receive(:set_sync).and_return(false)
      expect(described_class.set('failed', 'value', 5, async: false)).to be(false)
      expect(described_class.set('failed', 'value', ttl: 5, async: false)).to be(false)

      allow(Legion::Cache::Memory).to receive(:set_sync).and_raise(IOError, 'write interrupted')
      expect { described_class.set('failed', 'value', 5, async: false) }.to raise_error(IOError, 'write interrupted')
      expect { described_class.set('failed', 'value', ttl: 5, async: false) }.to raise_error(IOError, 'write interrupted')
    end

    it 'still rejects extra positional arguments' do
      expect { described_class.set('invalid', 'value', 5, 6) }.to raise_error(ArgumentError)
    end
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
