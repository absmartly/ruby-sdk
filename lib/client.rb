# frozen_string_literal: true

require_relative "absmartly/version"
require_relative "default_http_client"
require_relative "default_context_data_deserializer"
require_relative "default_context_event_serializer"
require_relative "context_data_result"
require_relative "publish_error"

class Client
  attr_accessor :url, :query, :headers, :http_client, :executor, :deserializer, :serializer
  attr_reader :data_future, :promise, :exception, :application, :environment
  # The X-Application-Version value sent (see application_version_header).
  attr_reader :application_version

  # The collector reads X-Application-Version as a 64-bit integer and rejects
  # any other value, so only a whole number of 1 to 18 digits is sent as is
  # (an Integer, an integral Float as JavaScript's number text, or a String
  # with surrounding spaces trimmed); anything else (nil, "2.4.1", -1, 1.5) is
  # sent as "0", as the Java and JavaScript SDKs do.
  APPLICATION_VERSION = /\A[0-9]{1,18}\z/.freeze
  private_constant :APPLICATION_VERSION

  def self.application_version_header(version)
    text =
      case version
      when Integer then version.to_s
      # JavaScript's String(number): the shortest round-trip digits, so 2**56
      # is "72057594037927940" as the JavaScript SDK sends it.
      when Float then version.to_s.to_r.to_i.to_s if version.finite? && version == version.floor
      # Only ASCII-compatible, valid text can hold the digits; anything else
      # (UTF-16, invalid bytes) falls back to "0" rather than raising.
      when String then version.strip if version.encoding.ascii_compatible? && version.valid_encoding?
      end
    !text.nil? && APPLICATION_VERSION.match?(text) ? text : "0"
  end

  def self.create(config, http_client = nil)
    Client.new(config, http_client || DefaultHttpClient.create(config.http_client_config))
  end

  def initialize(config, http_client = nil)
    endpoint = config.endpoint
    raise ArgumentError.new("Missing Endpoint configuration") if endpoint.nil? || endpoint.empty?

    api_key = config.api_key
    raise ArgumentError.new("Missing APIKey configuration") if api_key.nil? || api_key.empty?

    application = config.application
    raise ArgumentError.new("Missing Application configuration") if application.nil? || application.empty?

    environment = config.environment
    raise ArgumentError.new("Missing Environment configuration") if environment.nil? || environment.empty?

    @url = "#{endpoint}/context"
    @http_client = http_client
    @application = application
    @environment = environment
    # A config written before application_version existed may not define it.
    @application_version = Client.application_version_header(
      config.respond_to?(:application_version) ? config.application_version : nil
    )
    @deserializer = config.context_data_deserializer
    @serializer = config.context_event_serializer
    @executor = config.executor

    @deserializer = DefaultContextDataDeserializer.new if @deserializer.nil?
    @serializer = DefaultContextEventSerializer.new if @serializer.nil?

    @headers = {
      "Content-Type": "application/json",
      "X-API-Key": api_key,
      "X-Application": application,
      "X-Environment": environment,
      "X-Application-Version": @application_version,
      "X-Agent": "absmartly-ruby-sdk/#{Absmartly::VERSION}"
    }

    @query = {
      "application": application,
      "environment": environment
    }
  end

  # Returns a ContextDataResult for this fetch. The data_future, exception
  # and promise readers on the client still mirror the latest fetch.
  def context_data
    result = fetch_context_data
    @promise = result.promise
    @exception = result.exception
    @data_future = result.data_future
    result
  end

  class PublishTooLarge < Absmartly::PublishError
    attr_reader :local

    def initialize(message, local = false)
      @local = local
      super(message)
    end
  end

  def publish(event)
    content = @serializer.serialize(event)
    if @serializer.instance_of?(DefaultContextEventSerializer) && content
      count = Array(event.exposures).size + Array(event.goals).size
      limit = count == 1 ? DefaultContextEventSerializer::MAX_BYTES : DefaultContextEventSerializer::TARGET_BYTES
      return PublishTooLarge.new("Publish event exceeds the collector size limit", true) if content.bytesize > limit
    end
    response = @http_client.put(@url, nil, @headers, content)

    unless response.success?
      # A routine collector rejection must stay catchable with a normal
      # `rescue StandardError` when close/finalize raises it, so use a
      # StandardError subclass rather than Ruby's base Exception.
      return PublishTooLarge.new(response.body) if response.respond_to?(:status) && response.status == 413

      return Absmartly::PublishError.new(response.body)
    end

    response
  end

  def close
    @http_client.close
  end

  def success?
    @promise&.success? || false
  end

  def inspect
    "#<Client url=#{@url.inspect}>"
  end

  private
    def fetch_context_data
      begin
        promise = @http_client.get(@url, @query, @headers)
      rescue StandardError => e
        return Absmartly::ContextDataResult.failure(e)
      end

      unless promise.success?
        return Absmartly::ContextDataResult.failure(Exception.new(promise.body), promise)
      end

      content = (promise.body || {}).to_s
      data = @deserializer.deserialize(content, 0, content.size)
      return Absmartly::ContextDataResult.failure(StandardError.new("Failed to deserialize context data"), promise) if data.nil?

      Absmartly::ContextDataResult.new(data, nil, promise)
    end
end
