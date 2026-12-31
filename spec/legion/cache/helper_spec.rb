# frozen_string_literal: true

require 'spec_helper'
require 'legion/cache'

RSpec.describe Legion::Cache::Helper do
  let(:helper_class) do
    Class.new do
      include Legion::Cache::Helper

      def lex_filename
        'microsoft_teams'
      end
    end
  end

  let(:bare_class) do
    stub_const('Legion::Extensions::MyExtension::Runners::Foo', Class.new do
      include Legion::Cache::Helper
    end)
  end

  let(:custom_ttl_class) do
    Class.new do
      include Legion::Cache::Helper

      def lex_filename
        'custom_lex'
      end

      def cache_default_ttl
        600
      end
    end
  end

  subject { helper_class.new }

  describe 'FALLBACK_TTL' do
    it 'is 3600' do
      expect(Legion::Cache::Helper::FALLBACK_TTL).to eq(3600)
    end
  end

  describe '#cache_default_ttl' do
    it 'returns the settings value' do
      expect(subject.cache_default_ttl).to eq(3600)
    end

    it 'falls back to FALLBACK_TTL when settings key is nil' do
      allow(Legion::Settings).to receive(:dig).with(:cache, :default_ttl).and_return(nil)
      expect(subject.cache_default_ttl).to eq(3600)
    end

    it 'can be overridden by a LEX' do
      obj = custom_ttl_class.new
      expect(obj.cache_default_ttl).to eq(600)
    end

    it 'reports exceptions and falls back when settings lookup fails' do
      allow(Legion::Settings).to receive(:dig).with(:cache, :default_ttl).and_raise(StandardError, 'boom')
      allow(subject).to receive(:handle_exception)

      expect(subject.cache_default_ttl).to eq(3600)
      expect(subject).to have_received(:handle_exception).with(
        an_instance_of(StandardError),
        level:     :warn,
        handled:   true,
        operation: :cache_default_ttl
      )
    end
  end

  describe '#local_cache_default_ttl' do
    it 'returns the local settings value' do
      expect(subject.local_cache_default_ttl).to eq(21_600)
    end

    it 'falls back to cache_default_ttl when local key is nil' do
      allow(Legion::Settings).to receive(:dig).with(:cache_local, :default_ttl).and_return(nil)
      allow(Legion::Settings).to receive(:dig).with(:cache, :default_ttl).and_return(120)
      expect(subject.local_cache_default_ttl).to eq(120)
    end

    it 'reports exceptions and falls back to cache_default_ttl when local lookup fails' do
      allow(Legion::Settings).to receive(:dig).with(:cache_local, :default_ttl).and_raise(StandardError, 'boom')
      allow(subject).to receive(:handle_exception)
      allow(subject).to receive(:cache_default_ttl).and_return(90)

      expect(subject.local_cache_default_ttl).to eq(90)
      expect(subject).to have_received(:handle_exception).with(
        an_instance_of(StandardError),
        level:     :warn,
        handled:   true,
        operation: :local_cache_default_ttl
      )
    end
  end

  describe '#cache_namespace' do
    it 'derives from lex_filename' do
      expect(subject.cache_namespace).to eq('microsoft_teams')
    end

    it 'derives from class name when lex_filename is not defined' do
      obj = bare_class.new
      expect(obj.cache_namespace).to eq('my_extension')
    end
  end

  describe 'mutation behavior' do
    let(:memory) { Legion::Cache::Memory }
    let(:now) { 1000.0 }

    before do
      @mode = ENV.fetch('LEGION_MODE', nil)
      ENV['LEGION_MODE'] = 'lite'
      Legion::Cache.shutdown
      memory.reset!
      allow(memory.instance_variable_get(:@store)).to receive(:monotonic_now).and_return(now)
      Legion::Cache.setup
      allow(Legion::Cache::Local).to receive(:build_driver).and_return(memory)
      allow(Legion::Cache::Local).to receive(:local_settings).and_return(Legion::Cache::Settings.local)
      Legion::Cache::Local.setup
    end

    after do
      Legion::Cache.shutdown
      memory.reset!
      @mode ? ENV['LEGION_MODE'] = @mode : ENV.delete('LEGION_MODE')
    end

    def drain_mutations
      [Legion::Cache, Legion::Cache::Local].each do |tier|
        writer = tier.instance_variable_get(:@async_writer)
        writer.stop
        writer.start
      end
    end

    it 'atomically retains concurrent helper updates in the native store and isolates namespaces' do
      barrier = Concurrent::CyclicBarrier.new(4)
      workers = Array.new(4) do
        Thread.new do
          barrier.wait(2)
          25.times do
            subject.cache_cas(':counter', task_id: 1) do |current|
              Thread.pass
              (current || 0) + 1
            end
          end
        end
      end
      workers.each(&:value)

      expect(subject.cache_get(':counter')).to eq(100)
      expect(custom_ttl_class.new.cache_cas(':counter') { 7 }).to eq(7)
      expect(subject.cache_get(':counter')).to eq(100)
      expect(Legion::Cache.get(':counter')).to be_nil
    end

    it 'applies explicit, extension-default and PHI expiry through native CAS' do
      custom = custom_ttl_class.new
      expect(custom.cache_cas(':default') { 'default' }).to eq('default')
      expect(custom.cache_cas(':short', ttl: 10) { 'short' }).to eq('short')
      expect(custom.cache_cas(':phi', ttl: 7200, phi: true) { 'sensitive' }).to eq('sensitive')
      expect(custom.cache_cas(':ordinary', ttl: 7200) { 'ordinary' }).to eq('ordinary')

      allow(memory.instance_variable_get(:@store)).to receive(:monotonic_now).and_return(now + 11)
      expect(custom.cache_get(':short')).to be_nil
      expect(custom.cache_get(':default')).to eq('default')
      allow(memory.instance_variable_get(:@store)).to receive(:monotonic_now).and_return(now + 600)
      expect(custom.cache_get(':default')).to be_nil
      allow(memory.instance_variable_get(:@store)).to receive(:monotonic_now).and_return(now + 3600)
      expect(custom.cache_get(':phi')).to be_nil
      expect(custom.cache_get(':ordinary')).to eq('ordinary')
    end

    it 'preserves a failing callback exception and the previously committed value' do
      subject.cache_cas(':accepted') { 'accepted' }
      error = IOError.new('callback failed')
      error.set_backtrace(['cache_callback.rb:12'])

      expect { subject.cache_cas(':accepted') { raise error } }.to raise_error do |raised|
        expect(raised).to equal(error)
        expect(raised.backtrace).to eq(['cache_callback.rb:12'])
      end
      expect(subject.cache_get(':accepted')).to eq('accepted')
      expect(Legion::Cache.connected?).to be(true)
    end

    it 'preserves native unavailability without evaluating the callback or replacing prior state' do
      subject.cache_cas(':accepted') { 'accepted' }
      allow(Legion::Cache).to receive(:connected?).and_return(false)

      expect(subject.cache_cas(':accepted') { raise 'unexpected callback' }).to be(false)
      expect(memory.get('microsoft_teams:accepted')).to eq('accepted')
    end

    it 'preserves a native store failure without running the callback' do
      subject.cache_cas(':accepted') { 'accepted' }
      error = IOError.new('store interrupted')
      allow(memory.instance_variable_get(:@store)).to receive(:cas).and_raise(error)

      expect { subject.cache_cas(':accepted') { raise 'unexpected callback' } }.to(raise_error { |raised| expect(raised).to equal(error) })
      expect(subject.cache_get(':accepted')).to eq('accepted')
    end

    it 'withholds an interrupted batch without hiding a surviving false value' do
      subject.cache_set(':present', false)
      keys = %w[:present :missing]
      expect(subject.cache_read_entries(keys: keys)).to eq(':present' => false, ':missing' => nil)
      allow(memory.instance_variable_get(:@store)).to receive(:mget).and_raise(IOError, 'interrupted read')

      expect(subject.cache_read_entries(keys: keys)).to be_nil
      expect(Legion::Cache::Local.checked_mget(keys: ['microsoft_teams:present'], task_id: 3)).to be_nil
      expect(Legion::Cache.connected?).to be(true)
      expect(subject.cache_get(':present')).to be(false)
    end

    %i[cache local_cache].each do |prefix|
      context "with #{prefix} helpers" do
        it 'stores and deletes namespaced entries' do
          subject.public_send(:"#{prefix}_set", ':key', 'value')
          drain_mutations
          expect(subject.public_send(:"#{prefix}_get", ':key')).to eq('value')

          subject.public_send(:"#{prefix}_delete", ':key')
          drain_mutations
          expect(subject.public_send(:"#{prefix}_get", ':key')).to be_nil
        end

        it 'expires explicit TTLs before the default TTL' do
          subject.public_send(:"#{prefix}_set", ':short', 'short', ttl: 10)
          subject.public_send(:"#{prefix}_set", ':default', 'default')
          drain_mutations
          allow(memory.instance_variable_get(:@store)).to receive(:monotonic_now).and_return(now + 11)

          expect(subject.public_send(:"#{prefix}_get", ':short')).to be_nil
          expect(subject.public_send(:"#{prefix}_get", ':default')).to eq('default')
        end

        it 'expires PHI at the policy cap without shortening ordinary entries' do
          subject.public_send(:"#{prefix}_set", ':phi', 'sensitive', ttl: 7200, phi: true)
          subject.public_send(:"#{prefix}_set", ':ordinary', 'ordinary', ttl: 7200)
          drain_mutations
          allow(memory.instance_variable_get(:@store)).to receive(:monotonic_now).and_return(now + 3601)

          expect(subject.public_send(:"#{prefix}_get", ':phi')).to be_nil
          expect(subject.public_send(:"#{prefix}_get", ':ordinary')).to eq('ordinary')
        end

        it 'stores the entire batch with its requested expiry' do
          values = { ':a' => 'first', ':b' => 'second' }
          subject.public_send(:"#{prefix}_mset", values, ttl: 10)
          drain_mutations
          expect(subject.public_send(:"#{prefix}_mget", *values.keys)).to eq(values)

          allow(memory.instance_variable_get(:@store)).to receive(:monotonic_now).and_return(now + 11)
          expect(subject.public_send(:"#{prefix}_mget", *values.keys)).to eq(':a' => nil, ':b' => nil)
        end
      end
    end

    it 'uses the extension TTL override for shared-cache entries' do
      obj = custom_ttl_class.new
      obj.cache_set(':key', 'value')
      drain_mutations
      allow(memory.instance_variable_get(:@store)).to receive(:monotonic_now).and_return(now + 599)
      expect(obj.cache_get(':key')).to eq('value')

      allow(memory.instance_variable_get(:@store)).to receive(:monotonic_now).and_return(now + 601)
      expect(obj.cache_get(':key')).to be_nil
    end
  end

  describe '#cache_get' do
    it 'delegates to Legion::Cache with namespaced key' do
      expect(Legion::Cache).to receive(:get).with('microsoft_teams:messages').and_return('data')
      expect(subject.cache_get(':messages')).to eq('data')
    end
  end

  describe '#cache_fetch' do
    it 'delegates to Legion::Cache with namespaced key and explicit TTL' do
      expect(Legion::Cache).to receive(:fetch).with('microsoft_teams:key', ttl: 120)
      subject.cache_fetch(':key', ttl: 120)
    end

    it 'uses cache_default_ttl when ttl is not provided' do
      expect(Legion::Cache).to receive(:fetch).with('microsoft_teams:key', ttl: 3600)
      subject.cache_fetch(':key')
    end
  end

  describe '#cache_exist?' do
    it 'returns true when key has a value' do
      expect(Legion::Cache).to receive(:get).with('microsoft_teams:key').and_return('val')
      expect(subject.cache_exist?(':key')).to be true
    end

    it 'returns false when key is absent' do
      expect(Legion::Cache).to receive(:get).with('microsoft_teams:key').and_return(nil)
      expect(subject.cache_exist?(':key')).to be false
    end
  end

  describe '#local_cache_get' do
    it 'delegates to Legion::Cache::Local with namespaced key' do
      expect(Legion::Cache::Local).to receive(:get).with('microsoft_teams:hwm').and_return('ts')
      expect(subject.local_cache_get(':hwm')).to eq('ts')
    end
  end

  describe '#local_cache_fetch' do
    it 'uses local_cache_default_ttl when ttl is not provided' do
      expect(Legion::Cache::Local).to receive(:fetch).with('microsoft_teams:key', ttl: 21_600)
      subject.local_cache_fetch(':key')
    end

    it 'uses explicit TTL when provided' do
      expect(Legion::Cache::Local).to receive(:fetch).with('microsoft_teams:key', ttl: 300)
      subject.local_cache_fetch(':key', ttl: 300)
    end
  end

  describe '#local_cache_exist?' do
    it 'returns true when key has a value' do
      expect(Legion::Cache::Local).to receive(:get).with('microsoft_teams:key').and_return('val')
      expect(subject.local_cache_exist?(':key')).to be true
    end

    it 'returns false when key is absent' do
      expect(Legion::Cache::Local).to receive(:get).with('microsoft_teams:key').and_return(nil)
      expect(subject.local_cache_exist?(':key')).to be false
    end
  end

  describe '#cache_connected?' do
    it 'delegates to Legion::Cache.connected?' do
      allow(Legion::Cache).to receive(:connected?).and_return(true)
      expect(subject.cache_connected?).to be true
    end

    it 'returns false when not connected' do
      allow(Legion::Cache).to receive(:connected?).and_return(false)
      expect(subject.cache_connected?).to be false
    end
  end

  describe '#local_cache_connected?' do
    it 'delegates to Legion::Cache::Local.connected?' do
      allow(Legion::Cache::Local).to receive(:connected?).and_return(true)
      expect(subject.local_cache_connected?).to be true
    end
  end

  describe '#cache_pool_size' do
    it 'returns pool size when connected' do
      allow(Legion::Cache).to receive(:connected?).and_return(true)
      allow(Legion::Cache).to receive(:pool_size).and_return(10)
      expect(subject.cache_pool_size).to eq(10)
    end

    it 'returns 0 when not connected' do
      allow(Legion::Cache).to receive(:connected?).and_return(false)
      expect(subject.cache_pool_size).to eq(0)
    end
  end

  describe '#cache_pool_available' do
    it 'returns available connections when connected' do
      allow(Legion::Cache).to receive(:connected?).and_return(true)
      allow(Legion::Cache).to receive(:available).and_return(8)
      expect(subject.cache_pool_available).to eq(8)
    end

    it 'returns 0 when not connected' do
      allow(Legion::Cache).to receive(:connected?).and_return(false)
      expect(subject.cache_pool_available).to eq(0)
    end
  end

  describe '#local_cache_pool_size' do
    it 'returns pool size when connected' do
      allow(Legion::Cache::Local).to receive(:connected?).and_return(true)
      allow(Legion::Cache::Local).to receive(:pool_size).and_return(5)
      expect(subject.local_cache_pool_size).to eq(5)
    end

    it 'returns 0 when not connected' do
      allow(Legion::Cache::Local).to receive(:connected?).and_return(false)
      expect(subject.local_cache_pool_size).to eq(0)
    end
  end

  describe '#local_cache_pool_available' do
    it 'returns available connections when connected' do
      allow(Legion::Cache::Local).to receive(:connected?).and_return(true)
      allow(Legion::Cache::Local).to receive(:available).and_return(4)
      expect(subject.local_cache_pool_available).to eq(4)
    end

    it 'returns 0 when not connected' do
      allow(Legion::Cache::Local).to receive(:connected?).and_return(false)
      expect(subject.local_cache_pool_available).to eq(0)
    end
  end

  # --- Issue #3: cache_mget / cache_mset ---

  describe '#cache_read_entries' do
    it 'preserves misses while using only the extension namespace' do
      allow(Legion::Cache).to receive(:read_entries).with(keys: %w[microsoft_teams:a microsoft_teams:b])
                                                    .and_return({ 'microsoft_teams:a' => false, 'microsoft_teams:b' => nil }, nil)
      expect(subject.cache_read_entries(keys: %w[:a :b], task_id: 1)).to eq(':a' => false, ':b' => nil)
      expect(subject.cache_read_entries(keys: %w[:a :b])).to be_nil
    end
  end

  describe '#cache_mget' do
    context 'with Redis backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(true) }

      it 'delegates to Legion::Cache.mget with namespaced keys and un-namespaces the result' do
        allow(Legion::Cache).to receive(:mget).with('microsoft_teams:a', 'microsoft_teams:b')
                                              .and_return({ 'microsoft_teams:a' => 'v1', 'microsoft_teams:b' => 'v2' })
        expect(subject.cache_mget(':a', ':b')).to eq({ ':a' => 'v1', ':b' => 'v2' })
      end

      it 'returns empty hash for empty key list' do
        expect(subject.cache_mget).to eq({})
      end

      it 'returns empty hash on error' do
        allow(Legion::Cache).to receive(:mget).and_raise(StandardError, 'fail')
        expect(subject.cache_mget(':x')).to eq({})
      end
    end

    context 'with Memcached backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(false) }

      it 'falls back to sequential gets and un-namespaces keys' do
        allow(Legion::Cache).to receive(:get).with('microsoft_teams:a').and_return('v1')
        allow(Legion::Cache).to receive(:get).with('microsoft_teams:b').and_return('v2')
        expect(subject.cache_mget(':a', ':b')).to eq({ ':a' => 'v1', ':b' => 'v2' })
      end

      it 'accepts an array argument' do
        allow(Legion::Cache).to receive(:get).with('microsoft_teams:x').and_return('vx')
        expect(subject.cache_mget([':x'])).to eq({ ':x' => 'vx' })
      end
    end
  end

  describe '#cache_mset' do
    context 'with Redis backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(true) }

      it 'returns true for empty hash without calling set' do
        expect(Legion::Cache).not_to receive(:set)
        expect(subject.cache_mset({})).to be true
      end

      it 'returns false on error' do
        allow(Legion::Cache).to receive(:set).and_raise(StandardError, 'fail')
        expect(subject.cache_mset({ ':x' => 'v' })).to be false
      end
    end
  end

  describe '#local_cache_mget' do
    context 'with Redis local backend' do
      before do
        allow(subject).to receive(:local_cache_redis?).and_return(true)
        allow(Legion::Cache::Local).to receive(:get).with('microsoft_teams:a').and_return('lv1')
      end

      it 'uses sequential local gets and un-namespaces keys' do
        expect(subject.local_cache_mget(':a')).to eq({ ':a' => 'lv1' })
      end
    end

    context 'with Memcached local backend' do
      before { allow(subject).to receive(:local_cache_redis?).and_return(false) }

      it 'falls back to sequential local gets' do
        allow(Legion::Cache::Local).to receive(:get).with('microsoft_teams:a').and_return('lv1')
        expect(subject.local_cache_mget(':a')).to eq({ ':a' => 'lv1' })
      end
    end

    it 'returns empty hash for empty key list' do
      expect(subject.local_cache_mget).to eq({})
    end
  end

  describe '#local_cache_mset' do
    it 'returns true for empty hash' do
      expect(subject.local_cache_mset({})).to be true
    end
  end

  # --- Issue #4: RedisHash helper methods ---

  describe 'emulated hash mutations' do
    before do
      @mode = ENV.fetch('LEGION_MODE', nil)
      ENV['LEGION_MODE'] = 'lite'
      Legion::Cache.shutdown
      Legion::Cache.setup
      allow(subject).to receive(:cache_redis?).and_return(false)
    end

    after do
      Legion::Cache.shutdown
      @mode ? ENV['LEGION_MODE'] = @mode : ENV.delete('LEGION_MODE')
      Legion::Cache::Memory.reset!
    end

    it 'retains fields added concurrently from the same initial snapshot' do
      barrier = Concurrent::CyclicBarrier.new(2)
      main_thread = Thread.current
      allow(Legion::Cache).to receive(:get).and_wrap_original do |method, *args|
        value = method.call(*args)
        barrier.wait(2) unless Thread.current == main_thread
        value
      end

      workers = %w[first second].map do |field|
        Thread.new { subject.cache_hset(':atomic', field => field) }
      end

      expect(workers.map(&:value)).to eq([true, true])
      expect(subject.cache_hgetall(':atomic')).to eq('first' => 'first', 'second' => 'second')
    end

    it 'merges and removes fields without dropping unrelated fields' do
      subject.cache_hset(':hash', 'keep' => 'one', 'remove' => 'two')
      subject.cache_hset(':hash', 'added' => 'three')

      expect(subject.cache_hdel(':hash', 'remove', 'remove')).to eq(1)
      expect(subject.cache_hgetall(':hash')).to eq('keep' => 'one', 'added' => 'three')
    end

    it 'returns zero when removing fields from an absent hash' do
      expect(subject.cache_hdel(':absent', 'field')).to eq(0)
    end
  end

  describe '#cache_hset' do
    context 'with Redis backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(true) }

      it 'delegates to RedisHash.hset with namespaced key' do
        expect(Legion::Cache::RedisHash).to receive(:hset).with('microsoft_teams:h', { 'f' => 'v' }).and_return(true)
        expect(subject.cache_hset(':h', { 'f' => 'v' })).to be true
      end

      it 'returns false on error' do
        allow(Legion::Cache::RedisHash).to receive(:hset).and_raise(StandardError, 'fail')
        expect(subject.cache_hset(':h', {})).to be false
      end
    end
  end

  describe '#cache_hgetall' do
    context 'with Redis backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(true) }

      it 'delegates to RedisHash.hgetall with namespaced key' do
        expect(Legion::Cache::RedisHash).to receive(:hgetall).with('microsoft_teams:h').and_return({ 'f' => 'v' })
        expect(subject.cache_hgetall(':h')).to eq({ 'f' => 'v' })
      end

      it 'returns nil on error' do
        allow(Legion::Cache::RedisHash).to receive(:hgetall).and_raise(StandardError, 'fail')
        expect(subject.cache_hgetall(':h')).to be_nil
      end
    end

    context 'with Memcached backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(false) }

      it 'deserializes JSON from cache and returns string-key hash' do
        allow(Legion::Cache).to receive(:get).with('microsoft_teams:h').and_return('{"f":"v"}')
        result = subject.cache_hgetall(':h')
        expect(result).to eq({ 'f' => 'v' })
      end

      it 'returns nil when key is absent' do
        allow(Legion::Cache).to receive(:get).with('microsoft_teams:h').and_return(nil)
        expect(subject.cache_hgetall(':h')).to be_nil
      end
    end
  end

  describe '#cache_hdel' do
    context 'with Redis backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(true) }

      it 'delegates to RedisHash.hdel with namespaced key' do
        expect(Legion::Cache::RedisHash).to receive(:hdel).with('microsoft_teams:h', 'f1').and_return(1)
        expect(subject.cache_hdel(':h', 'f1')).to eq(1)
      end

      it 'returns 0 on error' do
        allow(Legion::Cache::RedisHash).to receive(:hdel).and_raise(StandardError, 'fail')
        expect(subject.cache_hdel(':h', 'f')).to eq(0)
      end
    end
  end

  describe '#cache_zadd' do
    context 'with Redis backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(true) }

      it 'delegates to RedisHash.zadd with namespaced key' do
        expect(Legion::Cache::RedisHash).to receive(:zadd).with('microsoft_teams:z', 1.5, 'member').and_return(true)
        expect(subject.cache_zadd(':z', 1.5, 'member')).to be true
      end
    end

    context 'with Memcached backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(false) }

      it 'raises NotImplementedError' do
        expect { subject.cache_zadd(':z', 1.0, 'm') }.to raise_error(NotImplementedError, /cache_zadd/)
      end
    end
  end

  describe '#cache_zrangebyscore' do
    context 'with Redis backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(true) }

      it 'delegates to RedisHash.zrangebyscore with namespaced key' do
        expect(Legion::Cache::RedisHash).to receive(:zrangebyscore)
          .with('microsoft_teams:z', 0, 100, limit: nil)
          .and_return(%w[a b])
        expect(subject.cache_zrangebyscore(':z', 0, 100)).to eq(%w[a b])
      end

      it 'passes limit option' do
        expect(Legion::Cache::RedisHash).to receive(:zrangebyscore)
          .with('microsoft_teams:z', 0, 100, limit: [0, 5])
          .and_return(['a'])
        expect(subject.cache_zrangebyscore(':z', 0, 100, limit: [0, 5])).to eq(['a'])
      end
    end

    context 'with Memcached backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(false) }

      it 'raises NotImplementedError' do
        expect { subject.cache_zrangebyscore(':z', 0, 100) }.to raise_error(NotImplementedError, /cache_zrangebyscore/)
      end
    end
  end

  describe '#cache_zrem' do
    context 'with Redis backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(true) }

      it 'delegates to RedisHash.zrem with namespaced key' do
        expect(Legion::Cache::RedisHash).to receive(:zrem).with('microsoft_teams:z', 'm').and_return(true)
        expect(subject.cache_zrem(':z', 'm')).to be true
      end
    end

    context 'with Memcached backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(false) }

      it 'raises NotImplementedError' do
        expect { subject.cache_zrem(':z', 'm') }.to raise_error(NotImplementedError, /cache_zrem/)
      end
    end
  end

  describe '#cache_expire' do
    context 'with Redis backend' do
      before { allow(subject).to receive(:cache_redis?).and_return(true) }

      it 'delegates to RedisHash.expire with namespaced key' do
        expect(Legion::Cache::RedisHash).to receive(:expire).with('microsoft_teams:k', 300).and_return(true)
        expect(subject.cache_expire(':k', 300)).to be true
      end

      it 'returns false on error' do
        allow(Legion::Cache::RedisHash).to receive(:expire).and_raise(StandardError, 'fail')
        expect(subject.cache_expire(':k', 60)).to be false
      end
    end

    context 'with Memcached backend (no-op)' do
      before { allow(subject).to receive(:cache_redis?).and_return(false) }

      it 'returns false without calling RedisHash' do
        expect(Legion::Cache::RedisHash).not_to receive(:expire)
        expect(subject.cache_expire(':k', 300)).to be false
      end
    end
  end
end
