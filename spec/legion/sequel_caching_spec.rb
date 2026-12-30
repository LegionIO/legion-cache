# frozen_string_literal: true

require 'spec_helper'
require 'legion/cache'
require 'sequel'

database = Sequel.sqlite
database.create_table(:sequel_cache_entries) do
  primary_key :id
  String :name
end
Sequel::Model.db = database

module CacheSpec
  class SequelCacheEntry < Sequel::Model
    include Legion::Logging::Helper
  end
end

RSpec.describe CacheSpec::SequelCacheEntry do
  before do
    Legion::Cache.shutdown
    @mode = ENV.fetch('LEGION_MODE', nil)
    ENV['LEGION_MODE'] = 'lite'
    Legion::Cache.setup
    described_class.plugin :caching, Legion::Cache, ttl: 5
  end

  after do
    Legion::Cache.shutdown
    described_class.dataset.delete
    @mode ? ENV['LEGION_MODE'] = @mode : ENV.delete('LEGION_MODE')
  end

  it 'fills an empty cache from SQLite, serves a cached row and expires at the configured TTL' do
    store = Legion::Cache::Memory.instance_variable_get(:@store)
    allow(store).to receive(:monotonic_now).and_return(0)
    entry = described_class.create(name: 'original')
    key = described_class.cache_key(entry.id)
    expect(Legion::Cache.get(key)).to be_nil

    cached = described_class[entry.id]
    expect(cached.name).to eq('original')
    writer = Legion::Cache.send(:async_writer)
    writer.stop
    expect(Legion::Cache.get(key)).to equal(cached)
    described_class.where(id: entry.id).update(name: 'updated')
    expect(described_class[entry.id].name).to eq('original')

    writer.start
    allow(store).to receive(:monotonic_now).and_return(5)
    expect(Legion::Cache.get(key)).to be_nil
    refreshed = described_class[entry.id]
    expect(refreshed.name).to eq('updated')
    writer.stop
    expect(Legion::Cache.get(key)).to equal(refreshed)
  end
end
