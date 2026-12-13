# frozen_string_literal: true

require "zlib"

module Absmartly
  # Content negotiation for DefaultHttpClient's GET (the context fetch).
  # Internal: nothing here is public API.
  #
  # Ruby has no built-in Brotli decoder, so br is advertised only when the
  # application bundles the optional `brotli` gem at 0.9.1 or later (the
  # first release with the CVE-2026-111497 decoder fix). Without it nothing
  # changes: Net::HTTP sends its own Accept-Encoding and decodes gzip and
  # deflate itself.
  module ContentEncoding
    # Net::HTTP's own list, with br added.
    ACCEPT_ENCODING = "br;q=1.0,gzip;q=1.0,deflate;q=0.6,identity;q=0.3"
    MINIMUM_BROTLI_VERSION = Gem::Version.new("0.9.1")

    # Net::HTTP inflates gzip and deflate with the same zlib/gzip auto-detect
    # and ignores any bytes after the end of the stream. A truncated stream is
    # rejected with an empty body, so the fetch fails to deserialize.
    INFLATE = lambda do |data|
      return data if data.empty?

      inflater = Zlib::Inflate.new(32 + Zlib::MAX_WBITS)
      begin
        out = inflater.inflate(data)
        inflater.finished? ? out : out.clear
      ensure
        inflater.close
      end
    end

    DECODERS = {
      "br" => ->(data) { data.empty? ? data : Brotli.inflate(data) },
      "gzip" => INFLATE,
      "x-gzip" => INFLATE,
      "deflate" => INFLATE,
      "identity" => ->(data) { data },
      "none" => ->(data) { data }
    }.freeze

    # Loaded with the SDK, as its other dependencies are, so no fetch (on a
    # background thread, too) runs a require.
    def self.load_brotli
      require "brotli"
      Gem::Version.new(Brotli::VERSION) >= MINIMUM_BROTLI_VERSION
    rescue LoadError, StandardError
      false
    end

    BROTLI = load_brotli
    private_constant :BROTLI

    def self.brotli?
      BROTLI
    end

    # Faraday sends a symbol key such as :accept_encoding with dashes.
    def self.accept_encoding?(*header_sets)
      header_sets.any? do |headers|
        !headers.nil? && headers.any? { |key, _| key.to_s.tr("_", "-").casecmp?("accept-encoding") }
      end
    end

    # Raised for a response in a coding the context fetch can't decode, so
    # the fetch fails with that reason instead of an undecoded body.
    class UnsupportedEncodingError < StandardError; end

    # Decodes the body in place, br included, and leaves the response headers
    # as received. Only one coding is supported, as in the Java and JavaScript
    # SDKs; a list of codings or an unknown one raises
    # UnsupportedEncodingError. A partial (Content-Range) body is left as
    # received, as Net::HTTP leaves it; a corrupt body raises the decoder's
    # error (Zlib::Error, Brotli::Error).
    def self.decode(response)
      headers = response.headers
      content_encoding = headers["Content-Encoding"].to_s.strip
      return response if content_encoding.empty? || headers["Content-Range"]

      coding = content_encoding.downcase
      decoder = DECODERS[coding]
      # An error response keeps its own status and body for the caller.
      return response if decoder.nil? && !response.success?
      if decoder.nil?
        raise UnsupportedEncodingError,
              "Unsupported Content-Encoding #{content_encoding.inspect}: expected one of br, gzip, deflate or identity"
      end

      body = response.body.to_s
      response.env.body = decoder.call(body.b).force_encoding(body.encoding)
      response
    rescue StandardError => e
      # A br-labelled error page that is not Brotli is returned as received,
      # as Net::HTTP (which does not decode br) returns it.
      raise unless coding == "br" && !response.success? && defined?(Brotli::Error) && e.is_a?(Brotli::Error)

      response
    end
  end
end
