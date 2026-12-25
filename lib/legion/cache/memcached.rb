# frozen_string_literal: true

require 'openssl'
require 'timeout'
require 'dalli'
require 'legion/logging/helper'
require 'legion/cache/pool'

module Legion
  module Cache
    module Memcached
      include Legion::Cache::Pool
      extend self
      extend Legion::Logging::Helper

      def client(server: nil, servers: nil, pool_size: nil, timeout: nil, # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity,Metrics/ParameterLists
                 username: nil, password: nil, logger: nil, **opts)
        return @client unless @client.nil?

        settings = @cache_settings || (defined?(Legion::Settings) ? Legion::Settings[:cache] : {})
        if server.nil? && servers.nil?
          server = settings[:server]
          servers = settings[:servers]
        end
        @component_logger = logger || log

        @pool_size = pool_size || settings[:pool_size] || 10
        @timeout = timeout || settings[:timeout] || 5
        health_timeout = Float(@timeout)
        raise ArgumentError, 'memcached timeout must be finite and positive' unless health_timeout.finite? && health_timeout.positive?

        resolved = Legion::Cache::Settings.resolve_servers(
          driver: 'memcached', server: server, servers: Array(servers)
        )

        Dalli.logger = log
        cache_opts = settings.merge(opts)
        cache_opts[:value_max_bytes] ||= 8 * 1024 * 1024
        cache_opts[:serializer] ||= Legion::JSON
        cache_opts[:username] = username unless username.nil?
        cache_opts[:password] = password unless password.nil?
        cache_opts[:socket_timeout] ||= health_timeout
        @memcached_settings = cache_opts

        tls_ctx = memcached_tls_context(port: resolved.first.split(':').last.to_i)
        cache_opts[:ssl_context] ||= tls_ctx if tls_ctx

        checkout_timeout = opts[:pool_checkout_timeout] || settings[:pool_checkout_timeout] || @timeout
        pool = ConnectionPool.new(size: @pool_size, timeout: checkout_timeout) do
          Dalli::Client.new(resolved, cache_opts)
        end

        Timeout.timeout(health_timeout) { pool.with(&:alive!) }
        @client = pool
        cache_mark_connected(true)
        log.info "Memcached connected to #{resolved.join(', ')}"
        @client
      rescue StandardError => e
        handle_exception(e, level: :error, handled: false, operation: :memcached_client,
                            server: server, servers: Array(servers))
        cache_mark_connected(false)
        cache_backend_failed(e)
        memcached_discard_pool(pool)
        @client = nil
        raise
      end

      def get(key)
        result = client.with { |conn| conn.get(key) }
        log.debug { "[cache] GET #{key} hit=#{!result.nil?}" }
        result
      rescue StandardError => e
        cache_backend_failed(e)
        handle_exception(e, level: :warn, handled: true, operation: :memcached_get, key: key)
        nil
      end

      def fetch(key, ttl: nil)
        result = get(key)
        return result unless result.nil? && block_given?

        result = yield
        begin
          set_nx(key, result, ttl: ttl)
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: :memcached_fetch, key: key, ttl: ttl)
        end
        result
      end

      def cas(key, ttl: nil)
        raise ArgumentError, 'a block is required' unless block_given?

        effective_ttl = ttl || default_ttl
        20.times do
          value, token = memcached_cas_request(key) { |conn| conn.get_cas(key) }
          updated = yield value
          committed = memcached_cas_request(key) do |conn|
            if token.nil?
              conn.add(key, updated, effective_ttl)
            else
              conn.set_cas(key, updated, token, effective_ttl)
            end
          end
          return updated if committed
        end
        raise 'Memcached CAS contention exceeded the retry limit'
      end

      def set_nx(key, value, ttl: nil)
        effective_ttl = ttl || default_ttl
        result = client.with { |conn| conn.add(key, value, effective_ttl) }
        log.debug { "[cache] SET_NX #{key} ttl=#{effective_ttl.inspect} result=#{result}" }
        !!result
      rescue StandardError => e
        cache_backend_failed(e)
        handle_exception(e, level: :error, handled: false, operation: :memcached_set_nx, key: key, ttl: effective_ttl)
        raise
      end

      def set(key, value, ttl: nil, **)
        set_sync(key, value, ttl: ttl, **)
      end

      def set_sync(key, value, ttl: nil, **)
        effective_ttl = ttl || default_ttl
        result = client.with { |conn| conn.set(key, value, effective_ttl) }
        log.debug { "[cache] SET #{key} ttl=#{effective_ttl} success=#{result} value_class=#{value.class}" }
        !!result
      rescue StandardError => e
        cache_backend_failed(e)
        handle_exception(e, level: :error, handled: false, operation: :memcached_set_sync, key: key, ttl: effective_ttl)
        raise
      end

      def delete(key, **)
        delete_sync(key)
      end

      def delete_sync(key)
        result = client.with { |conn| conn.delete(key) == true }
        log.debug { "[cache] DELETE #{key} success=#{result}" }
        result
      rescue StandardError => e
        cache_backend_failed(e)
        handle_exception(e, level: :error, handled: false, operation: :memcached_delete_sync, key: key)
        raise
      end

      def flush
        result = client.with { |conn| conn.flush.first }
        log.debug { '[cache] FLUSH completed' }
        result
      rescue StandardError => e
        cache_backend_failed(e)
        handle_exception(e, level: :warn, handled: true, operation: :memcached_flush)
        nil
      end

      def mget(*keys)
        keys = keys.flatten
        return {} if keys.empty?

        result = client.with { |conn| conn.get_multi(*keys) }
        log.debug { "[cache] MGET keys=#{keys.size} hits=#{result.size}" }
        result
      rescue StandardError => e
        cache_backend_failed(e)
        handle_exception(e, level: :warn, handled: true, operation: :memcached_mget, key_count: keys.size)
        {}
      end

      # Dalli get_multi can return partial hits after an interrupted read.
      # Use a single checkout and require a response for every requested key.
      def checked_mget(keys:, **)
        return {} if keys.empty?

        client.with { |conn| keys.to_h { |key| [key, conn.get(key)] } }
      rescue IOError, SystemCallError, Timeout::Error, SocketError, OpenSSL::SSL::SSLError, RuntimeError => e
        raise if e.is_a?(FrozenError)

        cache_backend_failed(e)
        handle_exception(e, level: :warn, handled: true, operation: :memcached_read_entries, key_count: keys.size)
        nil
      end

      def mset(hash, ttl: nil, **)
        mset_sync(hash, ttl: ttl)
      end

      def mset_sync(hash, ttl: nil, **)
        return true if hash.empty?

        effective_ttl = ttl || default_ttl
        # Dalli 3 has no set_multi; newer quiet batches do not acknowledge each write.
        result = client.with do |conn|
          success = true
          hash.each { |key, value| success = false unless conn.set(key, value, effective_ttl) }
          success
        end
        log.debug { "[cache] MSET keys=#{hash.size} success=#{result}" }
        result
      rescue StandardError => e
        cache_backend_failed(e)
        handle_exception(e, level: :error, handled: false, operation: :memcached_mset_sync, key_count: hash.size)
        raise
      end

      private

      def memcached_discard_pool(pool)
        pool&.shutdown(&:close)
      rescue StandardError => e
        handle_exception(e, level: :warn, handled: true, operation: :memcached_close_failed_pool)
      end

      def memcached_cas_request(key, &)
        client.with(&)
      rescue StandardError => e
        cache_backend_failed(e)
        handle_exception(e, level: :error, handled: false, operation: :memcached_cas, key: key)
        raise
      end

      def default_ttl
        return @memcached_settings[:default_ttl] || 3600 if @memcached_settings
        return @cache_settings[:default_ttl] || 3600 if @cache_settings

        return 3600 unless defined?(Legion::Settings)

        Legion::Settings.dig(:cache, :default_ttl) || 3600
      rescue StandardError => e
        handle_exception(e, level: :warn, handled: true, operation: :memcached_default_ttl)
        3600
      end

      def memcached_tls_context(port:)
        return nil unless defined?(Legion::Crypt::TLS)

        tls = Legion::Crypt::TLS.resolve(memcached_tls_settings, port: port)
        return nil unless tls[:enabled]

        ctx = OpenSSL::SSL::SSLContext.new
        ctx.verify_mode = tls[:verify] == :none ? OpenSSL::SSL::VERIFY_NONE : OpenSSL::SSL::VERIFY_PEER
        ctx.ca_file     = tls[:ca] if tls[:ca]
        ctx
      end

      def memcached_tls_settings
        return @memcached_settings[:tls] || {} if @memcached_settings
        return @cache_settings[:tls] || {} if @cache_settings

        return {} unless defined?(Legion::Settings)

        Legion::Settings[:cache][:tls] || {}
      rescue StandardError => e
        handle_exception(e, level: :warn, handled: true, operation: :memcached_tls_settings)
        {}
      end
    end
  end
end
