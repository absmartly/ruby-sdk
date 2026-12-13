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
    # and ignores any bytes after the end of the stream. A truncated stream
    # gives an empty body, so the fetch fails to deserialize as in 1.5.0.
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

    def self.accept_encoding?(headers)
      # Faraday sends a symbol key such as :accept_encoding with dashes.
      !headers.nil? && headers.any? { |key, _| key.to_s.tr("_", "-").casecmp?("accept-encoding") }
    end

    # Decodes the body in place as Net::HTTP would have, br included. A
    # partial (Content-Range) body or an unknown coding is left as received,
    # as Net::HTTP leaves it; a corrupt body raises the decoder's error
    # (Zlib::Error, Brotli::Error).
    def self.decode(response)
      headers = response.headers
      codings = headers["Content-Encoding"].to_s.split(",").map { |c| c.strip.downcase }.reject(&:empty?)
      return response if codings.empty? || headers["Content-Range"]
      return response unless codings.all? { |c| DECODERS.key?(c) }

      body = response.body.to_s
      # The headers stay as received, as 1.5.0's responses kept them.
      decoded = codings.reverse.inject(body.b) { |data, coding| DECODERS[coding].call(data) }
      response.env.body = decoded.force_encoding(body.encoding)
      response
    end
  end
end
