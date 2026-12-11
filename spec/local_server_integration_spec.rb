# frozen_string_literal: true

require "a_b_smartly"
require "context_config"
require "socket"
require "json"
require "uri"

# Hermetic integration test: spins up a real local HTTP server on an ephemeral
# port (stdlib TCPServer, no WEBrick dependency), points the SDK's client
# endpoint at it, and drives the PUBLIC SDK API so the real Faraday HTTP client
# performs a GET /context (create_context -> wait_until_ready) and a
# PUT /context (track -> publish). Asserts the wire contract.
class LocalTestServer
  attr_reader :port, :requests
  attr_accessor :put_status, :context_body

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @requests = []
    @mutex = Mutex.new
    @put_status = 200
    @thread = Thread.new { serve }
  end

  def serve
    loop do
      client = @server.accept
      handle(client)
    rescue IOError, Errno::EBADF
      break
    end
  end

  def handle(client)
    request_line = client.gets
    return if request_line.nil?

    method, path, = request_line.split(" ")
    headers = {}
    while (line = client.gets) && line != "\r\n"
      key, value = line.split(":", 2)
      headers[key.strip.downcase] = value.strip if value
    end

    body = nil
    if (len = headers["content-length"]) && len.to_i.positive?
      body = client.read(len.to_i)
    end

    @mutex.synchronize do
      @requests << { method: method, path: path, headers: headers, body: body }
    end

    if method == "GET"
      status_line = "200 OK"
      response_body = @mutex.synchronize { @context_body } || '{"experiments":[]}'
    else
      status = @mutex.synchronize { @put_status }
      status_line = status == 200 ? "200 OK" : "#{status} Service Unavailable"
      response_body = status == 200 ? "{}" : "collector rejected"
    end
    client.write("HTTP/1.1 #{status_line}\r\n")
    client.write("Content-Type: application/json\r\n")
    client.write("Content-Length: #{response_body.bytesize}\r\n")
    client.write("Connection: close\r\n")
    client.write("\r\n")
    client.write(response_body)
  ensure
    client.close rescue nil
  end

  def base_url
    "http://127.0.0.1:#{port}"
  end

  def stop
    @server.close rescue nil
    @thread.kill
  end
end

RSpec.describe "Local server integration (real HTTP)" do
  let(:server) { LocalTestServer.new }

  after { server.stop }

  # A configured application version reaches the wire on both requests.
  it "sends a configured X-Application-Version on the real GET and PUT" do
    sdk = ABSmartly.new(server.base_url, api_key: "test-api-key", application: "website", environment: "dev",
                                         application_version: 42)
    context_config = ContextConfig.create
    context_config.set_unit("user_id", "123456789")
    context = sdk.create_context(context_config)
    context.wait_until_ready
    context.track("payment", { value: 99 })
    context.publish

    get_req = server.requests.find { |r| r[:method] == "GET" }
    put_req = server.requests.find { |r| r[:method] == "PUT" }
    expect([get_req, put_req].map { |r| r[:headers]["x-application-version"] }).to eq(%w[42 42])
  end

  # A switchback exposure whose cluster attribute changed after it was served goes in a PUT of
  # its own carrying the served value, while the goal's PUT carries the current one.
  it "sends a split switchback exposure with its served cluster over real HTTP" do
    anchor = (Time.now.to_i * 1000 / 3_600_000) * 3_600_000
    server.context_body = JSON.generate(experiments: [{
      id: 1, name: "exp_sb", unitType: "store_id", iteration: 1, seedHi: -5, seedLo: -7, split: [0.5, 0.5],
      variants: [{ name: "A", config: nil }, { name: "B", config: nil }], trafficSeedHi: 1, trafficSeedLo: 2,
      trafficSplit: [0.0, 1.0], fullOnVariant: 0, applications: [{ name: "website" }],
      randomizationType: "switchback", switchbackClusters: { store_id: "city" },
      switchbackStartAt: anchor, switchbackPeriodMs: 3_600_000
    }])
    sdk = ABSmartly.new(server.base_url, api_key: "test-api-key", application: "website", environment: "dev")
    context_config = ContextConfig.create
    context_config.set_unit("store_id", "s1")
    context = sdk.create_context(context_config)
    context.wait_until_ready
    # One fixed millisecond for the reads and writes below (the default HTTP client and publisher
    # are still real), so the later "city" wins the Collector's same-millisecond tie.
    fixed = anchor + 10
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_REALTIME, :millisecond).and_return(fixed)
    context.set_attribute("city", "Lisboa")
    context.treatment("exp_sb")
    context.set_attribute("city", "Faro")
    context.track("payment", { value: 99 })
    context.publish

    puts_ = server.requests.select { |r| r[:method] == "PUT" }.map { |r| JSON.parse(r[:body]) }
    expect(puts_.length).to eq(2)
    goal_body = puts_.find { |b| b["goals"] }
    exposure_body = puts_.find { |b| b["exposures"] }
    expect(goal_body["exposures"]).to be_nil
    expect(goal_body["goals"].first["achievedAt"]).to eq(fixed)
    expect(exposure_body["goals"]).to be_nil
    expect(exposure_body["exposures"].map { |e| e["name"] }).to eq(["exp_sb"])
    expect(exposure_body["exposures"].map { |e| e["exposedAt"] }).to eq([fixed])
    cities = ->(body) { body["attributes"].select { |a| a["name"] == "city" }.map { |a| a["value"] } }
    expect(cities.call(exposure_body)).to eq(["Lisboa"])
    expect(cities.call(goal_body)).to include("Faro")
  end

  # Every timestamp on a real PUT is the event's epoch-millisecond clock reading (1.4.0 sent the
  # context-creation time in seconds), and publishedAt is never before the latest queued event.
  it "sends epoch-millisecond timestamps on a real PUT" do
    server.context_body = JSON.generate(experiments: [{
      id: 2, name: "exp_unit", unitType: "user_id", iteration: 1, seedHi: -5, seedLo: -7, split: [0.5, 0.5],
      variants: [{ name: "A", config: nil }, { name: "B", config: nil }], trafficSeedHi: 1, trafficSeedLo: 2,
      trafficSplit: [0.0, 1.0], fullOnVariant: 0, applications: [{ name: "website" }]
    }])
    sdk = ABSmartly.new(server.base_url, api_key: "test-api-key", application: "website", environment: "dev")
    context_config = ContextConfig.create
    context_config.set_unit("user_id", "123456789")
    base = 1_767_225_600_000
    now = base
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_REALTIME, :millisecond) { now }
    context = sdk.create_context(context_config)
    context.wait_until_ready
    now = base + 123
    context.set_attribute("tier", "gold")
    now = base + 456
    context.treatment("exp_unit")
    now = base + 789
    context.track("payment", { value: 99 })
    # The clock steps back before the publish: publishedAt is clamped to the latest event.
    now = base + 50
    context.publish

    # A second publish with the clock moving forward: publishedAt is the clock's own reading.
    now = base + 900
    context.track("refund")
    now = base + 950
    context.publish

    bodies = server.requests.select { |r| r[:method] == "PUT" }.map { |r| JSON.parse(r[:body]) }
    expect(bodies.length).to eq(2)
    body = bodies.first
    expect(body["attributes"].map { |a| a["setAt"] }).to eq([base + 123])
    expect(body["exposures"].map { |e| e["exposedAt"] }).to eq([base + 456])
    expect(body["goals"].map { |g| g["achievedAt"] }).to eq([base + 789])
    expect(body["publishedAt"]).to eq(base + 789)
    expect(bodies.last["goals"].map { |g| g["achievedAt"] }).to eq([base + 900])
    expect(bodies.last["publishedAt"]).to eq(base + 950)
  end

  it "sends the UTF-16 UID's normalized hash on a real PUT" do
    utf8 = [0x63, 0x61, 0x66, 0xe9].pack("U*")
    sdk = ABSmartly.new(server.base_url, api_key: "test-api-key", application: "website", environment: "dev")
    context_config = ContextConfig.create
    context_config.set_unit("user_id", utf8.encode("UTF-16LE"))
    context = sdk.create_context(context_config)
    context.wait_until_ready
    context.track("payment", { value: 99 })
    context.publish

    body = JSON.parse(server.requests.find { |r| r[:method] == "PUT" }[:body])
    expect(body["units"]).to eq([{ "type" => "user_id", "uid" => "BxF_5KHr1USWXcGVcxg9og" }])
  end

  it "sends a Float UID's toFixed(0) hash on a real PUT" do
    sdk = ABSmartly.new(server.base_url, api_key: "test-api-key", application: "website", environment: "dev")
    context_config = ContextConfig.create
    context_config.set_unit("user_id", 125.75)
    context = sdk.create_context(context_config)
    context.wait_until_ready
    context.track("payment", { value: 99 })
    context.publish

    body = JSON.parse(server.requests.find { |r| r[:method] == "PUT" }[:body])
    expect(body["units"]).to eq([{ "type" => "user_id", "uid" => "BpBZt--EDwx0qBTskje27A" }])
  end

  it "performs a real GET /context and PUT /context against a local server" do
    sdk = ABSmartly.new(
      server.base_url,
      api_key: "test-api-key",
      application: "website",
      environment: "dev"
    )

    context_config = ContextConfig.create
    context_config.set_unit("user_id", "123456789")

    context = sdk.create_context(context_config)
    context.wait_until_ready

    get_req = server.requests.find { |r| r[:method] == "GET" }
    expect(get_req).not_to be_nil
    uri = URI.parse(get_req[:path])
    expect(uri.path).to eq("/context")
    query = URI.decode_www_form(uri.query || "").to_h
    expect(query["application"]).to eq("website")
    expect(query["environment"]).to eq("dev")

    context.track("payment", { value: 99 })
    context.publish

    put_req = server.requests.find { |r| r[:method] == "PUT" }
    expect(put_req).not_to be_nil
    expect(URI.parse(put_req[:path]).path).to eq("/context")

    h = put_req[:headers]
    expect(h["x-api-key"]).to eq("test-api-key")
    expect(h["x-application"]).to eq("website")
    expect(h["x-environment"]).to eq("dev")
    expect(h["x-application-version"]).to eq("0")
    expect(h["x-agent"]).not_to be_nil
    expect(h["x-agent"]).not_to be_empty
    expect(h["content-type"]).to include("application/json")

    body = JSON.parse(put_req[:body])
    expect(body).to have_key("hashed")
    expect(body["units"]).to be_an(Array)
    expect(body["units"]).not_to be_empty
    expect(body["units"].first).to have_key("type")
    expect(body["units"].first).to have_key("uid")
    expect(body).to have_key("publishedAt")
    expect(body["publishedAt"]).to be_a(Integer)
    expect(body["goals"]).to be_an(Array)
    expect(body["goals"]).not_to be_empty
    expect(body["goals"].first["name"]).to eq("payment")
  end

  it "finalize raises a StandardError-catchable publish failure on a real 503, stays open, and retries" do
    server.put_status = 503

    sdk = ABSmartly.new(
      server.base_url,
      api_key: "test-api-key",
      application: "website",
      environment: "dev"
    )

    context_config = ContextConfig.create
    context_config.set_unit("user_id", "123456789")

    context = sdk.create_context(context_config)
    context.wait_until_ready
    context.track("payment", { value: 99 })

    # A routine collector outage must be catchable with an ordinary
    # `rescue StandardError`, not Ruby's base Exception.
    raised = nil
    begin
      context.finalize
    rescue StandardError => e
      raised = e
    end

    expect(raised).to be_a(StandardError)
    expect(context.closed?).to be(false)
    expect(context.finalized?).to be(false)
    expect(context.finalizing?).to be(false)
    expect(context.pending_count).to eq(1)

    server.put_status = 200
    expect(context.finalize).to be_nil
    expect(context.finalized?).to be(true)
    expect(context.pending_count).to eq(0)

    puts = server.requests.count { |r| r[:method] == "PUT" }
    expect(puts).to eq(2)
  end

  it "close logs a real 503, drops that batch and seals without raising, as in 1.3.0" do
    server.put_status = 503
    errors = []
    logger = Class.new(ContextEventLogger) do
      define_method(:handle_event) { |event, data| errors << data if event == ContextEventLogger::EVENT_TYPE::ERROR }
    end.new

    sdk = ABSmartly.new(
      server.base_url,
      api_key: "test-api-key",
      application: "website",
      environment: "dev",
      context_event_logger: logger
    )

    context_config = ContextConfig.create
    context_config.set_unit("user_id", "123456789")

    context = sdk.create_context(context_config)
    context.wait_until_ready
    context.track("payment", { value: 99 })

    expect { context.close }.not_to raise_error
    expect(context.closed?).to be(true)
    expect(context.pending_count).to eq(0)
    expect(errors.size).to eq(1)

    puts = server.requests.select { |r| r[:method] == "PUT" }
    expect(puts.size).to eq(1)
    expect(JSON.parse(puts.first[:body])["goals"].map { |g| g["name"] }).to eq(["payment"])
  end
end
