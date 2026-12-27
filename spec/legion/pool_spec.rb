# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'legion/cache/pool'

RSpec.describe Legion::Cache::Pool do
  it 'classifies connection errors in a fresh process before a Redis Cluster client exists' do
    script = <<~RUBY
      require 'legion/json'
      require 'legion/cache'

      pool = Legion::Cache::Pool
      failure = Dalli::RingError.new('unavailable')
      raise 'Memcached error missed' unless pool.send(:cache_connection_error?, failure)
      raise 'application error misclassified' if pool.send(:cache_connection_error?, RuntimeError.new)

      errors = Redis::Cluster::CommandErrorCollection.new({ 'node' => Redis::BaseConnectionError.new })
      raise 'cluster error missed' unless pool.send(:cache_connection_error?, errors)
    RUBY
    env = { 'LEGION_DNS_BOOTSTRAP' => 'false' }
    _, stderr, status = Open3.capture3(env, RbConfig.ruby, '-rbundler/setup', '-e', script, chdir: File.expand_path('../..', __dir__))
    expect(status).to be_success, stderr
  end

  it 'is a Module' do
    expect(described_class).to be_a(Module)
  end

  context 'when included in a test class' do
    let(:test_class) do
      Class.new do
        include Legion::Cache::Pool
      end
    end
    let(:instance) { test_class.new }

    it '#connected? returns false initially' do
      expect(instance.connected?).to eq(false)
    end

    it '#timeout returns an integer' do
      expect(instance.timeout).to be_a(Integer)
    end

    it '#pool_size returns an integer' do
      expect(instance.pool_size).to be_a(Integer)
    end
  end

  it 'defines expected instance methods' do
    expect(described_class.instance_methods).to include(:connected?, :size, :timeout, :pool_size, :available, :close, :restart)
  end
end
