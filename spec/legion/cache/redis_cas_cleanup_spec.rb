# frozen_string_literal: true

require 'spec_helper'
require 'legion/cache'

RSpec.describe 'Redis CAS callback cleanup' do
  let(:connections) { [] }
  let(:values) { { 'legion:accepted' => "S\x00accepted" } }
  let(:faults) { {} }
  let(:callback_error) do
    error = StandardError.new('cached state changed')
    error.set_backtrace(['owner_callback.rb:12'])
    error
  end

  before do
    @mode = ENV.delete('LEGION_MODE')
    @settings = Legion::Settings[:cache].dup
    @local_settings = Legion::Settings[:cache_local].dup
    Legion::Cache.shutdown
    Legion::Cache.instance_variable_set(:@active_shared_driver, nil)
    Legion::Cache.instance_variable_set(:@connection_options, nil)
    Legion::Settings[:cache].merge!(enabled: true, driver: 'redis', namespace: 'legion', pool_size: 1,
                                    failback_to_local: true, reconnect: { enabled: false })
    Legion::Settings[:cache_local][:enabled] = true
    Legion::Cache::Memory.reset!
    allow(Legion::Cache::Local).to receive(:build_driver).and_return(Legion::Cache::Memory)
    allow(Legion::Cache).to receive(:build_redis_client) { build_connection }
    Legion::Cache.setup
  end

  after do
    faults.clear
    Legion::Cache.shutdown
    Legion::Cache.instance_variable_set(:@active_shared_driver, nil)
    Legion::Cache.instance_variable_set(:@shared_adapter, nil)
    Legion::Cache.instance_variable_set(:@connection_options, nil)
    Legion::Cache::Memory.reset!
    Legion::Settings[:cache].replace(@settings)
    Legion::Settings[:cache_local].replace(@local_settings)
    ENV['LEGION_MODE'] = @mode if @mode
  end

  # Use the published Redis WATCH implementation and a real ConnectionPool.
  # Only wire commands are replaced, so these cases never open a socket.
  def build_connection
    redis = Redis.new
    state = { client: redis, watched: false, closed: false, commands: [] }
    connections << state
    allow(redis).to receive(:ping).and_return('PONG')
    allow(redis._client).to receive(:call_v) { |command, &decode| wire_command(state, command, &decode) }
    allow(redis._client).to receive(:multi) do |&block|
      transaction = double('wire transaction')
      allow(transaction).to receive(:call_v) { |command, &decode| wire_command(state, command, &decode) }
      block.call(transaction)
      state[:watched] = false
      ['OK']
    end
    allow(redis).to receive(:close).and_wrap_original do |original|
      raise faults[:close] if faults[:close]

      state[:closed] = true
      state[:watched] = false
      original.call
    end
    redis
  end

  def wire_command(state, command)
    operation = command.first.to_s.upcase
    state[:commands] << operation
    result = case operation
             when 'WATCH'
               raise faults[:watch] if faults[:watch]

               state[:watched] = true
               'OK'
             when 'UNWATCH'
               raise faults[:unwatch] if faults[:unwatch]

               state[:watched] = false
               'OK'
             when 'GET' then values[command[1]]
             when 'SET'
               values[command[1]] = command[2]
               'OK'
             else raise "unexpected wire command: #{operation}"
             end
    block_given? ? yield(result) : result
  end

  def expect_original_refusal
    expect(Legion::Cache::Local).not_to receive(:cas)
    expect { Legion::Cache.cas('accepted') { raise callback_error } }.to raise_error do |error|
      expect(error).to equal(callback_error)
      expect(error.backtrace).to eq(['owner_callback.rb:12'])
    end
    expect(values).to eq('legion:accepted' => "S\x00accepted")
    expect(Legion::Cache.connected?).to be(true)
    expect(Legion::Cache.using_local?).to be(false)
  end

  it 'releases a clean WATCH abort without discarding or replacing the client' do
    original = connections.first
    expect(Legion::Cache.pool).not_to receive(:discard_current_connection)
    expect_original_refusal

    expect(original[:commands]).to eq(%w[WATCH GET UNWATCH])
    expect(original[:watched]).to be(false)
    expect(original[:closed]).to be(false)
    Legion::Cache.pool.with { |connection| expect(connection).to equal(original[:client]) }
    expect(Legion::Cache.cas('accepted') { 'later' }).to eq('later')
    expect(connections.size).to eq(1)
  end

  it 'discards a failed UNWATCH checkout and gives the next caller a clean client' do
    original = connections.first
    faults[:unwatch] = Redis::ConnectionError.new('cleanup interrupted')
    expect_original_refusal

    expect(original[:closed]).to be(true)
    expect(original[:commands]).not_to include('SET')
    faults.clear
    Legion::Cache.pool.with do |connection|
      expect(connection).not_to equal(original[:client])
      expect(connections.last[:watched]).to be(false)
    end
    expect(Legion::Cache.cas('accepted') { 'later' }).to eq('later')
    expect(connections.size).to eq(2)
  end

  it 'does not mistake a callback connection exception for failed WATCH cleanup' do
    error = Redis::ConnectionError.new('callback rejected')
    error.set_backtrace(['owner_callback.rb:12'])
    allow(self).to receive(:callback_error).and_return(error)
    expect(Legion::Cache.pool).not_to receive(:discard_current_connection)
    expect_original_refusal
    expect(connections.first[:watched]).to be(false)
    expect(connections.first[:closed]).to be(false)
  end

  it 'does not reuse the discarded checkout when close also raises' do
    original = connections.first
    faults[:unwatch] = Redis::ConnectionError.new('cleanup interrupted')
    faults[:close] = IOError.new('close interrupted')
    allow(Legion::Cache).to receive(:handle_exception).and_call_original
    expect(Legion::Cache).to receive(:handle_exception).with(faults[:close], hash_including(operation: :redis_cas_close))
    expect_original_refusal

    expect(original[:watched]).to be(true)
    expect(original[:commands]).not_to include('SET')
    faults.clear
    Legion::Cache.pool.with do |connection|
      expect(connection).not_to equal(original[:client])
      expect(connections.last[:watched]).to be(false)
    end
    expect(Legion::Cache.cas('accepted') { 'later' }).to eq('later')
  end

  it 'retains normal Local fallback for a real Redis error before the callback' do
    faults[:watch] = Redis::ConnectionError.new('backend interrupted')
    expect(Legion::Cache.cas('accepted') { |current| current || 'local' }).to eq('local')
    expect(Legion::Cache.using_local?).to be(true)
    expect(values['legion:accepted']).to eq("S\x00accepted")
  end

  it 'preserves a real Redis command error without a callback or fallback' do
    error = Redis::CommandError.new('WATCH rejected')
    faults[:watch] = error
    expect(Legion::Cache::Local).not_to receive(:cas)
    expect { Legion::Cache.cas('accepted') { raise 'unexpected callback' } }.to(raise_error { |raised| expect(raised).to equal(error) })
    expect(Legion::Cache.using_local?).to be(false)
  end
end
