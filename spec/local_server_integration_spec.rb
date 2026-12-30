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

  describe "bounded publishing" do
    let(:sdk) { ABSmartly.new(server.base_url, api_key: "test", application: "web", environment: "dev") }
    let(:context) do
      config = ContextConfig.create.set_unit("user_id", "1").set_unit("session", "2")
      sdk.create_context(config)
    end

    def puts_sent
      server.requests.select { |r| r[:method] == "PUT" }.map { |r| r[:body] }
    end

    def names
      puts_sent.map { |body| JSON.parse(body).fetch("goals").map { |goal| goal.fetch("name") } }
    end

    it "drains the retained queue after an outage in UTF-8 byte bounded requests" do
      server.put_status = 401
      properties = { payload: "世界" * 610_000 }
      %w[a b].each do |goal|
        context.track(goal, properties)
        context.publish
      end
      expect(context.pending_count).to eq(2)
      server.put_status = 200
      context.track("c", properties)
      context.publish
      expect(names).to eq([%w[a], %w[a b], %w[a b], %w[c]])
      expect(puts_sent.map(&:bytesize).max).to be <= 9 * 1024 * 1024
      expect(context.pending_count).to eq(0)
    end

    it "accounts for unit fanout and sends an indivisible goal between 9 and 10 MiB" do
      4501.times { |i| context.track(i.to_s) }
      context.track("large", { payload: "x" * (9 * 1024 * 1024) })
      context.publish
      expect(names.map(&:size)).to eq([4500, 1, 1])
      expect(names.flatten).to eq((0..4500).map(&:to_s) + ["large"])
      expect(puts_sent.last.bytesize).to be_between(9 * 1024 * 1024, 10 * 1024 * 1024)
    end

    it "accepts the exact target for two goals and the hard limit for one" do
      [2, 1].each do |count|
        limit = (count == 2 ? 9 : 10) * 1024 * 1024
        count.times { context.track("same", { payload: "" }) }
        context.publish
        room = limit - puts_sent.last.bytesize
        context.track("same", { payload: "x" * room })
        context.track("same", { payload: "" }) if count == 2
        context.publish
        expect(puts_sent.last.bytesize).to eq(limit)
        expect(context.pending_count).to eq(0)
      end
    end

    it "retains an exposure rejected separately from its goal" do
      context.treatment("missing")
      context.track("goal")
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = args.last.include?('"exposures"') ? 413 : 200
        put.call(*args)
      end
      context.publish
      expect(context.pending_count).to eq(1)
      allow(sdk.client.http_client).to receive(:put).and_call_original
      server.put_status = 200
      context.publish
      expect(puts_sent.map do |body|
        data = JSON.parse(body)
        %w[exposures goals].flat_map { |key| data.fetch(key, []).map { |event| event["name"] } }
      end).to eq([%w[missing goal], %w[missing], %w[goal], %w[missing]])
    end

    it "keeps a locally oversized goal pending while delivering later goals" do
      context.track("huge", { payload: "x" * (10 * 1024 * 1024) })
      2.times do |i|
        context.track("valid#{i}")
        expect(context.publish).to have_attributes(local: true)
        expect(context.pending_count).to eq(1)
      end
      context.track("next")
      expect { context.finalize }.to raise_error(Client::PublishTooLarge)
      expect(context.pending_count).to eq(1)
      expect(names).to eq([["valid0"], ["valid1"], ["next"]])
    end

    it "splits a 413 and keeps only unconfirmed and concurrently tracked goals after a later 401" do
      %w[a b c d].each { |goal| context.track(goal) }
      statuses = [413, 200, 401, 200]
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = statuses.shift
        Thread.new { context.track("late") }.join if server.put_status == 401
        put.call(*args)
      end
      expect(context.publish).to be_a(Absmartly::PublishError)
      expect(context.pending_count).to eq(3)
      context.publish
      expect(names).to eq([%w[a b c d], %w[a b], %w[c d], %w[c d late]])
      expect(context.pending_count).to eq(0)
    end

    it "advances past an individual rejection and stops after two consecutive rejections" do
      %w[a b].each { |goal| context.track(goal) }
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = args.last.include?('"name":"a"') ? 413 : 200
        put.call(*args)
      end
      expect(context.publish).to be_a(Absmartly::PublishError)
      expect(context.pending_count).to eq(1)
      expect(names).to eq([%w[a b], %w[a], %w[b]])
      allow(sdk.client.http_client).to receive(:put).and_call_original
      server.put_status = 413
      %w[c d e].each { |goal| context.track(goal) }
      context.publish
      expect(names.drop(3)).to eq([%w[c d e], %w[c d], %w[c], %w[d]])
      expect(context.pending_count).to eq(4)
    end

    it "releases rejected events when a replacement serializer delivers the queue" do
      context.treatment("missing")
      context.track("goal")
      server.put_status = 413
      context.publish
      expect(context.pending_count).to eq(2)
      expect(context.instance_variable_get(:@deferred_events).size).to eq(2)

      sdk.client.serializer = Class.new(DefaultContextEventSerializer).new
      server.put_status = 200
      context.publish
      expect(context.pending_count).to eq(0)
      expect(context.instance_variable_get(:@deferred_events)).to be_empty
    end

    it "publishes fresh goals before retrying two adjacent permanent rejections" do
      %w[bad1 bad2 good1 good2].each { |goal| context.track(goal) }
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = args.last.include?("bad") ? 413 : 200
        put.call(*args)
      end
      context.publish
      context.track("late")
      expect(context.publish).to be_a(Absmartly::PublishError)
      expect(names.reject { |batch| batch.any? { |name| name.start_with?("bad") } }).to eq([%w[good1 good2 late]])
      expect(context.pending_count).to eq(2)
      allow(sdk.client.http_client).to receive(:put).and_call_original
      server.put_status = 200
      context.finalize
      expect(names.last).to eq(%w[bad1 bad2])
    end

    it "sends new exposures and goals past retained rejections of both kinds" do
      delivered = []
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        data = JSON.parse(args.last)
        batch = %w[exposures goals].flat_map { |key| data.fetch(key, []).map { |item| item["name"] } }
        server.put_status = batch.any? { |name| name.start_with?("bad") } ? 413 : 200
        delivered.concat(batch) if server.put_status == 200
        put.call(*args)
      end
      context.treatment("bad1")
      context.treatment("bad2")
      context.treatment("ok1")
      context.track("ok2")
      context.publish
      context.treatment("late1")
      context.track("late2")
      context.publish
      expect(delivered).to eq(%w[ok1 late1 ok2 late2])
      expect(context.pending_count).to eq(2)
    end

    it "preserves the JSON generator options and nesting depth for goal properties" do
      payload = Object.new
      payload.define_singleton_method(:to_json) do |state|
        [state.max_nesting, state.depth].to_json(state)
      end
      properties = { payload: payload }
      expected = JSON.parse({ goals: [{ properties: properties }] }.to_json)
      context.track("first", properties)
      context.publish
      expect(JSON.parse(puts_sent.first).dig("goals", 0, "properties")).to eq(expected.dig("goals", 0, "properties"))
    end

    it "uses the original serialized properties when splitting a rejected batch" do
      payload = Object.new
      calls = 0
      payload.define_singleton_method(:to_json) do |*args|
        calls += 1
        (calls == 1 ? %w[created verified] : []).to_json(*args)
      end
      context.track("first", { payload: payload })
      context.track("second")
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = JSON.parse(args.last).fetch("goals").size > 1 ? 413 : 200
        put.call(*args)
      end
      context.publish
      expect(puts_sent.take(2).map { |body| JSON.parse(body).dig("goals", 0, "properties", "payload") }).to eq([%w[created verified]] * 2)
      expect(calls).to eq(1)
      expect(context.pending_count).to eq(0)
    end

    it "retries a recovered goal despite two rejected exposures" do
      server.put_status = 413
      context.track("goal")
      context.publish
      context.treatment("bad1")
      context.treatment("bad2")
      context.publish
      expect(context.pending_count).to eq(3)
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = args.last.include?('"exposures"') ? 413 : 200
        put.call(*args)
      end
      context.publish
      expect(context.pending_count).to eq(2)
      expect(JSON.parse(puts_sent[4]).dig("goals", 0, "name")).to eq("goal")
    end

    it "gives recovered and fresh goals turns under continued rejections" do
      server.put_status = 413
      context.track("recovered")
      context.publish
      delivered = []
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        batch = JSON.parse(args.last).fetch("goals").map { |goal| goal.fetch("name") }
        server.put_status = batch.any? { |name| name.start_with?("bad") } ? 413 : 200
        delivered.concat(batch) if server.put_status == 200
        put.call(*args)
      end
      6.times do |i|
        context.track("fresh#{i}")
        context.track("bad#{i}a")
        context.track("bad#{i}b")
        context.publish
      end
      expect(delivered).to include("recovered", "fresh0", "fresh1", "fresh2")
      expect(delivered.uniq).to eq(delivered)
      expect(context.pending_count).to eq(19 - delivered.size)
    end

    it "retries previously rejected goals after the server limit recovers" do
      limit = 100
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = args.last.bytesize > limit ? 413 : 200
        put.call(*args)
      end
      2.times { |i| context.track("large#{i}", { payload: "x" * 1500 }) }
      3.times { |i| context.track("small#{i}") }
      4.times { context.publish }
      expect(context.pending_count).to eq(5)
      limit = 1024
      4.times { context.publish }
      expect(context.pending_count).to eq(2)
    end

    it "bounds attempts when the collector only accepts single goals and retries the remainder" do
      100.times { |i| context.track(i.to_s) }
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = JSON.parse(args.last).fetch("goals").size > 1 ? 413 : 200
        put.call(*args)
      end
      expect(context.publish).to be_a(Absmartly::PublishError)
      expect(names.size).to eq(33)
      sent = names.select { |batch| batch.size == 1 }.flatten
      expect(context.pending_count).to eq(100 - sent.size)
      allow(sdk.client.http_client).to receive(:put).and_call_original
      server.put_status = 200
      context.publish
      expect(sent + names.last).to eq((0...100).map(&:to_s))
      expect(context.pending_count).to eq(0)
    end

    [0, 1, 2].each do |rejects|
      it "gives a waiting goal a turn under sustained exposure traffic with #{rejects} retained rejections" do
        accepted = []
        expected = Array.new(rejects) { |i| "bad#{i}" }
        limited = true
        allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
          data = JSON.parse(args.last)
          batch = %w[exposures goals].flat_map { |key| data.fetch(key, []).map { |item| item["name"] } }
          server.put_status = limited && (batch.size > 1 || batch.first.start_with?("bad")) ? 413 : 200
          accepted.concat(batch) if server.put_status == 200
          put.call(*args)
        end
        expected.each { |name| context.track(name) }
        context.publish if rejects.positive?
        context.track("waiting")
        expected << "waiting"
        4.times do |round|
          exposures = Array.new(63) { |i| "exp-#{round}-#{i}" }
          exposures.each { |name| context.treatment(name) }
          expected.concat(exposures)
          before = puts_sent.size
          context.publish
          requests = puts_sent.drop(before).map { |body| JSON.parse(body) }
          expect(requests.size).to be <= 33
          expect(requests.size).to eq(33) if round == 1 && rejects < 2
          if round.zero?
            expect(requests.first.fetch("exposures").map { |item| item["name"] }).to eq(exposures)
            expect(requests.first.dig("goals", 0, "name")).to eq("waiting")
            expect(accepted).not_to include("waiting")
          elsif round == 1 && rejects == 2
            expect(requests.map { |data| data.fetch("goals").map { |item| item["name"] } }).to eq([%w[bad0 bad1], %w[bad0], %w[bad1]])
          else
            expect(accepted).to include("waiting")
          end
          expect(context.pending_count).to eq(expected.size - accepted.size)
        end
        limited = false
        context.finalize
        expect(accepted).to match_array(expected)
        expect(context.pending_count).to eq(0)
      end
    end

    def accept_only_single_events
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        data = JSON.parse(args.last)
        server.put_status = Array(data["exposures"]).size + Array(data["goals"]).size > 1 ? 413 : 200
        put.call(*args)
      end
    end

    %i[close finalize].product([false, true]).each do |method, mixed|
      it "keeps ordinary successes out of the recovery budget on #{method} with #{mixed ? 'a priority goal' : 'goals only'}" do
        88.times { |i| context.set_unit("unit#{i}", i.to_s) }
        100.times { |i| context.track(i.to_s) }
        accept_only_single_events
        expect(context.publish).to be_a(Client::PublishTooLarge)
        expect(puts_sent.size).to eq(33)
        accepted = names.select { |batch| batch.size == 1 }.flatten
        total = accepted.size + 32 * 100 + 2
        (100...total).each { |i| context.track(i.to_s) }
        context.treatment("exposure") if mixed

        sizes = []
        allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
          data = JSON.parse(args.last)
          batch = %w[exposures goals].flat_map { |key| data.fetch(key, []).map { |item| item["name"] } }
          sizes << batch.size
          server.put_status = batch.size == 2 ? 413 : 200
          accepted.concat(batch) if server.put_status == 200
          put.call(*args)
        end
        context.public_send(method)
        expect(sizes).to eq((mixed ? [1] : []) + [100] * 32 + [2, 1, 1])
        expected = (0...total).map(&:to_s)
        expect(accepted).to match_array(mixed ? expected + ["exposure"] : expected)
        expect(context.pending_count).to eq(0)
        expect(context.closed?).to be(true)
      end
    end

    [200, 401].each do |status|
      it "keeps a waiting goal's turn only if the goals-only publish failed (HTTP #{status})" do
        14.times { |i| context.treatment("exp-#{i}") }
        goals = Array.new(19) { |i| "goal-#{i}" }
        goals.each { |name| context.track(name) }
        accept_only_single_events
        expect(context.publish).to be_a(Client::PublishTooLarge)
        expect(puts_sent.size).to eq(33)
        expect(context.pending_count).to eq(goals.size)

        allow(sdk.client.http_client).to receive(:put).and_call_original
        server.put_status = status
        context.publish
        expect(JSON.parse(puts_sent.last).fetch("goals").map { |goal| goal["name"] }).to eq(goals)
        expect(JSON.parse(puts_sent.last)).not_to have_key("exposures")
        context.treatment("new")
        context.track("last")
        server.put_status = 200
        before = puts_sent.size
        context.publish
        batches = puts_sent.drop(before).map do |body|
          data = JSON.parse(body)
          %w[exposures goals].flat_map { |key| data.fetch(key, []).map { |item| item["name"] } }
        end
        expect(batches).to eq(status == 200 ? [%w[new last]] : [[goals.first], ["new", *goals.drop(1), "last"]])
        expect(context.pending_count).to eq(0)
      end
    end

    it "returns to normal batching after the waiting goal gets a non-size error" do
      context.track("waiting")
      63.times { |i| context.treatment("exp-#{i}") }
      accept_only_single_events
      context.publish
      before = puts_sent.size
      allow(sdk.client.http_client).to receive(:put).and_call_original
      server.put_status = 401
      expect(context.publish).to be_a(Absmartly::PublishError)
      expect(puts_sent.size).to eq(before + 1)
      expect(JSON.parse(puts_sent.last)).not_to have_key("exposures")
      server.put_status = 200
      context.publish
      expect(puts_sent.size).to eq(before + 2)
      expect(JSON.parse(puts_sent.last).dig("goals", 0, "name")).to eq("waiting")
      expect(context.pending_count).to eq(0)
    end

    it "grows batches again when small goals follow two large ones" do
      2.times { |i| context.track("big#{i}", { payload: "x" * 600_000 }) }
      1000.times { |i| context.track(i.to_s) }
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = args.last.bytesize > 1024 * 1024 ? 413 : 200
        put.call(*args)
      end
      context.publish
      expect(context.pending_count).to eq(0)
      expect(puts_sent.size).to be < 30
    end

    def queue_switchbacks(count)
      fixed = 1_767_225_600_010
      experiment = {
        unitType: "user_id", iteration: 1, seedHi: -5, seedLo: -7, split: [0.5, 0.5],
        variants: [{ name: "A", config: nil }, { name: "B", config: nil }], trafficSeedHi: 1, trafficSeedLo: 2,
        trafficSplit: [0.0, 1.0], fullOnVariant: 0, applications: [{ name: "web" }],
        randomizationType: "switchback", switchbackClusters: { user_id: "city" },
        switchbackStartAt: fixed - 10, switchbackPeriodMs: 3_600_000
      }
      experiments = Array.new(count) { |i| experiment.merge(id: i + 1, name: "exp_sb#{i}") }
      server.context_body = JSON.generate(experiments: experiments)
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_REALTIME, :millisecond).and_return(fixed)
      experiments.each do |entry|
        context.set_attribute("city", "city#{entry[:id]}")
        context.treatment(entry[:name])
      end
      context.set_attribute("city", "Faro")
    end

    it "sends one waiting goal separately without changing the switchback's served cluster" do
      queue_switchbacks(1)
      63.times { |i| context.treatment("exp-#{i}") }
      %w[first second third].each { |name| context.track(name) }
      accept_only_single_events
      context.publish
      before = puts_sent.size
      allow(sdk.client.http_client).to receive(:put).and_call_original
      server.put_status = 200
      context.publish
      requests = puts_sent.drop(before).map { |body| JSON.parse(body) }
      expect(requests.size).to eq(3)
      expect(requests.first.fetch("goals").map { |goal| goal["name"] }).to eq(["first"])
      expect(requests.first).not_to have_key("exposures")
      expect(requests.first.fetch("attributes").last["value"]).to eq("Faro")
      expect(requests[1].fetch("goals").map { |goal| goal["name"] }).to eq(%w[second third])
      expect(requests.last.dig("exposures", 0, "name")).to eq("exp_sb0")
      expect(requests.last.fetch("attributes").last["value"]).to eq("city1")
      context.treatment("new")
      context.track("fourth")
      context.publish
      expect(puts_sent.size).to eq(before + 4)
      expect(context.pending_count).to eq(0)
    end

    it "keeps all 32 recovery attempts on close after a priority goal" do
      queue_switchbacks(1)
      exposures = Array.new(70) { |i| "exp-#{i}" }
      exposures.each { |name| context.treatment(name) }
      context.track("waiting")
      accepted = []
      limit = 1
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        data = JSON.parse(args.last)
        batch = %w[exposures goals].flat_map { |key| data.fetch(key, []).map { |item| item["name"] } }
        server.put_status = batch.size > limit ? 413 : 200
        accepted.concat(batch) if server.put_status == 200
        put.call(*args)
      end
      expect(context.publish).to be_a(Client::PublishTooLarge)
      expect(context.pending_count).to eq(59)
      before = puts_sent.size
      limit = 4
      context.close
      expect(JSON.parse(puts_sent[before]).dig("goals", 0, "name")).to eq("waiting")
      expect(accepted).to match_array(exposures + %w[waiting exp_sb0])
      expect(puts_sent.size - before).to eq(34)
      expect(context.pending_count).to eq(0)
      expect(context.closed?).to be(true)
    end

    it "finishes closing when every separate switchback request is rejected" do
      queue_switchbacks(70)
      server.put_status = 413
      context.close
      expect(context.closed?).to be(true)
      expect(context.pending_count).to eq(0)
      expect(puts_sent.size).to eq(70)
    end

    it "attempts every independent switchback request on close after a rejected goal" do
      queue_switchbacks(40)
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = args.last.include?('"goals"') ? 413 : 200
        put.call(*args)
      end
      context.track("rejected")
      context.close
      expect(context.closed?).to be(true)
      exposures = puts_sent.filter_map { |body| JSON.parse(body).dig("exposures", 0, "name") }
      expect(exposures).to eq(Array.new(40) { |i| "exp_sb#{i}" })
    end

    { rejection: 0, attempt: 1 }.each do |reason, max_goals|
      it "delivers a separate switchback exposure when close reaches the #{reason} limit" do
        queue_switchbacks(1)
        allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
          goals = JSON.parse(args.last).fetch("goals", [])
          server.put_status = goals.size > max_goals ? 413 : 200
          put.call(*args)
        end
        100.times { |i| context.track(i.to_s) }
        context.close
        expect(context.closed?).to be(true)
        expect(puts_sent.size).to be <= 33
        expect(puts_sent.size).to eq(33) if max_goals == 1
        expect(JSON.parse(puts_sent.last).dig("exposures", 0, "name")).to eq("exp_sb0")
      end
    end

    it "logs a rejected final snapshot and closes even when every PUT gets a 413" do
      server.put_status = 413
      errors = []
      sdk.context_event_logger = Class.new(ContextEventLogger) do
        define_method(:handle_event) { |event, data| errors << data if event == ContextEventLogger::EVENT_TYPE::ERROR }
      end.new
      20.times { |i| context.track(i.to_s) }
      context.close
      expect(errors.last).to include("remaining publish snapshot")
      expect(context.closed?).to be(true)
      expect(context.pending_count).to eq(0)
      expect(puts_sent.size).to be <= 33
    end

    it "stamps every request at send time when a split takes several seconds" do
      start = 1_767_225_600_010
      now = start
      allow(context).to receive(:now_millis) { now }
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = now == start ? 413 : 200
        now += 1000
        put.call(*args)
      end
      context.track("first")
      context.track("second")
      context.publish
      expect(puts_sent.map { |body| JSON.parse(body).fetch("publishedAt") }).to eq([start, start + 1000, start + 2000])
    end

    it "combines previously rejected rounds after recovery" do
      allow(sdk.client.http_client).to receive(:put).and_return(Faraday::Response.new(status: 413, body: "collector rejected"))
      100.times do |i|
        context.track(i.to_s)
        context.publish
      end
      expect(context.pending_count).to eq(100)
      allow(sdk.client.http_client).to receive(:put).and_call_original
      context.publish
      expect(names.size).to be <= 3
      expect(names.flatten).to match_array((0...100).map(&:to_s))
      expect(context.pending_count).to eq(0)
    end

    it "keeps new rejections behind older events when merging retries" do
      allow(sdk.client.http_client).to receive(:put).and_return(Faraday::Response.new(status: 413, body: "collector rejected"))
      context.track("bad1")
      context.track("bad2")
      context.track("initial")
      context.publish
      100.times do |i|
        context.track(i.to_s)
        context.publish
      end
      expect(context.pending_count).to eq(103)
      allow(sdk.client.http_client).to receive(:put).and_wrap_original do |put, *args|
        server.put_status = args.last.include?("bad") ? 413 : 200
        put.call(*args)
      end
      3.times { context.publish }
      expect(context.pending_count).to eq(2)
      expect(names.reject { |batch| batch.any? { |name| name.start_with?("bad") } }.flatten).to match_array(["initial"] + (0...100).map(&:to_s))
    end

    it "closes within the same retry budget even after many rounds of rejections" do
      attempts = 0
      allow(sdk.client.http_client).to receive(:put) do
        attempts += 1
        Faraday::Response.new(status: 413, body: "collector rejected")
      end
      160.times { |i| context.track(i.to_s) }
      80.times { context.publish }
      expect(context.pending_count).to eq(160)
      attempts = 0
      context.close
      expect(attempts).to be <= 33
      expect(context.closed?).to be(true)
      expect(context.pending_count).to eq(0)
    end

    it "allows a custom publisher to forward a multi-goal request above the target" do
      sdk.context_event_handler = Class.new(DefaultContextEventHandler).new(sdk.client)
      2.times { |i| context.track(i.to_s, { payload: "x" * (4750 * 1024) }) }
      context.publish
      expect(names).to eq([%w[0 1]])
      expect(context.pending_count).to eq(0)
    end

    it "logs a serialization error exactly once and leaves the queue intact" do
      errors = []
      sdk.context_event_logger = Class.new(ContextEventLogger) do
        define_method(:handle_event) { |event, data| errors << data if event == ContextEventLogger::EVENT_TYPE::ERROR }
      end.new
      context.track("invalid", { value: Float::NAN })
      expect { context.publish }.to raise_error(JSON::GeneratorError)
      expect(errors.size).to eq(1)
      expect(context.pending_count).to eq(1)
    end

    it "returns a remote PublishTooLarge on publish and raises it on finalize" do
      server.put_status = 413
      context.track("rejected")
      error = context.publish
      expect(error).to be_an_instance_of(Client::PublishTooLarge)
      expect(error.local).to be(false)
      expect { context.finalize }.to raise_error(Client::PublishTooLarge) do |failure|
        expect(failure.local).to be(false)
      end
      expect(context.pending_count).to eq(1)
      expect(names).to eq([%w[rejected], %w[rejected]])
    end

    it "ignores a logger timeout after ordinary delivery and close" do
      timeouts = []
      sdk.context_event_logger = Class.new(ContextEventLogger) do
        define_method(:handle_event) do |event, data|
          next unless event == ContextEventLogger::EVENT_TYPE::PUBLISH

          timeouts << data.goals.map(&:name)
          raise Timeout::Error
        end
      end.new
      context.track("a")
      context.publish
      expect(timeouts).to eq([%w[a]])
      context.track("b")
      context.close
      expect(timeouts).to eq([%w[a], %w[b]])
      expect(context.closed?).to be(true)
      expect(names).to eq([%w[a], %w[b]])
    end
  end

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
