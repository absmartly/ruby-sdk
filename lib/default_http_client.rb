# frozen_string_literal: true

require "faraday"
require "faraday/net_http_persistent"
require "faraday/retry"
require "uri"
require_relative "http_client"
require_relative "absmartly/content_encoding"

class DefaultHttpClient < HttpClient
  RETRY_METHODS = %i[get put].freeze
  RETRY_IF = lambda do |env, exception|
    RETRY_METHODS.include?(env[:method]) &&
      (env[:method] == :get || !exception.is_a?(Faraday::ConnectionFailed))
  end

  attr_accessor :config, :session

  def self.create(config)
    DefaultHttpClient.new(config)
  end

  def initialize(config)
    @config = config
    @session = Faraday.new("") do |f|
      f.request :retry, **self.class.retry_options(config)
      f.options.timeout = config.connect_timeout
      f.options.open_timeout = config.connection_request_timeout
      f.adapter :net_http_persistent, pool_size: config.pool_size do |http|
        http.idle_timeout = config.pool_idle_timeout
      end
    end
    return unless Absmartly::ContentEncoding.brotli?

    # Weak, so a session replaced by the caller can still be collected.
    @own_sessions = ObjectSpace::WeakMap.new
    @own_sessions[@session] = true
  end

  # Timeouts are retried on GET and PUT, as in v1.3.0. Refused connections
  # (GET only) and status codes are opt-in: with the default backoff a refused
  # connection would otherwise block for ~15 s, and a retried publish may
  # duplicate events.
  def self.retry_options(config)
    exceptions = Faraday::Retry::Middleware::DEFAULT_EXCEPTIONS
    exceptions += [Faraday::ConnectionFailed] if config.retry_connection_failures
    {
      max: config.max_retries,
      interval: config.retry_interval,
      interval_randomness: 0.5,
      backoff_factor: 2,
      exceptions: exceptions,
      retry_statuses: Array(config.retry_statuses),
      methods: [],
      retry_if: RETRY_IF
    }
  end

  # def context_data
  # end

  # Advertises br, and decodes the body itself, only when the optional
  # `brotli` gem is available, the session is the one this client created (a
  # replacement session owns its own decoding) and neither the request nor
  # the session sets an Accept-Encoding; otherwise Net::HTTP negotiates gzip
  # and deflate.
  def get(url, query, headers)
    # A client built without this constructor (a subclass that skips super)
    # has no ownership map: its session is treated as the caller's, as in 1.5.0.
    unless Absmartly::ContentEncoding.brotli? && @own_sessions&.key?(@session)
      return @session.get(url, query, headers)
    end

    advertised = false
    response = @session.get(url, query, headers) do |request|
      unless request.headers.keys.any? { |key| key.casecmp?("Accept-Encoding") }
        request.headers["Accept-Encoding"] = Absmartly::ContentEncoding::ACCEPT_ENCODING
        advertised = true
      end
    end
    advertised ? Absmartly::ContentEncoding.decode(response) : response
  end

  def put(url, query, headers, body)
    @session.put(add_tracking(url, query), body, headers)
  end

  def post(url, query, headers, body)
    @session.post(add_tracking(url, query), body, headers)
  end

  def close
    @session.close
  end

  def self.default_response(status_code, status_message, content_type, content)
    env = Faraday::Env.from(status: status_code, body: content || status_message,
                      response_headers: { "Content-Type" => content_type })
    Faraday::Response.new(env)
  end

  private
    def add_tracking(url, params)
      parsed = URI.parse(url)
      query = parsed.query ? CGI.parse(parsed.query) : {}
      query = query.merge(params) if params && params.is_a?(Hash)
      parsed.query = URI.encode_www_form(query)
      str = parsed.to_s
      str[-1] == "?" ? str.chop : str
    end
end
