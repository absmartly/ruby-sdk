# frozen_string_literal: true

require "socket"
require "zlib"
require "json"
require "a_b_smartly"
require "context_config"
require "default_http_client"
require "default_http_client_config"

# The context fetch's content negotiation (cross-sdk-tests contextFetchBrotli,
# scenarios 270-274) over a real socket: the server answers br only when the
# request advertised it, like the harness's context server.
class EncodingTestServer
  attr_reader :requests
  attr_accessor :body, :encoding

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @requests = []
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
    payload = encode(body.b, coding)
    client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n")
    client.write("Content-Encoding: #{coding}\r\n") unless coding.nil?
    client.write("Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n")
    client.write(payload)
  ensure
    client.close
  end

  def negotiate(accept)
    offered = accept.to_s.split(",").map { |part| part.split(";").first.strip }
    %w[br gzip].find { |coding| offered.include?(coding) } || :none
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

  context "with the brotli gem" do
    before do
      skip "the brotli gem (>= 0.9.1, Ruby 3.1+) is not installed" unless Absmartly::ContentEncoding.brotli?
    end

    it "advertises br, gzip and identity on the GET" do
      fetch
      accept = server.requests.last["accept-encoding"]
      expect(accept.split(",").map { |c| c.split(";").first }).to eq(%w[br gzip deflate identity])
    end

    it "decodes a br body to the served text" do
      response = fetch
      expect(response.body).to eq(payload)
      expect(response.body.encoding).to eq(Encoding::UTF_8)
      expect(response.headers["Content-Encoding"]).to eq("br")
      expect(response.headers["Content-Length"]).to eq(Brotli.deflate(payload).bytesize.to_s)
    end

    it "advertises br and decodes with nil query and headers" do
      response = client.get("#{server.base_url}/context", nil, nil)
      expect(server.requests.last["accept-encoding"]).to start_with("br;")
      expect(response.body).to eq(payload)
    end

    it "decodes gzip, explicit identity and unencoded bodies too" do
      ["gzip", "identity", :none].each do |coding|
        server.encoding = coding
        expect(fetch.body).to eq(payload)
      end
    end

    it "decodes stacked codings in the order they were applied" do
      server.encoding = "gzip, br"
      expect(fetch.body).to eq(payload)
    end

    it "raises the decoder's error on a corrupt br body" do
      allow(Brotli).to receive(:inflate).and_raise(Brotli::Error, "corrupt")
      expect { fetch }.to raise_error(Brotli::Error)
    end

    it "keeps a caller's own Accept-Encoding and Net::HTTP's decoding" do
      fetch("Accept-Encoding" => "gzip")
      expect(server.requests.last["accept-encoding"]).to eq("gzip")
      fetch(accept_encoding: "gzip")
      expect(server.requests.last["accept-encoding"]).to eq("gzip")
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
      expect(server.requests.map { |r| r["accept-encoding"].start_with?("br") }).to eq([true, true])
      context.close
    end
  end

  context "without the brotli gem" do
    before { allow(Absmartly::ContentEncoding).to receive(:brotli?).and_return(false) }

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

  it "leaves an unknown coding and a partial body as received" do
    expect(described_class.decode(response("zz", "Content-Encoding" => "zstd")).body).to eq("zz")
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

  it "gives an empty body for a truncated gzip stream, as Net::HTTP does" do
    data = Zlib.gzip((1..400).map { |i| %({"n":#{i}}) }.join(","))
    res = response(data[0, data.bytesize - 3], "Content-Encoding" => "gzip")
    expect(described_class.decode(res).body).to eq("")
  end

  it "leaves a list with an unknown coding entirely as received" do
    body = Zlib.gzip("{}")
    res = described_class.decode(response(body, "Content-Encoding" => "gzip, zstd"))
    expect(res.body).to eq(body)
    expect(res.headers["Content-Encoding"]).to eq("gzip, zstd")
  end

  it "decodes an empty br body to an empty body" do
    expect(described_class.decode(response("", "Content-Encoding" => "br")).body).to eq("")
  end

  it "skips identity in a list of codings" do
    expect(described_class.decode(response(Zlib.gzip("{}"), "Content-Encoding" => "gzip, identity")).body).to eq("{}")
  end

  it "ignores empty members of a list of codings" do
    expect(described_class.decode(response(Zlib.gzip("{}"), "Content-Encoding" => "gzip, ")).body).to eq("{}")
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
