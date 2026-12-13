# frozen_string_literal: true

require "socket"
require "zlib"
require "json"
require "a_b_smartly"
require "context_config"
require "default_http_client"
require "default_http_client_config"

# Whether a compatible brotli gem is installed, found independently of the SDK,
# so a broken SDK check fails these specs instead of skipping them.
BROTLI_GEM_INSTALLED = begin
  require "brotli"
  Gem::Version.new(Brotli::VERSION) >= Gem::Version.new("0.9.1")
rescue LoadError
  false
end

# The context fetch's content negotiation (cross-sdk-tests contextFetchBrotli,
# scenarios 270-274) over a real socket: the server answers br, else gzip, only
# when the request advertised it with q > 0, like the harness's context server
# (context-server/negotiation.py).
class EncodingTestServer
  attr_reader :requests, :sent, :served
  attr_accessor :body, :encoding

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @requests = []
    @sent = []
    @served = []
    @body = '{"experiments":[]}'
    @thread = Thread.new { loop { handle(@server.accept) } rescue IOError }
  end

  def base_url
    "http://127.0.0.1:#{@server.addr[1]}"
  end

  def handle(client)
    headers = {}
    client.gets
    while (line = client.gets) && line != "\r\n"
      key, value = line.split(":", 2)
      headers[key.strip.downcase] = value.strip
    end
    @requests << headers
    coding = encoding || negotiate(headers["accept-encoding"])
    coding = nil if coding == :none
    @served << (coding || "identity")
    payload = encode(body.b, coding)
    @sent << payload
    client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n")
    client.write("Content-Encoding: #{coding}\r\n") unless coding.nil?
    client.write("Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n")
    client.write(payload)
  ensure
    client.close
  end

  def negotiate(accept)
    offered = accept.to_s.split(",").to_h do |part|
      coding, *params = part.split(";").map(&:strip)
      q = params.find { |param| param.start_with?("q=") }
      [coding.downcase, q ? q.delete_prefix("q=").to_f : 1.0]
    end
    %w[br gzip].find { |coding| offered.fetch(coding, 0).positive? } || :none
  end

  def encode(data, coding)
    case coding
    when "br" then Brotli.deflate(data)
    when "gzip" then Zlib.gzip(data)
    when "gzip, br" then Brotli.deflate(Zlib.gzip(data))
    else data
    end
  end

  def stop
    @server.close
    @thread.join
  end
end

RSpec.describe "DefaultHttpClient context fetch encoding" do
  let(:server) { EncodingTestServer.new }
  let(:client) { DefaultHttpClient.create(DefaultHttpClientConfig.create) }
  let(:payload) { '{"experiments":[{"name":"café"}]}' }

  before { server.body = payload }

  after do
    client.close
    server.stop
  end

  def fetch(headers = {})
    client.get("#{server.base_url}/context", { application: "website" }, headers)
  end

  it "uses the brotli gem exactly when a compatible one is installed" do
    expect(Absmartly::ContentEncoding.brotli?).to be(BROTLI_GEM_INSTALLED)
  end

  context "with the brotli gem" do
    before do
      skip "the brotli gem (>= 0.9.1, Ruby 3.1+) is not installed" unless BROTLI_GEM_INSTALLED
    end

    it "is served br by a server that negotiates q-values" do
      fetch
      expect(server.negotiate(server.requests.last["accept-encoding"])).to eq("br")
      expect(server.negotiate("br;q=0,gzip")).to eq("gzip")
    end

    it "advertises br, gzip and identity on the GET" do
      fetch
      accept = server.requests.last["accept-encoding"]
      expect(accept.split(",").map { |c| c.split(";").first }).to eq(%w[br gzip deflate identity])
    end

    it "decodes a br body to the served text" do
      response = fetch
      expect(server.served).to eq(["br"])
      expect(response.body).to eq(payload)
      expect(response.body.encoding).to eq(Encoding::UTF_8)
      expect(response.headers["Content-Encoding"]).to eq("br")
      expect(response.headers["Content-Length"]).to eq(Brotli.deflate(payload).bytesize.to_s)
    end

    it "advertises br and decodes with nil query and headers" do
      response = client.get("#{server.base_url}/context", nil, nil)
      expect(server.served).to eq(["br"])
      expect(response.body).to eq(payload)
    end

    it "decodes gzip, explicit identity and unencoded bodies too" do
      ["gzip", "identity", :none].each do |coding|
        server.encoding = coding
        expect(fetch.body).to eq(payload)
      end
    end


    it "raises the decoder's error on a corrupt br body" do
      allow(Brotli).to receive(:inflate).and_raise(Brotli::Error, "corrupt")
      expect { fetch }.to raise_error(Brotli::Error)
    end

    it "fails the context with the reason when the server stacks codings" do
      server.encoding = "gzip, br"
      sdk = ABSmartly.new(server.base_url, api_key: "k", application: "website", environment: "dev")
      config = ContextConfig.create
      config.set_unit("user_id", "123")
      context = sdk.create_context(config)
      context.wait_until_ready
      expect(context.failed?).to be(true)
      expect(context.ready_error).to be_a(Absmartly::ContentEncoding::UnsupportedEncodingError)
      expect(context.ready_error.message).to include('"gzip, br"')
      context.close
    end

    # As in 1.5.0: Net::HTTP leaves the body to a caller that set its own
    # Accept-Encoding, so the gzip bytes come back as received.
    it "sends a caller's own Accept-Encoding and returns the body undecoded" do
      server.encoding = "gzip"
      [{ "Accept-Encoding" => "gzip" }, { "accept-encoding" => "gzip" }, { "ACCEPT-ENCODING" => "gzip" },
       { accept_encoding: "gzip" }].each do |headers|
        response = fetch(headers)
        expect(server.requests.last["accept-encoding"]).to eq("gzip")
        expect(response.body.b).to eq(server.sent.last)
      end
    end

    it "advertises br again once a session-level Accept-Encoding is cleared" do
      client.session.headers["Accept-Encoding"] = "identity"
      client.session.headers.clear
      fetch
      expect(server.served).to eq(["br"])
    end

    it "leaves a replacement session's negotiation and decoding to it" do
      server.encoding = "gzip"
      %i[net_http net_http_persistent].each do |adapter|
        replacement = Faraday.new("") { |f| f.adapter adapter }
        client.session = replacement
        response = fetch
        expect(server.requests.last["accept-encoding"]).to eq("gzip;q=1.0,deflate;q=0.6,identity;q=0.3")
        expect(response.body).to eq(payload)
        replacement.close
      end
    end

    it "leaves a client built without its constructor on Net::HTTP's own negotiation" do
      server.encoding = "gzip"
      subclass = Class.new(DefaultHttpClient) do
        def initialize(config)
          @config = config
          @session = Faraday.new("") { |f| f.adapter :net_http }
        end
      end
      own = subclass.new(DefaultHttpClientConfig.create)
      response = own.get("#{server.base_url}/context", nil, {})
      expect(server.requests.last["accept-encoding"]).to eq("gzip;q=1.0,deflate;q=0.6,identity;q=0.3")
      expect(response.body).to eq(payload)
      own.close
    end

    it "negotiates br again when the original session is assigned back" do
      original = client.session
      client.session = Faraday.new("") { |f| f.adapter :net_http }
      client.session = original
      fetch
      expect(server.served).to eq(["br"])
    end

    it "lets a replaced session be garbage-collected" do
      # Built on its own thread, so no stack slot of this one refers to it.
      kept, original_id = Thread.new do
        owner = DefaultHttpClient.create(DefaultHttpClientConfig.create)
        id = owner.session.object_id
        owner.session = Faraday.new("") { |f| f.adapter :net_http }
        [owner, id]
      end.value
      3.times { GC.start(full_mark: true, immediate_sweep: true) }
      expect(ObjectSpace.each_object(Faraday::Connection).map(&:object_id)).not_to include(original_id)
      expect(kept.session).to be_a(Faraday::Connection)
    end

    it "sends a session-level Accept-Encoding and returns the body undecoded" do
      server.encoding = "gzip"
      client.session.headers["accept-encoding"] = "gzip"
      response = fetch
      expect(server.requests.last["accept-encoding"]).to eq("gzip")
      expect(response.body.b).to eq(server.sent.last)
    end

    it "creates and refreshes a context from br bodies through the public API" do
      server.body = JSON.generate(experiments: [{
        id: 1, name: "exp_br", unitType: "user_id", iteration: 1, seedHi: 0, seedLo: 0, split: [0, 1],
        variants: [{ name: "A", config: nil }, { name: "B", config: nil }], trafficSeedHi: 0, trafficSeedLo: 0,
        trafficSplit: [0, 1], fullOnVariant: 0, applications: [{ name: "website" }]
      }])
      sdk = ABSmartly.new(server.base_url, api_key: "k", application: "website", environment: "dev")
      config = ContextConfig.create
      config.set_unit("user_id", "123")
      context = sdk.create_context(config)
      context.wait_until_ready
      expect(context.failed?).to be(false)
      expect(context.treatment("exp_br")).to eq(1)

      server.body = JSON.generate(experiments: [])
      context.refresh
      expect(context.treatment("exp_br")).to eq(0)
      expect(server.served).to eq(%w[br br])
      context.close
    end
  end

  context "without the brotli gem" do
    before { allow(Absmartly::ContentEncoding).to receive(:brotli?).and_return(false) }

    it "tracks no session ownership, holding what 1.5.0 held" do
      expect(client.instance_variables).to contain_exactly(:@config, :@session)
    end

    it "sends Net::HTTP's own Accept-Encoding and still decodes gzip" do
      response = fetch
      expect(server.requests.last["accept-encoding"]).to eq("gzip;q=1.0,deflate;q=0.6,identity;q=0.3")
      expect(response.body).to eq(payload)
    end
  end
end

RSpec.describe Absmartly::ContentEncoding do
  def response(body, headers)
    Faraday::Response.new(Faraday::Env.from(status: 200, body: body, response_headers: Faraday::Utils::Headers.new(headers)))
  end

  it "leaves a body without Content-Encoding as received" do
    res = response("{}", "Content-Type" => "application/json")
    expect(described_class.decode(res).body).to eq("{}")
  end

  it "leaves a partial body as received" do
    res = response("zz", "Content-Encoding" => "gzip", "Content-Range" => "bytes 0-1/9")
    expect(described_class.decode(res).body).to eq("zz")
  end

  it "matches codings case-insensitively and reads x-gzip as gzip" do
    %w[GZIP x-gzip].each do |coding|
      expect(described_class.decode(response(Zlib.gzip("{}"), "Content-Encoding" => coding)).body).to eq("{}")
    end
  end

  it "ignores bytes after the end of a gzip stream, as Net::HTTP does" do
    res = response(Zlib.gzip("{}") + "JUNK", "Content-Encoding" => "gzip")
    expect(described_class.decode(res).body).to eq("{}")
  end

  it "keeps the status as the message of an error body that inflates to nothing" do
    data = Zlib.gzip((1..400).map { |i| %({"n":#{i}}) }.join(","))
    res = described_class.decode(error_response(data[0, data.bytesize - 3], "gzip"))
    expect(res.body).to eq("HTTP 503")
  end

  it "writes the status message in its own encoding whatever the response charset" do
    data = Zlib.gzip((1..400).map { |i| %({"n":#{i}}) }.join(","))
    res = error_response(data[0, data.bytesize - 3].force_encoding(Encoding::UTF_16LE), "gzip")
    body = described_class.decode(res).body
    expect(body).to eq("HTTP 503")
    expect("ready_error: #{body}").to eq("ready_error: HTTP 503")
  end

  it "keeps an empty error body empty" do
    expect(described_class.decode(error_response("", "gzip")).body).to eq("")
  end

  it "rejects a truncated gzip stream with an empty body" do
    data = Zlib.gzip((1..400).map { |i| %({"n":#{i}}) }.join(","))
    res = response(data[0, data.bytesize - 3], "Content-Encoding" => "gzip")
    expect(described_class.decode(res).body).to eq("")
  end

  it "rejects a list of codings or an unknown coding with a clear error" do
    ["gzip, br", "gzip, identity", "gzip, ", "zstd"].each do |codings|
      expect { described_class.decode(response(Zlib.gzip("{}"), "Content-Encoding" => codings)) }
        .to raise_error(described_class::UnsupportedEncodingError, /Unsupported Content-Encoding "#{codings.strip}"/)
    end
  end

  it "returns an identity or none body as received" do
    %w[identity none].each do |coding|
      expect(described_class.decode(response("{}", "Content-Encoding" => coding)).body).to eq("{}")
    end
  end

  def error_response(body, coding)
    Faraday::Response.new(Faraday::Env.from(status: 503, body: body,
                                            response_headers: Faraday::Utils::Headers.new("Content-Encoding" => coding)))
  end

  it "decodes an error response's gzip body so its text reaches the caller" do
    expect(described_class.decode(error_response(Zlib.gzip("unavailable"), "gzip")).body).to eq("unavailable")
  end

  # As Net::HTTP, which decodes gzip on every status, raises it in 1.5.0.
  it "raises on an error response with a corrupt gzip body" do
    expect { described_class.decode(error_response("unavailable", "gzip")) }.to raise_error(Zlib::Error)
  end

  context "with the brotli gem" do
    before { skip "the brotli gem (>= 0.9.1, Ruby 3.1+) is not installed" unless BROTLI_GEM_INSTALLED }

    it "decodes an error response's br body so its text reaches the caller" do
      expect(described_class.decode(error_response(Brotli.deflate("unavailable"), "br")).body).to eq("unavailable")
    end

    it "returns a br-labelled error page that is not Brotli as received" do
      expect(described_class.decode(error_response("unavailable", "br")).body).to eq("unavailable")
    end

    it "still raises on a successful response with a corrupt br body" do
      res = Faraday::Response.new(Faraday::Env.from(status: 200, body: "not brotli",
                                                    response_headers: Faraday::Utils::Headers.new("Content-Encoding" => "br")))
      expect { described_class.decode(res) }.to raise_error(Brotli::Error)
    end
  end

  it "leaves an error response with an unsupported coding to the caller" do
    res = Faraday::Response.new(Faraday::Env.from(status: 502, body: "bad gateway",
                                                  response_headers: Faraday::Utils::Headers.new("Content-Encoding" => "zstd")))
    expect(described_class.decode(res).body).to eq("bad gateway")
  end

  it "decodes an empty br body to an empty body" do
    expect(described_class.decode(response("", "Content-Encoding" => "br")).body).to eq("")
  end

  it "decodes a deflate (zlib) body as Net::HTTP does" do
    res = response(Zlib::Deflate.deflate("{}"), "Content-Encoding" => "deflate")
    expect(described_class.decode(res).body).to eq("{}")
  end

  it "decodes an empty encoded body to an empty body" do
    expect(described_class.decode(response("", "Content-Encoding" => "gzip")).body).to eq("")
  end

  it "reports brotli unavailable when the gem is older than the CVE-2026-111497 fix" do
    stub_const("Brotli::VERSION", "0.8.0")
    allow(described_class).to receive(:require).with("brotli").and_return(true)
    expect(described_class.load_brotli).to be(false)
    stub_const("Brotli::VERSION", "0.9.1")
    expect(described_class.load_brotli).to be(true)
  end

  it "reports brotli unavailable when the gem is not installed or fails to load" do
    allow(described_class).to receive(:require).with("brotli").and_raise(LoadError)
    expect(described_class.load_brotli).to be(false)
    allow(described_class).to receive(:require).with("brotli").and_raise(RuntimeError)
    expect(described_class.load_brotli).to be(false)
  end
end
