# frozen_string_literal: true

require "switchback_support"
require "timeout"
require "net/protocol"
require "resolv"

# Switchback publish, clock and identity edge cases: clock re-entry, cancelled and rejected
# split publishes, checked cluster values and allow-list identity.
module ContextSwitchbackReviewSpec
  RSpec.describe "Context switchbacks (review regressions)" do
    include SwitchbackSpecSupport

    UNIT_TYPE = "store_id"
    UID = "e791e240fcd3df7d238cfc285f475e8152fcc0ec"
    HOUR = SwitchbackSpecSupport::HOUR
    ANCHOR = SwitchbackSpecSupport::ANCHOR
    SEED_HI = -5
    SEED_LO = -7

    let(:clock) { SwitchbackSpecSupport::MutableClock.new(ANCHOR) }
    let(:provider) { double("ContextDataProvider") }

    def switchback(id = 1, name = "exp_sb", path = "city", **extra)
      {
        id: id, name: name, unitType: UNIT_TYPE, iteration: 1, seedHi: SEED_HI, seedLo: SEED_LO,
        split: [0.5, 0.5], variants: [{ name: "A", config: nil }, { name: "B", config: nil }],
        trafficSeedHi: 1, trafficSeedLo: 2, trafficSplit: [0.0, 1.0], fullOnVariant: 0,
        applications: [{ name: "website" }], audienceStrict: false, audience: nil,
        randomizationType: "switchback", switchbackClusters: { UNIT_TYPE => path },
        switchbackStartAt: ANCHOR, switchbackPeriodMs: HOUR
      }.merge(extra)
    end

    def unit_experiment(id, name)
      switchback(id, name).merge(randomizationType: nil, switchbackClusters: nil, switchbackStartAt: nil,
                                 switchbackPeriodMs: nil)
    end

    def create_context(experiments, attributes: { "city" => "Lisboa" }, publisher: SwitchbackSpecSupport::Publisher.new)
      build_context(data_of(experiments), units: { UNIT_TYPE => UID }, attributes: attributes, provider: provider,
                                          publisher: publisher)
    end

    def refresh_to(context, experiments)
      allow(provider).to receive(:context_data).and_return(ready(data_of(experiments)))
      context.refresh
    end

    it "retries epoch eviction after cancellation during the first slot removal" do
      experiment = switchback(fullOnVariant: 1)
      context = create_context([experiment], attributes: { "city" => "Faro" })
      expect(context.peek_treatment("exp_sb")).to eq(1)
      refresh_to(context, [experiment.merge(switchbackClusterValues: ["Lisboa"])])

      source, start = Context.instance_method(:drop_switchback_epoch).source_location
      lines = File.readlines(source)
      line = (start...lines.length).find { |n| lines[n].include?("epoch.periods.each") } + 1
      cancelled = Class.new(StandardError)
      trace = TracePoint.new(:line) do |point|
        next unless point.path == source && point.lineno == line

        trace.disable
        Thread.current.raise(cancelled)
      end
      trace.enable { expect { context.treatment("exp_sb") }.to raise_error(cancelled) }
      expect(context.treatment("exp_sb")).to eq(0)
      expect(context.pending_count).to eq(0)
    end

    [0, -HOUR].each do |offset|
      it "does not reuse a slot from an interrupted installation after refresh (offset: #{offset})" do
        experiment = switchback(fullOnVariant: 1)
        # The clock is set first, so the Faro row is visible to a pre-anchor read too.
        clock.now = ANCHOR + offset
        context = create_context([experiment], attributes: { "city" => "Faro" })
        cancelled = Class.new(StandardError)
        allow(context).to receive(:retain_switchback_period).and_wrap_original do |original, *args|
          Thread.current.raise(cancelled)
          original.call(*args)
        end
        expect { context.treatment("exp_sb") }.to raise_error(cancelled)
        allow(context).to receive(:retain_switchback_period).and_call_original
        refresh_to(context, [experiment.merge(switchbackClusterValues: ["Lisboa"])])
        expect(context.treatment("exp_sb")).to eq(0)
        expect(context.pending_count).to eq(0)
      end
    end

    # Posted asynchronously, as a Timeout is, when the given line of method is reached.
    def interrupt_at_line(method, text, hit: 1, occurrence: 1)
      source, start = Context.instance_method(method).source_location
      lines = File.readlines(source)
      found = (start...lines.length).select { |n| lines[n].strip == text }[occurrence - 1]
      raise "line #{text.inspect} not found in #{method}" if found.nil?

      line = found + 1
      cancelled = Class.new(StandardError)
      me = Thread.current
      hits = 0
      trace = TracePoint.new(:line) do |point|
        next unless point.path == source && point.lineno == line && Thread.current.equal?(me)

        hits += 1
        next unless hits == hit

        trace.disable
        Thread.new { me.raise(cancelled) }.join
      end
      [trace, cancelled]
    end

    it "keeps an accepted split request dequeued when cancelled right after its classification" do
      sent = []
      context = split_publish_context(recording_publisher(sent))
      trace, cancelled = interrupt_at_line(:publish_with_switchbacks, "failure = publish_failure(response, failed) if failed")
      trace.enable { expect { context.publish }.to raise_error(cancelled) }
      context.publish
      expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
      expect(sent.flat_map { |exposures, _| exposures || [] }).to eq(["exp_sb"])
      expect(context.pending_count).to eq(0)
    end

    it "never leaves a switchback slot exposed without its exposure when the read is cancelled" do
      context = create_context([switchback])
      clock.now = ANCHOR + 10
      # The step that marks the slot exposed: an interrupt there must find either both the marker and
      # the queued exposure, or neither.
      trace, cancelled = interrupt_at_line(:claim_and_queue_exposure, "Thread.handle_interrupt(DEFER_INTERRUPTS) do")
      trace.enable do
        context.treatment("exp_sb")
      rescue cancelled
        nil
      end
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
    end

    # An ordinary read cancelled while it commits its exposure (a Timeout, Thread#raise) never leaves the
    # assignment marked exposed with nothing queued: the retry queues it, once. 1.4.0 lost it. The
    # interrupt lands as the experiment's own exposure (1st) or its covered holdout's (2nd) is built,
    # after the exposed marker was set.
    { "its own exposure" => 1, "a covered holdout's exposure" => 2 }.each do |where, hit|
      it "keeps an ordinary exposure when the read is cancelled at #{where}" do
        experiment = unit_experiment(2, "exp_unit")
        holdout = experiment.merge(id: 11, name: "holdout_a", split: [0.0, 1.0], holdoutType: "full")
        json = JSON.generate(experiments: [experiment.merge(holdoutIds: [11])], holdouts: [holdout])
        data = DefaultContextDataDeserializer.new.deserialize(json, 0, json.length)
        publisher = SwitchbackSpecSupport::Publisher.new
        context = build_context(data, units: { UNIT_TYPE => UID }, attributes: {}, provider: provider,
                                      publisher: publisher)
        source, start = Context.instance_method(:enqueue_exposure).source_location
        cancelled = Class.new(StandardError)
        me = Thread.current
        hits = 0
        trace = TracePoint.new(:line) do |point|
          next unless point.path == source && point.lineno == start + 1 && Thread.current.equal?(me)

          hits += 1
          next unless hits == hit

          trace.disable
          Thread.new { me.raise(cancelled) }.join
        end
        variant = nil
        trace.enable do
          variant = context.treatment("exp_unit")
        rescue cancelled
          nil
        end
        expect(context.treatment("exp_unit")).to eq(variant || context.peek_treatment("exp_unit"))
        context.publish
        names = publisher.events.flat_map { |e| (e.exposures || []).map(&:name) }
        expect(names.sort).to eq(%w[exp_unit holdout_a])
      end
    end

    # The same at the start of the masked commit, where 1.4.0 had already set the marker.
    it "keeps an ordinary exposure when the read is cancelled as it commits" do
      publisher = SwitchbackSpecSupport::Publisher.new
      context = create_context([unit_experiment(2, "exp_unit")], publisher: publisher)
      trace, cancelled = interrupt_at_line(:claim_and_queue_exposure, "Thread.handle_interrupt(DEFER_INTERRUPTS) do")
      trace.enable do
        context.treatment("exp_unit")
      rescue cancelled
        nil
      end
      context.treatment("exp_unit")
      context.publish
      expect(publisher.events.flat_map { |e| (e.exposures || []).map(&:name) }).to eq(["exp_unit"])
    end

    # A switchback request rejected with a status accessor that raises (or a Timeout cancelling it)
    # propagates to the caller, as on the ordinary path and in 1.4.0, and stops further dispatch; the
    # rejection's verdict is already recorded, so close still drops only that request.
    [:publish, :close].each do |operation|
      it "propagates a raising status accessor from a switchback rejection (#{operation})" do
        response = Object.new
        response.define_singleton_method(:success?) { false }
        response.define_singleton_method(:status) { raise ArgumentError, "no status" }
        sent = []
        context = split_publish_context(recording_publisher(sent, [response]))
        expect { context.public_send(operation) }.to raise_error(ArgumentError, "no status")
        expect(sent.length).to eq(1)
        expect(context.closed?).to be(false)
        expect(context.pending_count).to eq(operation == :close ? 1 : 2)
      end
    end

    it "lets a Timeout around close cancel a blocking status accessor and stop further dispatch" do
      response = Object.new
      response.define_singleton_method(:success?) { false }
      response.define_singleton_method(:status) do
        sleep 0.5
        503
      end
      sent = []
      context = split_publish_context(recording_publisher(sent, [response]))
      expect { Timeout.timeout(0.05, Timeout::Error) { context.close } }.to raise_error(Timeout::Error)
      expect(sent.length).to eq(1)
      expect(context.closed?).to be(false)
      expect(context.pending_count).to eq(1)
    end

    [RuntimeError.new("logger down"), Net::ReadTimeout.new, Net::OpenTimeout.new, Net::WriteTimeout.new,
     Resolv::ResolvTimeout.new].each do |error|
      it "ignores a logger raising #{error.class} during a split delivery notification" do
        sent = []
        callbacks = 0
        logger = Object.new
        logger.define_singleton_method(:handle_event) do |type, _data|
          callbacks += 1 if type == ContextEventLogger::EVENT_TYPE::PUBLISH
          raise error if type == ContextEventLogger::EVENT_TYPE::PUBLISH
        end
        context = split_publish_context(recording_publisher(sent, []))
        context.instance_variable_set(:@event_logger, logger)
        expect { context.publish }.not_to raise_error
        expect(callbacks).to eq(2)
        expect(sent.length).to eq(2)
        expect(context.pending_count).to eq(0)
      end
    end

    it "runs a close deferred by a logger during a successful split publish" do
      sent = []
      context = nil
      calls = 0
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, _data|
        next unless type == ContextEventLogger::EVENT_TYPE::PUBLISH

        calls += 1
        context.close if calls == 1
      end
      context = split_publish_context(recording_publisher(sent))
      context.instance_variable_set(:@event_logger, logger)
      context.publish
      expect(sent.length).to eq(2)
      expect(context.closed?).to be(true)
    end

    [false, true].each do |with_logger|
      it "keeps a rejection's raising message from failing close (logger: #{with_logger})" do
        sent = []
        logged = []
        formatted = 0
        failure = Class.new(StandardError) do
          define_method(:message) do
            formatted += 1
            raise ArgumentError, "bad message"
          end
        end.new
        response = Object.new
        response.define_singleton_method(:exception) { failure }
        context = split_publish_context(recording_publisher(sent, [response]))
        if with_logger
          logger = Object.new
          logger.define_singleton_method(:handle_event) { |type, _data| logged << type }
          context.instance_variable_set(:@event_logger, logger)
        end
        expect { context.close }.not_to raise_error
        expect(formatted).to eq(with_logger ? 1 : 0)
        expect(sent.length).to eq(2)
        expect(context.closed?).to be(true)
        expect(context.pending_count).to eq(0)
      end
    end

    it "does not format a rejected response when there is no logger" do
      sent = []
      failure = Class.new(StandardError) do
        define_method(:message) { raise ArgumentError, "bad message" }
      end.new
      response = Object.new
      response.define_singleton_method(:exception) { failure }
      response.define_singleton_method(:success?) { false }
      context = split_publish_context(recording_publisher(sent, [response]))
      expect { context.close }.not_to raise_error
      expect(sent.length).to eq(2)
      expect(context.pending_count).to eq(0)
    end

    it "lets a logger handle its own Timeout during a split delivery notification" do
      sent = []
      callbacks = 0
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, _data|
        next unless type == ContextEventLogger::EVENT_TYPE::PUBLISH

        callbacks += 1
        begin
          Timeout.timeout(0.02) { sleep 0.3 }
        rescue Timeout::Error
          nil
        end
      end
      context = split_publish_context(recording_publisher(sent, []))
      context.instance_variable_set(:@event_logger, logger)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect { context.publish }.not_to raise_error
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.25
      expect(callbacks).to eq(2)
      expect(sent.length).to eq(2)
      expect(context.pending_count).to eq(0)
    end

    # Cancelled after the publisher returned but before success? ran: the ensure inspects the accepted
    # response once and dequeues it, so the goal isn't sent again.
    it "does not resend an accepted request cancelled before its inspection started" do
      sent = []
      checks = 0
      accepted = Object.new
      accepted.define_singleton_method(:success?) do
        checks += 1
        true
      end
      context = split_publish_context(recording_publisher(sent, [accepted]))
      trace, cancelled = interrupt_at_line(:publish_with_switchbacks, "failed = publish_failed?(response, inspection)")
      trace.enable { expect { context.publish }.to raise_error(cancelled) }
      context.publish
      expect(checks).to eq(1)
      expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
      expect(sent.flat_map { |exposures, _| exposures || [] }).to eq(["exp_sb"])
    end

    # A caller editing a String it passed to an earlier peek can't rename the switchback exposure a
    # later read queues.
    it "names a cached switchback exposure after the experiment resolved, not the caller's String" do
      publisher = SwitchbackSpecSupport::Publisher.new
      context = create_context([switchback], publisher: publisher)
      clock.now = ANCHOR + 10
      name = +"exp_sb"
      context.peek_treatment(name)
      name.replace("other")
      context.treatment("exp_sb")
      context.publish
      names = publisher.events.flat_map { |e| (e.exposures || []).map(&:name) }
      expect(names).to eq(["exp_sb"])
      # Frozen, as the CHANGELOG states, so no publisher can rename it for another request.
      expect(names.first).to be_frozen
    end

    # Two requests of one split publish for the same experiment, in adjacent periods: a publisher
    # renaming the first exposure can't rename the second.
    it "keeps exposure names independent across requests for the same experiment" do
      names = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        event.exposures&.each do |e|
          names << e.name.dup
          e.name.replace("renamed") unless e.name.frozen?
        end
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      # The same String object for both reads, so a per-name copy cache would hand both one copy.
      name = +"exp_sb"
      context.treatment(name)
      clock.now = ANCHOR + HOUR + 10
      context.set_attribute("city", "Faro")
      context.treatment(name)
      context.set_attribute("city", "Porto")
      context.publish
      expect(names).to eq(%w[exp_sb exp_sb])
    end

    # A read cancelled as it releases its claim after committing (the claim's release is inside the
    # commit's mask): nothing is left claimed, and the exposure is queued once.
    it "releases the claim inside the commit mask when the read is cancelled there" do
      publisher = SwitchbackSpecSupport::Publisher.new
      context = create_context([unit_experiment(2, "exp_unit")], publisher: publisher)
      trace, cancelled = interrupt_at_line(:claim_and_queue_exposure, "@exposing.delete(assignment)")
      masks = 0
      allow(Thread).to receive(:handle_interrupt).and_wrap_original do |original, *args, &block|
        masks += 1
        original.call(*args, &block)
      end
      trace.enable do
        context.treatment("exp_unit")
      rescue cancelled
        nil
      end
      # The interrupt is deferred to the end of the commit mask, which already released the claim, so
      # the ensure's masked release never runs: claim + commit only.
      expect(masks).to eq(2)
      expect(context.instance_variable_get(:@exposing)).to be_empty
      context.publish
      expect(publisher.events.flat_map { |e| (e.exposures || []).map(&:name) }).to eq(["exp_unit"])
    end

    [true, false].each do |accepted|
      it "stops split dispatch when a delivery notification is cancelled (accepted: #{accepted})" do
        sent = []
        logger = Object.new
        logger.define_singleton_method(:handle_event) do |type, _data|
          sleep 0.5 if [ContextEventLogger::EVENT_TYPE::PUBLISH, ContextEventLogger::EVENT_TYPE::ERROR].include?(type)
        end
        first = OpenStruct.new(success?: accepted, status: 503)
        context = split_publish_context(recording_publisher(sent, [first]))
        context.instance_variable_set(:@event_logger, logger)
        expect { Timeout.timeout(0.05, Timeout::Error) { context.close } }.to raise_error(Timeout::Error)
        expect(sent.length).to eq(1)
        expect(context.closed?).to be(false)
        # close drops a rejected first request, as it keeps an accepted one dequeued.
        expect(context.pending_count).to eq(1)
      end
    end

    it "propagates a caller Timeout from the logger of a rejected split publish" do
      sent = []
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, _data|
        sleep 0.5 if type == ContextEventLogger::EVENT_TYPE::ERROR
      end
      context = split_publish_context(recording_publisher(sent, [OpenStruct.new(success?: false, status: 503)]))
      context.instance_variable_set(:@event_logger, logger)
      expect { Timeout.timeout(0.05, Timeout::Error) { context.publish } }.to raise_error(Timeout::Error)
      expect(sent.length).to eq(1)
      expect(context.pending_count).to eq(2)
    end

    it "propagates a caller Timeout from checking a split batch's cluster" do
      deadline = Class.new(Timeout::Error)
      sent = []
      armed = false
      blocking = Class.new(String) do
        define_method(:to_s) do
          sleep 0.5 if armed
          "zone"
        end
      end.new("zone")
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: recording_publisher(sent, [OpenStruct.new(success?: true)]))
      clock.now = ANCHOR + 10
      context.set_attribute("region", { "city" => +"Lisboa", blocking => +"pro" })
      context.treatment("exp_sb")
      context.set_attribute("region", { "city" => +"Faro" })
      context.track("goal")
      armed = true
      expect { Timeout.timeout(0.05, deadline) { context.publish } }.to raise_error(deadline)
      expect(sent).to be_empty
      expect(context.pending_count).to eq(2)
    end

    it "propagates a caller Timeout subclass during a split delivery notification" do
      deadline = Class.new(Timeout::Error)
      sent = []
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, _data|
        sleep 0.5 if type == ContextEventLogger::EVENT_TYPE::PUBLISH
      end
      response = OpenStruct.new(success?: true)
      context = split_publish_context(recording_publisher(sent, [response]))
      context.instance_variable_set(:@event_logger, logger)
      expect { Timeout.timeout(0.05, deadline) { context.publish } }.to raise_error(deadline)
      expect(sent.length).to eq(1)
      expect(context.pending_count).to eq(1)
    end

    # A key whose to_s names another key's Ruby text doesn't merge with it: the cluster served and the
    # body published are the ones the caller's attribute serializes.
    it "keeps distinct JSON keys distinct when keys' to_s differs from their text" do
      bodies = []
      raw_bodies = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" },
                                           switchbackClusterValues: ["Lisboa"])],
                               attributes: {}, publisher: json_publisher(bodies, raw_bodies))
      clock.now = ANCHOR + 10
      internal = Class.new(String) { define_method(:to_s) { "city" } }.new("internal")
      other = Class.new(String) do
        define_method(:to_s) { "internal" }
        define_method(:dup) { raise "no dup" }
      end.new("other")
      region = { internal => +"Lisboa", other => +"Porto" }
      expect(JSON.parse(region.to_json)).to eq("city" => "Lisboa", "internal" => "Porto")
      context.set_attribute("region", region)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
      context.publish
      expect(bodies.length).to eq(1)
      expect(bodies[0]["attributes"].find { |a| a["name"] == "region" }["value"])
        .to eq("city" => "Lisboa", "internal" => "Porto")
    end
    {
      "hash and eql? are by identity" => lambda do |key|
        { key.call("x", "zone") => +"Porto", key.call("x", "city") => +"Lisboa" }
      end,
      "== is always true" => lambda do |key|
        { key.call("x", "city") => +"Lisboa" }
      end
    }.each do |label, build|
      it "publishes the original fields and cluster for keys whose #{label}" do
        bodies = []
        context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                                 attributes: {}, publisher: json_publisher(bodies))
        clock.now = ANCHOR + 10
        key = lambda do |text, json|
          Class.new(String) do
            define_method(:to_s) { json }
            define_method(:hash) { object_id }
            define_method(:eql?) { |other| equal?(other) }
            define_method(:==) { |_other| true }
          end.new(text)
        end
        region = build.call(key)
        published = JSON.parse(region.to_json)
        expect(published["city"]).to eq("Lisboa")
        context.set_attribute("region", region)
        expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
        expect(context.pending_count).to eq(1)
        context.publish
        expect(bodies[0]["attributes"].find { |a| a["name"] == "region" }["value"]).to eq(published)
      end
    end

    it "keeps a custom Hash serializer's ordinary lookup with identity-compared keys" do
      region_class = Class.new(Hash) do
        # A freshly allocated key each call, so the lookup can't succeed by identity.
        define_method(:to_json) { |_opts = nil| { "city" => self[String.new("city")] }.to_json }
      end
      key = Class.new(String) do
        define_method(:hash) { object_id }
        define_method(:eql?) { |other| equal?(other) }
      end
      region = region_class.new
      region["city"] = +"Lisboa"
      region[key.new("same")] = +"Porto"
      region[key.new("same")] = +"Braga"
      bodies = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
      context.publish
      expect(bodies[0]["attributes"].find { |a| a["name"] == "region" }["value"]).to eq("city" => "Lisboa")
    end

    it "keeps a frozen plain key, so an identity serializer's lookup by it still finds its field" do
      city = "city"
      region_class = Class.new(Hash) do
        define_method(:to_json) { |_opts = nil| { "city" => self[city] }.to_json }
      end
      region = region_class.new.compare_by_identity
      region[city] = +"Lisboa"
      region[Class.new(String).new("other")] = +"Porto"
      bodies = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
      context.publish
      expect(bodies[0]["attributes"].find { |a| a["name"] == "region" }["value"]).to eq("city" => "Lisboa")
    end

    it "keeps saved fields when the caller later changes a source key's comparison state" do
      token = Struct.new(:value).new(1)
      key_class = Class.new(String) do
        attr_accessor :wire, :token

        define_method(:to_s) { wire }
        define_method(:eql?) { |other| other.instance_of?(self.class) && self.token.value == other.token.value }
      end
      make = lambda do |wire, own|
        key = key_class.new("same")
        key.wire = wire
        key.token = own
        key
      end
      region = { "city" => +"Lisboa" }
      region[make.call("town", token)] = +"Faro"
      region[make.call("district", Struct.new(:value).new(2))] = +"Braga"
      bodies = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(JSON.parse(region.to_json)).to eq("city" => "Lisboa", "town" => "Faro", "district" => "Braga")
      token.value = 2
      context.set_attribute("region", { "city" => +"Faro" })
      context.track("goal")
      context.publish
      exposure_body = bodies.find { |body| body["exposures"] }
      expect(exposure_body["attributes"].find { |a| a["name"] == "region" }["value"])
        .to eq("city" => "Lisboa", "town" => "Faro", "district" => "Braga")
    end

    # The value's custom JSON fails once while it is rendered for the request, so the check reads the
    # caller's object itself, and the caller's deadline lands in that read.
    it "propagates a caller Timeout from the attribution check and sends nothing" do
      deadline = Class.new(Timeout::Error)
      calls = nil
      region = Object.new
      region.define_singleton_method(:to_json) do |*|
        unless calls.nil?
          calls += 1
          raise "render failed" if calls == 1

          sleep 0.5
        end
        '{"city":"Lisboa"}'
      end
      sent = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: recording_publisher(sent, [OpenStruct.new(success?: true)]))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      context.track("goal")
      calls = 0
      expect { Timeout.timeout(0.05, deadline) { context.publish } }.to raise_error(deadline)
      expect(sent).to be_empty
      expect(context.pending_count).to eq(2)
    end

    it "propagates a caller Timeout from a cluster name's JSON" do
      deadline = Class.new(Timeout::Error)
      name = Class.new(String) { define_method(:to_json) { |*| raise deadline } }.new("city")
      expect { context_for_copy.send(:cluster_name, name) }.to raise_error(deadline)
    end

    # A non-cluster attribute keeps its own keys, so a serializer reading by them finds them as set.
    [
      ["a key whose to_s differs from its text", false],
      ["a mutable plain key in an identity Hash", true]
    ].each do |label, identity|
      it "publishes a non-cluster attribute's custom JSON that reads by #{label}" do
        key = identity ? +"a" : Class.new(String) { define_method(:to_s) { "city" } }.new("a")
        meta = Class.new(Hash) { define_method(:to_json) { |*args| { "x" => self[key] }.to_json(*args) } }.new
        meta.compare_by_identity if identity
        meta[key] = +"v"
        expect(meta.to_json).to eq('{"x":"v"}')
        bodies = []
        context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
        clock.now = ANCHOR + 10
        context.set_attribute("city", +"Lisboa")
        context.set_attribute("meta", meta)
        context.treatment("exp_sb")
        context.publish
        expect(bodies[0]["attributes"].find { |a| a["name"] == "meta" }["value"]).to eq("x" => "v")
      end
    end

    it "keeps the caller's keys for a non-cluster custom-JSON container nested in a Hash or an Array" do
      key = Class.new(String) { define_method(:to_s) { "city" } }.new("a")
      inner = Class.new(Hash) { define_method(:to_json) { |*args| { "x" => self[key] }.to_json(*args) } }.new
      inner[key] = +"v"
      [{ "outer" => inner }, [inner]].each do |meta|
        bodies = []
        context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
        clock.now = ANCHOR + 10
        context.set_attribute("city", +"Lisboa")
        context.set_attribute("meta", meta)
        context.treatment("exp_sb")
        context.publish
        expect(bodies[0]["attributes"].find { |a| a["name"] == "meta" }["value"]).to eq(JSON.parse(meta.to_json))
      end
    end

    # A publisher (not a configured serializer: see the real-Client examples) receives the typed object.
    it "hands a publisher a non-cluster typed container as the caller set it" do
      stamped = Class.new(Hash) do
        attr_accessor :timestamp

        define_method(:to_json) { |*args| { "epochMs" => timestamp }.to_json(*args) }
      end
      meta = stamped.new
      meta["kind"] = +"signup"
      meta.timestamp = 1_700_000_000_000
      serialized = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        serialized << event.attributes.find { |a| a.name == "meta" }.value.timestamp
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("meta", meta)
      context.track("goal")
      context.publish
      expect(serialized).to eq([1_700_000_000_000])
      expect(context.pending_count).to eq(0)
    end

    it "preserves a per-instance custom JSON value in a non-cluster attribute" do
      raw = Class.new(Hash) do
        attr_accessor :timestamp
        define_method(:to_json) { |*| '{"kind":"sanitized"}' }
      end.new({ "kind" => "raw" })
      raw.timestamp = 42
      nested = Class.new(Hash) do
        attr_accessor :timestamp
        define_method(:to_json) { |*| '{"nested":"sanitized"}' }
      end.new({ "nested" => "raw" })
      nested.timestamp = 43
      seen = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        seen << [event.attributes.find { |a| a.name == "meta" }.value,
                 event.attributes.find { |a| a.name == "nested_meta" }.value.first]
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      context.set_attribute("meta", raw)
      context.set_attribute("nested_meta", [nested])
      context.treatment("exp_sb")
      context.track("goal")
      context.publish
      expect(seen.length).to eq(1)
      expect(seen[0][0]).to equal(raw)
      expect(seen[0][1]).to equal(nested)
      expect(seen[0][0].timestamp).to eq(42)
      expect(seen[0][1].timestamp).to eq(43)
    end

    # A real Client with a configured serializer: the regressions below go through Client#publish, so a
    # bypass of the configured serializer, or a request that hands it the wrong objects, fails them.
    def configured_client_publisher(serializer, puts)
      http = Object.new
      http.define_singleton_method(:put) do |_url, _query, _headers, body|
        puts << body
        DefaultHttpClient.default_response(200, "OK", "application/json", "{}")
      end
      config = ClientConfig.create
      config.endpoint = "https://localhost/v1"
      config.api_key = "test-api-key"
      config.application = "website"
      config.environment = "dev"
      config.context_event_serializer = serializer
      DefaultContextEventHandler.new(Client.create(config, http))
    end

    # Writes each row whose value has a typed timestamp as configuredEpochMs, and every key's wire text.
    def stamping_serializer(edit = nil)
      serializer = Object.new
      serializer.define_singleton_method(:serialize) do |event|
        edit&.call(event)
        rows = event.attributes.map do |a|
          value = a.value.respond_to?(:timestamp) ? { "configuredEpochMs" => a.value.timestamp } : a.value
          { "name" => a.name.to_s, "value" => value }
        end
        JSON.generate("goals" => event.goals&.map(&:name), "exposures" => event.exposures&.map(&:name),
                      "attributes" => rows)
      end
      serializer
    end

    def stamped_region(timestamp)
      region = Class.new(Hash) do
        attr_accessor :timestamp

        define_method(:to_json) { |*args| { "city" => self["city"] }.to_json(*args) }
      end.new
      region["city"] = +"Lisboa"
      region.timestamp = timestamp
      region
    end

    it "hands a configured serializer a non-cluster typed container through a real Client" do
      puts = []
      context = create_context([switchback], attributes: {},
                                             publisher: configured_client_publisher(stamping_serializer, puts))
      clock.now = ANCHOR + 10
      context.set_attribute("meta", stamped_region(1_700_000_000_000))
      context.track("goal")
      context.publish
      meta = JSON.parse(puts.last)["attributes"].find { |a| a["name"] == "meta" }["value"]
      expect(meta).to eq("configuredEpochMs" => 1_700_000_000_000)
      expect(context.pending_count).to eq(0)
    end

    it "hands a configured serializer an unchecked installed root's typed value in a split publish" do
      puts = []
      context = create_context([switchback, switchback(2, "exp_region", "region/city")], attributes: {},
                               publisher: configured_client_publisher(stamping_serializer, puts))
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      context.set_attribute("region", stamped_region(42))
      context.treatment("exp_sb")
      context.set_attribute("city", +"Faro")
      context.track("goal")
      expect { context.publish }.not_to raise_error
      expect(puts.length).to eq(2)
      puts.each do |body|
        region = JSON.parse(body)["attributes"].find { |a| a["name"] == "region" }["value"]
        expect(region).to eq("configuredEpochMs" => 42)
      end
      expect(context.pending_count).to eq(0)
    end

    it "keeps an installed root Array's per-instance JSON on a goal-only publish" do
      city = [+"raw"]
      city.define_singleton_method(:to_json) { |*| '"Lisboa"' }
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("city", city)
      context.track("goal")
      context.publish
      expect(bodies[0]["attributes"].find { |a| a["name"] == "city" }["value"]).to eq("Lisboa")
    end

    it "keeps a custom-JSON installed root's own keys on a goal-only publish" do
      key = Class.new(String) { define_method(:to_s) { "city" } }.new("internal")
      region = Class.new(Hash) { define_method(:to_json) { |*args| { "city" => fetch(key) }.to_json(*args) } }.new
      region[key] = +"Lisboa"
      raw_bodies = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: json_publisher([], raw_bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      context.track("goal")
      expect { context.publish }.not_to raise_error
      expect(raw_bodies.last).to include('"value":{"city":"Lisboa"}')
    end

    # A custom-JSON installed root whose serializer writes key.to_s publishes the same field as the
    # original, in a goal-only request and in a split request that doesn't check it.
    [["goal-only", false], ["split, installed but unchecked", true]].each do |label, split|
      it "keeps a custom-JSON installed root's key.to_s fields (#{label})" do
        key = Class.new(String) { define_method(:to_s) { "city" } }.new("internal")
        region = {}
        region.define_singleton_method(:to_json) { |*| transform_keys(&:to_s).to_json }
        region[key] = +"Lisboa"
        expect(region.to_json).to eq('{"city":"Lisboa"}')
        raw_bodies = []
        context = create_context([switchback, switchback(2, "exp_region", "region/city")], attributes: {},
                                 publisher: json_publisher([], raw_bodies))
        clock.now = ANCHOR + 10
        context.set_attribute("city", +"Lisboa")
        context.set_attribute("region", region)
        if split
          context.treatment("exp_sb")
          context.set_attribute("city", +"Faro")
        end
        context.track("goal")
        context.publish
        expect(raw_bodies.length).to eq(split ? 2 : 1)
        raw_bodies.each { |body| expect(body).to include('"name":"region","value":{"city":"Lisboa"}') }
      end
    end

    it "hands a configured serializer a typed value nested in a non-cluster Hash as the caller's object" do
      typed = stamped_region(7)
      seen = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        seen << event.attributes.find { |a| a.name == "meta" }.value["inner"]
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("meta", { "inner" => typed, "sibling" => +"x" })
      context.track("goal")
      context.publish
      expect(seen.length).to eq(1)
      expect(seen[0]).to equal(typed)
      expect(seen[0].timestamp).to eq(7)
    end

    it "hands a configured serializer a goal-only installed root's typed value through a real Client" do
      puts = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: configured_client_publisher(stamping_serializer, puts))
      clock.now = ANCHOR + 10
      context.set_attribute("region", stamped_region(42))
      context.track("goal")
      context.publish
      region = JSON.parse(puts.last)["attributes"].find { |a| a["name"] == "region" }["value"]
      expect(region).to eq("configuredEpochMs" => 42)
    end

    # An installed root is published as set: fields its keys' own comparison keeps apart, and a hook
    # from a module the value was extended with, through a real Client on a goal-only close.
    it "keeps distinct custom-JSON fields whose keys share their own text" do
      key_class = Class.new(String) do
        attr_accessor :wire

        define_method(:to_s) { wire }
        define_method(:hash) { wire.hash }
        define_method(:eql?) { |other| other.respond_to?(:wire) && other.wire == wire }
      end
      city = key_class.new("internal")
      city.wire = "city"
      town = key_class.new("internal")
      town.wire = "town"
      region = { city => +"Lisboa", town => +"Faro" }
      region.define_singleton_method(:to_json) { |*args| transform_keys(&:to_s).to_json(*args) }
      expect(region.to_json).to eq('{"city":"Lisboa","town":"Faro"}')
      puts = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: configured_client_publisher(DefaultContextEventSerializer.new, puts))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      context.track("goal")
      context.close
      sent = JSON.parse(puts.last)["attributes"].find { |a| a["name"] == "region" }["value"]
      expect(sent).to eq("city" => "Lisboa", "town" => "Faro")
      expect(context.closed?).to be(true)
    end

    it "keeps an installed root's to_json from a module it was extended with" do
      region = { "city" => +"raw" }
      region.extend(Module.new { define_method(:to_json) { |*args| { "city" => "Lisboa" }.to_json(*args) } })
      puts = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: configured_client_publisher(DefaultContextEventSerializer.new, puts))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      context.track("goal")
      context.close
      sent = JSON.parse(puts.last)["attributes"].find { |a| a["name"] == "region" }["value"]
      expect(sent).to eq("city" => "Lisboa")
      expect(context.closed?).to be(true)
    end

    # A custom-JSON root's serializer looking a key up by an equal copy, or filtering by plain text, still
    # finds it.
    [
      ["looks keys up by an equal copy", ->(h) { h.keys.to_h { |key| [key.to_s, h.fetch(key.dup, nil)] } }],
      ["filters keys by plain text", ->(h) { h.slice(*(h.keys & ["city"])).transform_keys(&:to_s) }]
    ].each do |label, writer|
      it "keeps a custom-JSON root's field when its serializer #{label}" do
        region = { Class.new(String).new("city") => +"Lisboa" }
        region.define_singleton_method(:to_json) { |*args| writer.call(self).to_json(*args) }
        expect(region.to_json).to eq('{"city":"Lisboa"}')
        puts = []
        context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                                 attributes: {}, publisher: configured_client_publisher(DefaultContextEventSerializer.new, puts))
        clock.now = ANCHOR + 10
        context.set_attribute("region", region)
        context.track("goal")
        context.close
        sent = JSON.parse(puts.last)["attributes"].find { |a| a["name"] == "region" }["value"]
        expect(sent).to eq("city" => "Lisboa")
        expect(context.closed?).to be(true)
      end
    end

    # Custom attribute objects are published as set (as in 1.4.0, Java and JS), so each request
    # carries what the caller's own serializer writes.
    it "keeps a custom-JSON root's serializer recovery when its key's comparison raises" do
      key = Class.new(String) do
        define_method(:eql?) { |other| other.instance_of?(String) ? raise(ArgumentError, "incomparable") : super(other) }
      end.new("city")
      region = { key => +"Lisboa" }
      region.define_singleton_method(:to_json) do |*args|
        (keys & ["city"]).empty? ? {}.to_json(*args) : { "city" => "matched" }.to_json(*args)
      rescue ArgumentError
        { "city" => "fallback" }.to_json(*args)
      end
      expect(region.to_json).to eq('{"city":"fallback"}')
      expect(send_goal_only_region(region)).to eq("city" => "fallback")
    end

    # Two keys of the same text that their class keeps apart (here by a tag) stay two entries.
    it "keeps custom-JSON entries whose keys share both texts but compare apart" do
      key_class = Class.new(String) do
        attr_accessor :tag

        define_method(:hash) { tag.hash }
        define_method(:eql?) { |other| other.respond_to?(:tag) && other.tag == tag }
      end
      primary = key_class.new("city")
      primary.tag = +"primary"
      fallback = key_class.new("city")
      fallback.tag = +"fallback"
      region = { primary => +"Lisboa", fallback => +"Faro" }
      region.define_singleton_method(:to_json) do |*args|
        first, *rest = values
        { "city" => first, "fallbacks" => rest }.to_json(*args)
      end
      expect(region.to_json).to eq('{"city":"Lisboa","fallbacks":["Faro"]}')
      expect(send_goal_only_region(region)).to eq("city" => "Lisboa", "fallbacks" => ["Faro"])
    end

    # A module the class includes and the object also prepends runs twice through super.
    it "keeps an object's to_json chain when it prepends a module its class includes" do
      decorator = Module.new do
        define_method(:to_json) { |*args| JSON.parse(super(*args)).transform_values { |v| "#{v}!" }.to_json }
      end
      region = Class.new(Hash) { include decorator }.new
      region["city"] = +"Lisboa"
      region.singleton_class.prepend(decorator)
      expect(region.to_json).to eq('{"city":"Lisboa!!"}')
      expect(send_goal_only_region(region)).to eq("city" => "Lisboa!!")
    end

    # A goal-only close through a real Client, returning the region value it sent.
    def send_goal_only_region(region)
      puts = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: configured_client_publisher(DefaultContextEventSerializer.new, puts))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      context.track("goal")
      context.close
      expect(context.closed?).to be(true)
      JSON.parse(puts.last)["attributes"].find { |a| a["name"] == "region" }["value"]
    end

    it "keeps an object's prepended to_json when its class also includes that module" do
      hook = Module.new { define_method(:to_json) { |*args| { "city" => "Lisboa" }.to_json(*args) } }
      region = Class.new(Hash) do
        include hook
        define_method(:to_json) { |*args| { "city" => "Faro" }.to_json(*args) }
      end.new
      region["city"] = +"raw"
      region.singleton_class.prepend(hook)
      expect(region.to_json).to eq('{"city":"Lisboa"}')
      puts = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: configured_client_publisher(DefaultContextEventSerializer.new, puts))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      context.track("goal")
      context.close
      sent = JSON.parse(puts.last)["attributes"].find { |a| a["name"] == "region" }["value"]
      expect(sent).to eq("city" => "Lisboa")
      expect(context.closed?).to be(true)
    end

    # A response whose capability lookup raises, or is cut off by a caller deadline, is unclassified:
    # close keeps its events queued, and a retry sends them.
    [["raises", false], ["is interrupted by a caller deadline", true]].each do |label, deadline|
      it "keeps a request queued when the response's capability lookup #{label}" do
        lookups = 0
        response = Object.new
        response.define_singleton_method(:respond_to_missing?) do |name, include_private = false|
          lookups += 1
          if name == :exception && lookups == 1
            deadline ? sleep(0.5) : raise("lookup failed")
          end
          name == :success? || super(name, include_private)
        end
        response.define_singleton_method(:method_missing) do |name, *args|
          name == :success? ? false : super(name, *args)
        end
        sent = []
        context = split_publish_context(recording_publisher(sent, [response, OpenStruct.new(success?: true)]))
        if deadline
          expect { Timeout.timeout(0.05, Class.new(Timeout::Error)) { context.close } }.to raise_error(Timeout::Error)
        else
          expect { context.close }.to raise_error(RuntimeError, "lookup failed")
        end
        expect(context.pending_count).to eq(2)
        context.close
        expect(sent.length).to eq(3)
        expect(context.closed?).to be(true)
      end
    end

    it "queries a response's success? capability once per classification" do
      asked = 0
      checks = 0
      response = Object.new
      response.define_singleton_method(:respond_to_missing?) do |name, include_private = false|
        next super(name, include_private) unless name == :success?

        asked += 1
        asked == 1
      end
      response.define_singleton_method(:method_missing) do |name, *args|
        next super(name, *args) unless name == :success?

        checks += 1
        false
      end
      sent = []
      context = split_publish_context(recording_publisher(sent, [response]))
      context.publish
      expect([asked, checks]).to eq([1, 1])
      expect(sent.length).to eq(1)
      expect(context.pending_count).to eq(2)
    end

    it "propagates a caller Timeout from a raised split publish failure logger" do
      deadline = Class.new(Timeout::Error)
      sent = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) { |_c, _e| sent << true; raise IOError, "broken" }
      logger = Object.new
      logger.define_singleton_method(:handle_event) { |_type, _data| sleep 0.5 }
      context = split_publish_context(publisher)
      context.instance_variable_set(:@event_logger, logger)
      expect { Timeout.timeout(0.05, deadline) { context.publish } }.to raise_error(deadline)
      expect(sent.length).to eq(1)
      expect(context.pending_count).to eq(2)
    end

    it "keeps the cluster the original JSON's last value names when key types share a name" do
      key = Class.new(String) { define_method(:to_s) { "city" } }.new("internal")
      region = { "city" => +"Porto" }
      region[:city] = +"Faro"
      region[key] = +"Lisboa"
      expect(JSON.parse(region.to_json)).to eq("city" => "Lisboa")
      bodies = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" },
                                           switchbackClusterValues: ["Lisboa"])],
                               attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
      context.track("goal")
      context.publish
      expect(JSON.parse(bodies[0]["attributes"].find { |a| a["name"] == "region" }["value"].to_json))
        .to eq("city" => "Lisboa")
    end

    # A cluster source's custom JSON is rendered for the check, and its numbers keep their text: a
    # high-precision decimal isn't rounded and an out-of-range one doesn't fail the request.
    it "keeps a rendered cluster source's numbers as its serializer wrote them" do
      region = Object.new
      region.define_singleton_method(:to_json) do |*|
        '{"city":"Lisboa","precise":0.123456789012345678901,"huge":1e400,"plain":2.5}'
      end
      raw_bodies = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: json_publisher([], raw_bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      context.set_attribute("region", { "city" => +"Faro" })
      context.track("goal")
      expect { context.publish }.not_to raise_error
      exposure_body = raw_bodies.find { |body| body.include?('"exposures"') }
      expect(exposure_body).to include('"precise":0.123456789012345678901', '"huge":1e400', '"plain":2.5')
      expect(context.pending_count).to eq(0)
    end

    it "publishes a non-cluster custom JSON's numbers as its serializer wrote them" do
      meta = Class.new(Hash) { define_method(:to_json) { |*| '{"number":0.123456789012345678901,"huge":1e400}' } }.new
      raw_bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher([], raw_bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("meta", meta)
      context.track("goal")
      expect { context.publish }.not_to raise_error
      expect(raw_bodies.last).to include('"number":0.123456789012345678901', '"huge":1e400')
    end

    ["1e400000", "1e-40000000"].each do |text|
      it "keeps an extreme exponent's text (#{text})" do
        value = Object.new
        value.define_singleton_method(:to_json) { |*| text }
        rendered = Timeout.timeout(5) { Absmartly::Switchback.attribute_json(value) }
        expect(JSON.generate([rendered])).to eq("[#{text}]")
      end
    end

    # A finite number past the exponent bound keeps its text without being built as a Rational.
    it "never builds an exact value past the exponent bound" do
      allow(Kernel).to receive(:Rational).and_call_original
      value = Object.new
      value.define_singleton_method(:to_json) { |*| "[2.5,1e-401]" }
      expect(JSON.generate(Absmartly::Switchback.attribute_json(value))).to eq("[2.5,1e-401]")
      expect(Kernel).not_to have_received(:Rational).with("1e-401")
    end

    it "hands a publisher a non-cluster Time attribute as the caller set it" do
      signup = Time.at(1_700_000_000).utc
      received = []
      history = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        received << event.attributes.find { |a| a.name == "signup" }&.value
        history << event.attributes.find { |a| a.name == "history" }&.value
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      context.set_attribute("signup", signup)
      context.set_attribute("history", [signup])
      context.treatment("exp_sb")
      context.track("goal")
      context.publish
      expect(received).to eq([signup])
      expect(received[0]).to be_a(Time)
      expect(history).to eq([[signup]])
    end

    it "keeps later switchback exposures' serving unit independent of earlier publisher edits" do
      units = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        event.exposures&.each do |e|
          units << e.unit.dup
          e.unit.replace("changed") unless e.unit.frozen?
        end
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      context.treatment("exp_sb")
      clock.now = ANCHOR + HOUR + 10
      context.set_attribute("city", "Faro")
      context.treatment("exp_sb")
      context.set_attribute("city", "Porto")
      context.publish
      expect(units).to eq([UNIT_TYPE, UNIT_TYPE])
    end

    it "keeps an overridden switchback's exposure unit independent of earlier publisher edits" do
      units = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        event.exposures&.each do |e|
          units << e.unit.dup
          e.unit.replace("changed") unless e.unit.frozen?
        end
        OpenStruct.new(success?: true)
      end
      context = build_context(data_of([switchback]), units: { UNIT_TYPE => UID }, attributes: { "city" => "Lisboa" },
                                                     provider: provider, publisher: publisher, overrides: { "exp_sb" => 1 })
      clock.now = ANCHOR + 10
      context.treatment("exp_sb")
      context.publish
      clock.now = ANCHOR + HOUR + 10
      context.treatment("exp_sb")
      context.publish
      expect(units).to eq([UNIT_TYPE, UNIT_TYPE])
    end

    it "serves a switchback whose name contains the key separator as an ordinary-named one" do
      published = ["exp_sb", "exp\u001fsb"].map do |name|
        publisher = SwitchbackSpecSupport::Publisher.new
        context = create_context([switchback(1, name)], publisher: publisher)
        clock.now = ANCHOR - 10
        reads = [Timeout.timeout(2) { context.treatment(name) }, Timeout.timeout(2) { context.treatment(name) }]
        clock.now = ANCHOR + 10
        reads << Timeout.timeout(2) { context.treatment(name) } << Timeout.timeout(2) { context.treatment(name) }
        context.publish
        [reads, publisher.events.flat_map { |e| (e.exposures || []).map { |x| [x.variant, x.exposed_at] } }]
      end
      expect(published[1]).to eq(published[0])
      expect(published[0][1].length).to eq(1)
    end

    it "keeps a live switchback period slot when an unknown name matching its key is looked up" do
      publisher = SwitchbackSpecSupport::Publisher.new
      context = create_context([switchback], publisher: publisher)
      clock.now = ANCHOR + 10
      context.treatment("exp_sb")
      expect(context.peek_treatment("exp_sb\u001f0")).to eq(0)
      # An unknown name exposes control once, as in 1.4.0; the period slot is untouched.
      expect(context.treatment("exp_sb\u001f0")).to eq(0)
      context.treatment("exp_sb")
      context.publish
      names = publisher.events.flat_map { |e| (e.exposures || []).map(&:name) }
      expect(names.sort).to eq(["exp_sb", "exp_sb\u001f0"])
    end

    # An ordinary exposure keeps the name it was read with, as in 1.4.0: a custom publisher may edit it.
    it "lets a publisher edit an ordinary exposure's name, as in 1.4.0" do
      names = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        event.exposures&.each do |e|
          e.name.prepend("web_")
          names << e.name.dup
        end
        OpenStruct.new(success?: true)
      end
      exposures = []
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, data|
        exposures << data if type == ContextEventLogger::EVENT_TYPE::EXPOSURE
      end
      context = create_context([unit_experiment(2, "exp_unit")], publisher: publisher)
      context.instance_variable_set(:@event_logger, logger)
      name = +"exp_unit"
      context.treatment(name)
      # The logger gets the caller's own String, as in 1.4.0.
      expect(exposures.map(&:name).first).to equal(name)
      context.publish
      expect(names).to eq(["web_exp_unit"])
      expect(context.pending_count).to eq(0)
    end

    # A first ordinary exposure takes two deferred-interrupt steps, as in 1.4.0: the claim, then the
    # commit, which also releases the claim (not a third masked step in the ensure).
    it "commits and releases a first ordinary exposure in one masked step after its claim" do
      context = create_context([unit_experiment(2, "exp_unit")])
      context.peek_treatment("exp_unit")
      masks = 0
      allow(Thread).to receive(:handle_interrupt).and_wrap_original do |original, *args, &block|
        masks += 1
        original.call(*args, &block)
      end
      context.treatment("exp_unit")
      expect(masks).to eq(2)
    end

    # Each exposure's name is the SDK's own: request 1's publisher renaming it changes neither request 2
    # nor the caller's String.
    it "keeps exposure names independent across planned requests" do
      names = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        names << event.exposures.map { |e| e.name.dup } if event.exposures
        event.exposures&.each { |e| e.name.replace("renamed") unless e.name.frozen? }
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback, switchback(2, "exp_two")], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      first = +"exp_sb"
      context.treatment(first)
      context.set_attribute("city", "Faro")
      context.treatment(+"exp_two")
      context.publish
      expect(names.flatten.sort).to eq(%w[exp_sb exp_two])
      expect(first).to eq("exp_sb")
    end

    it "rechecks the wire name of the superseded row before reusing it for another experiment" do
      wire_name = Class.new(String) do
        attr_accessor :published_name

        def to_json(*args)
          published_name.to_json(*args)
        end
      end
      old_name = wire_name.new("city")
      old_name.published_name = "city"
      context = create_context([switchback, switchback(2, "exp_region", "region", fullOnVariant: 1)], attributes: {})
      context.set_attribute(old_name, "Lisboa")
      clock.now += 1
      context.set_attribute("city", "Faro")
      context.peek_treatment("exp_sb")

      old_name.published_name = "region"
      clock.now += HOUR
      expect(context.treatment("exp_region")).to eq(1)
      expect(context.pending_count).to eq(1)
    end

    # An exposure the batch would credit to another cluster goes in a request of its own, after the
    # goal's request.
    def split_publish_context(publisher)
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      context.treatment("exp_sb")
      context.set_attribute("city", "Faro")
      context.track("goal")
      context
    end

    # A clock that reads the context it stamps must not recurse when the payload has a switchback.
    it "lets a clock read an ordinary experiment's treatment next to a switchback" do
      context = nil
      depth = 0
      reentrant = Object.new
      reentrant.define_singleton_method(:call) do
        depth += 1
        raise "clock re-entered #{depth} times" if depth > 5

        begin
          context.treatment("exp_unit") unless context.nil?
          ANCHOR + 10
        ensure
          depth -= 1
        end
      end
      config = ContextConfig.create
      config.set_units(UNIT_TYPE => UID)
      context = Context.create(reentrant, config, ready(data_of([switchback, unit_experiment(2, "exp_unit")])), nil,
                               SwitchbackSpecSupport::Publisher.new, nil, DefaultVariableParser.new,
                               AudienceMatcher.new(DefaultAudienceDeserializer.new))
      expect { context.treatment("exp_unit") }.not_to raise_error
      expect(context.pending_count).to eq(1)
    end

    # A clock that reads the same switchback it is timing must not recurse: the nested read (made
    # while this context's clock reading is in progress on this thread) serves control, or the
    # default value, without an exposure, and the outer read is resolved and exposed once.
    %i[treatment peek_treatment variable_value].each do |api|
      it "does not recurse when the clock reads the switchback with #{api}" do
        context = nil
        nested = []
        depth = 0
        reentrant = Object.new
        reentrant.define_singleton_method(:call) do
          depth += 1
          raise "clock re-entered #{depth} times" if depth > 5

          begin
            unless context.nil?
              nested << case api
                        when :treatment then context.treatment("exp_sb")
                        when :peek_treatment then context.peek_treatment("exp_sb")
                        else context.variable_value("sb.key", -1)
              end
            end
            ANCHOR + 10
          ensure
            depth -= 1
          end
        end
        variants = [{ name: "A", config: '{"sb.key":0}' }, { name: "B", config: '{"sb.key":1}' }]
        config = ContextConfig.create
        config.set_units(UNIT_TYPE => UID)
        config.set_attributes("city" => "Lisboa")
        context = Context.create(reentrant, config, ready(data_of([switchback(variants: variants)])), nil,
                                 SwitchbackSpecSupport::Publisher.new, nil, DefaultVariableParser.new,
                                 AudienceMatcher.new(DefaultAudienceDeserializer.new))
        outer = case api
                when :treatment then context.treatment("exp_sb")
                when :peek_treatment then context.peek_treatment("exp_sb")
                else context.variable_value("sb.key", -1)
        end
        expect(outer).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
        expect(nested).to eq([api == :variable_value ? -1 : 0])
        expect(context.pending_count).to eq(api == :peek_treatment ? 0 : 1)
        # Nothing of the guard is left on the thread.
        expect(Thread.current.keys.grep(/absmartly/).map { |k| Thread.current[k] }.compact).to eq([])
      end
    end

    %i[treatment peek_treatment variable_value].each do |api|
      [true, false].each do |primary_finishes_first|
        it "guards and cleans up overlapping #{api} readers (primary finishes first: #{primary_finishes_first})" do
          context = nil
          armed = false
          nested = []
          calls = Hash.new(0)
          depths = Hash.new(0)
          read = lambda do
            api == :variable_value ? context.variable_value("sb.key", -1) : context.public_send(api, "exp_sb")
          end
          reader_clock = Object.new
          reader_clock.define_singleton_method(:call) do
            if armed
              fiber = Fiber.current
              depths[fiber] += 1
              raise "clock recursively entered" if depths[fiber] > 1

              begin
                calls[fiber] += 1
                Fiber.yield(:clock)
                nested << read.call
              ensure
                depths[fiber] -= 1
              end
            end
            ANCHOR + 10
          end
          config = ContextConfig.create
          config.set_units(UNIT_TYPE => UID)
          config.set_attributes("city" => "Lisboa")
          variants = [{ name: "A", config: '{"sb.key":0}' }, { name: "B", config: '{"sb.key":1}' }]
          context = Context.create(reader_clock, config, ready(data_of([switchback(variants: variants)])), nil,
                                   SwitchbackSpecSupport::Publisher.new, nil, DefaultVariableParser.new,
                                   AudienceMatcher.new(DefaultAudienceDeserializer.new))
          primary = Fiber.new { read.call }
          secondary = Fiber.new { [read.call, read.call] }
          armed = true
          expect(primary.resume).to eq(:clock)
          expect(secondary.resume).to eq(:clock)
          primary.resume if primary_finishes_first
          # Secondary completes once, then starts another read in that same fiber.
          expect(secondary.resume).to eq(:clock)
          values = secondary.resume
          expect(values).to eq([draw("Lisboa", 0, SEED_HI, SEED_LO, 2)] * 2)
          expect(calls[secondary]).to eq(2)
          primary.resume unless primary_finishes_first
          expect(nested).to eq([api == :variable_value ? -1 : 0] * 3)
          expect(context.instance_variable_get(:@switchback_readers)).to be_empty
          expect(context.instance_variable_get(:@switchback_reader)).to be_nil
        end
      end
    end

    # The variable walk, too, reads the clock only once it reaches a switchback.
    it "lets a clock read an ordinary variable next to a switchback" do
      context = nil
      depth = 0
      reentrant = Object.new
      reentrant.define_singleton_method(:call) do
        depth += 1
        raise "clock re-entered #{depth} times" if depth > 5

        begin
          context.variable_value("unit.key", -1) unless context.nil?
          ANCHOR + 10
        ensure
          depth -= 1
        end
      end
      unit = unit_experiment(2, "exp_unit").merge(variants: [{ name: "A", config: '{"unit.key":0}' },
                                                              { name: "B", config: '{"unit.key":1}' }])
      config = ContextConfig.create
      config.set_units(UNIT_TYPE => UID)
      context = Context.create(reentrant, config, ready(data_of([switchback, unit])), nil,
                               SwitchbackSpecSupport::Publisher.new, nil, DefaultVariableParser.new,
                               AudienceMatcher.new(DefaultAudienceDeserializer.new))
      expect { context.variable_value("unit.key", -1) }.not_to raise_error
      expect(context.pending_count).to eq(1)
    end

    # Restarting the walk to take its clock reading is not an overtaken walk: two refreshes during
    # a switchback variable read still leave it a walk to finish.
    it "does not count the clock restart against the walk's attempts" do
      variant_config = [{ name: "A", config: '{"sb.key":0}' }, { name: "B", config: '{"sb.key":1}' }]
      context = create_context([switchback(variants: variant_config)])
      clock.now = ANCHOR + 10
      expected = context.peek_variable_value("sb.key", -1)
      # Each of the first two walks is overtaken by a refresh that lands after it read the state;
      # with the clock restart the third walk still runs.
      refreshes = 0
      allow(context).to receive(:variable_assignment).and_wrap_original do |original, *args|
        result = original.call(*args)
        if refreshes < 2 && !result.equal?(Context.const_get(:NEEDS_CLOCK))
          refreshes += 1
          refresh_to(context, [switchback(variants: variant_config)])
        end
        result
      end
      expect(context.variable_value("sb.key", -1)).to eq(expected)
      expect(refreshes).to eq(2)
    end

    # A direct queue_exposure call stamps its own reading, not the peek's.
    it "stamps a direct queue_exposure of a peeked slot with the call's own reading" do
      context = create_context([switchback])
      clock.now = ANCHOR + 9
      context.peek_treatment("exp_sb")
      peeked = context.send(:switchback_resolution_for_test, "exp_sb")
      clock.now = ANCHOR + 20
      context.queue_exposure(peeked)
      expect(published_exposures(context).map(&:exposed_at)).to eq([ANCHOR + 20])
    end

    # close drops only the rejected request's events; the separate switchback request it never
    # attempted is still sent before the context seals.
    it "keeps an unattempted switchback request when close's goal request is rejected" do
      attempts = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        attempts << event
        next OpenStruct.new(success?: false, status: 503) if event.goals&.any?

        OpenStruct.new(success?: true)
      end
      context = split_publish_context(publisher)
      context.close
      expect(attempts.map { |e| [e.goals&.length.to_i, e.exposures&.length.to_i] }).to eq([[1, 0], [0, 1]])
      expect(context.closed?).to be(true)
    end

    # The rejected request close dropped stays dropped when a later request raises, so a retry
    # never resends (and double counts) it; the drop is logged as an error.
    it "keeps close's dropped request dropped when a later request raises" do
      errors = []
      logger = Object.new
      logger.define_singleton_method(:handle_event) { |type, data| errors << data if type == ContextEventLogger::EVENT_TYPE::ERROR }
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        next OpenStruct.new(success?: false, status: 503) if event.goals&.any?

        raise "switchback request failed"
      end
      context = build_context(data_of([switchback]), units: { UNIT_TYPE => UID }, provider: provider,
                                                     publisher: publisher, logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      context.treatment("exp_sb")
      context.set_attribute("city", "Faro")
      context.track("goal")
      expect { context.close }.to raise_error("switchback request failed")
      expect(context.pending_count).to eq(1)
      expect(errors).to eq(["Publish failed (status=503)", "switchback request failed"])
    end

    # A split publish that a timeout cancels after its first request was accepted keeps that
    # request's events out of the queue; only the interrupted request is retried.
    it "does not resend an accepted request after a timeout cancels the next one" do
      sent = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        sent << [event.goals&.map(&:name), event.exposures&.map(&:name)]
        sleep 5 if sent.length == 2
        OpenStruct.new(success?: true)
      end
      context = split_publish_context(publisher)
      expect { Timeout.timeout(0.5) { context.publish } }.to raise_error(Timeout::Error)
      expect(context.pending_count).to eq(1)
      context.publish
      expect(sent.map(&:first).compact.flatten).to eq(["goal"])
      expect(context.pending_count).to eq(0)
    end

    # A custom audience matcher that publishes from inside an ordinary read (holding the assignment
    # lock) still publishes with a switchback exposure queued, as in 1.4.0.
    it "publishes from an audience matcher callback with a switchback exposure queued" do
      matcher = Class.new(AudienceMatcher) do
        attr_accessor :context

        def evaluate(audience, attributes)
          context&.publish
          super
        end
      end.new(DefaultAudienceDeserializer.new)
      unit = unit_experiment(2, "exp_unit").merge(audience: '{"filter":[{"value":true}]}')
      publisher = SwitchbackSpecSupport::Publisher.new
      context = build_context(data_of([switchback, unit]), units: { UNIT_TYPE => UID },
                                                           attributes: { "city" => "Lisboa" },
                                                           audience_matcher: matcher, publisher: publisher)
      clock.now = ANCHOR + 10
      context.treatment("exp_sb")
      matcher.context = context
      expect { context.treatment("exp_unit") }.not_to raise_error
      expect(publisher.events.flat_map { |e| e.exposures || [] }.map(&:name)).to include("exp_sb")
    end

    # The same across threads: one thread's publish and another thread's publishing matcher (inside
    # a read, holding the assignment lock) both finish, as in 1.4.0, with a switchback queued.
    it "does not deadlock a publish against another thread's publishing matcher" do
      inside = Queue.new
      go = Queue.new
      matcher = Class.new(AudienceMatcher) do
        attr_accessor :context, :inside, :go

        def evaluate(audience, attributes)
          unless context.nil?
            inside << true
            go.pop
            context.publish
          end
          super
        end
      end.new(DefaultAudienceDeserializer.new)
      matcher.inside = inside
      matcher.go = go
      unit = unit_experiment(2, "exp_unit").merge(audience: '{"filter":[{"value":true}]}')
      publisher = SwitchbackSpecSupport::Publisher.new
      context = build_context(data_of([switchback, unit]), units: { UNIT_TYPE => UID },
                                                           attributes: { "city" => "Lisboa" },
                                                           audience_matcher: matcher, publisher: publisher)
      clock.now = ANCHOR + 10
      context.treatment("exp_sb")
      context.set_attribute("city", "Faro") # forces a split publish, so the planner checks the batch
      context.track("goal")
      matcher.context = context
      reader = Thread.new { context.treatment("exp_unit") }
      Timeout.timeout(5) { inside.pop }
      planning = Queue.new
      proceed = Queue.new
      allow(context).to receive(:separate_switchback_exposures).and_wrap_original do |original, *args|
        if Thread.current[:publishing_probe]
          planning << true
          proceed.pop
        end
        original.call(*args)
      end
      flusher = Thread.new do
        Thread.current[:publishing_probe] = true
        context.publish
      end
      Timeout.timeout(5) { planning.pop }
      go << true
      proceed << true
      expect(reader.join(5)).not_to be_nil, "reader thread deadlocked"
      expect(flusher.join(5)).not_to be_nil, "publishing thread deadlocked"
      # Everything queued before the reads was published; the unit read's own exposure is queued
      # after its matcher published, as in 1.4.0.
      expect(publisher.events.flat_map { |e| (e.goals || []).map(&:name) }).to eq(["goal"])
      expect(publisher.events.flat_map { |e| (e.exposures || []).map(&:name) }).to eq(["exp_sb"])
      expect(context.pending_count).to eq(1)
    ensure
      [reader, flusher].compact.each { |t| t.kill if t.alive? }
    end

    # A Timeout that lands in the logger callback after a request was accepted keeps that request
    # out of the queue too.
    it "does not resend an accepted request after a timeout in the logger callback" do
      sent = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        sent << event.goals&.map(&:name)
        OpenStruct.new(success?: true)
      end
      slept = false
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, _data|
        if type == ContextEventLogger::EVENT_TYPE::PUBLISH && !slept
          slept = true
          sleep 5
        end
      end
      context = build_context(data_of([switchback]), units: { UNIT_TYPE => UID }, provider: provider,
                                                     publisher: publisher, logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      context.treatment("exp_sb")
      context.set_attribute("city", "Faro")
      context.track("goal")
      expect { Timeout.timeout(0.5) { context.publish } }.to raise_error(Timeout::Error)
      context.publish
      expect(sent.compact.flatten).to eq(["goal"])
      expect(context.pending_count).to eq(0)
    end

    # The guard is per context: a clock of one context that reads another context's switchback gets
    # that context's scheduled variant and exposure, not control.
    it "lets one context's clock read another context's switchback" do
      other = create_context([switchback])
      clock.now = ANCHOR + 10
      expected = other.peek_treatment("exp_sb")
      seen = []
      armed = false
      reader = Object.new
      reader.define_singleton_method(:call) do
        if armed
          armed = false
          seen << other.treatment("exp_sb")
        end
        ANCHOR + 10
      end
      config = ContextConfig.create
      config.set_units(UNIT_TYPE => UID)
      config.set_attributes("city" => "Lisboa")
      first = Context.create(reader, config, ready(data_of([switchback(2, "exp_mine")])), nil,
                             SwitchbackSpecSupport::Publisher.new, nil, DefaultVariableParser.new,
                             AudienceMatcher.new(DefaultAudienceDeserializer.new))
      # Armed only for first's switchback read, so other's read runs inside first's clock reading.
      armed = true
      first.treatment("exp_mine")
      expect(seen).to eq([expected])
      expect(other.pending_count).to eq(1)
    end

    # Two threads reading one context's clock at once each keep their own guard: a clock that
    # re-enters on either thread gets control, never a second clock read.
    it "keeps each thread's clock guard when two threads read at once" do
      context = nil
      armed = false
      gate = Queue.new
      waiting = Queue.new
      depths = Hash.new(0)
      lock = Mutex.new
      nested = Queue.new
      thread_clock = Object.new
      thread_clock.define_singleton_method(:call) do
        if armed
          key = Thread.current
          depth = lock.synchronize { depths[key] += 1 }
          raise "clock re-entered" if depth > 1

          begin
            waiting << true
            gate.pop
            nested << context.peek_treatment("exp_sb")
          ensure
            lock.synchronize { depths[key] -= 1 }
          end
        end
        ANCHOR + 10
      end
      config = ContextConfig.create
      config.set_units(UNIT_TYPE => UID)
      config.set_attributes("city" => "Lisboa")
      context = Context.create(thread_clock, config, ready(data_of([switchback])), nil,
                               SwitchbackSpecSupport::Publisher.new, nil, DefaultVariableParser.new,
                               AudienceMatcher.new(DefaultAudienceDeserializer.new))
      # Pause the first thread between the guard's re-entry check and its registration (the
      # `if reader.nil?` line), let the second thread go through, then resume the first. An
      # unsynchronized check-then-set lets both register as the primary reader there, so the first
      # one's re-entry is not recognised; a locked check-and-register holds the second thread
      # back until the first has registered.
      source = Context.instance_method(:switchback_reading).source_location.first
      gate_line = File.readlines(source).index { |l| l.strip == "if reader.nil?" } + 1
      paused = Queue.new
      resume = Queue.new
      first = nil
      trace = TracePoint.new(:line) do |tp|
        next unless tp.path == source && tp.lineno == gate_line && first.nil? && armed

        first = Thread.current
        paused << true
        resume.pop
      end
      trace.enable
      armed = true
      threads = [Thread.new { context.treatment("exp_sb") }]
      Timeout.timeout(5) { paused.pop }
      threads << Thread.new { context.treatment("exp_sb") }
      # Unsynchronized, the second thread reaches its clock; locked, it waits for the first.
      second_arrived = begin
        Timeout.timeout(1) { waiting.pop }
        true
      rescue Timeout::Error
        false
      end
      resume << true
      (second_arrived ? 1 : 2).times { Timeout.timeout(5) { waiting.pop } }
      trace.disable
      2.times { gate << true }
      values = threads.map { |t| t.join(5)&.value }
      expect(values).to eq([draw("Lisboa", 0, SEED_HI, SEED_LO, 2)] * 2)
      expect([nested.pop, nested.pop]).to eq([0, 0])
      expect(context.instance_variable_get(:@switchback_readers)).to be_empty
    ensure
      trace&.disable
      threads&.each { |t| t.kill if t.alive? }
    end

    # A timeout in the success callback of a single-request switchback publish keeps the accepted
    # request out of the queue: a retry sends nothing again.
    it "does not resend an accepted single switchback request after a timeout in its callback" do
      sent = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        sent << [event.goals&.map(&:name), event.exposures&.map(&:name)]
        OpenStruct.new(success?: true)
      end
      slept = false
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, _data|
        if type == ContextEventLogger::EVENT_TYPE::PUBLISH && !slept
          slept = true
          sleep 5
        end
      end
      context = build_context(data_of([switchback]), units: { UNIT_TYPE => UID }, provider: provider,
                                                     attributes: { "city" => "Lisboa" },
                                                     publisher: publisher, logger: logger)
      clock.now = ANCHOR + 10
      context.treatment("exp_sb")
      context.track("goal")
      expect { Timeout.timeout(0.5) { context.publish } }.to raise_error(Timeout::Error)
      expect(context.pending_count).to eq(0)
      context.publish
      expect(sent).to eq([[["goal"], ["exp_sb"]]])
    end

    # A cluster value the caller changed in place after the read (unsupported): the exposure is never
    # sent with the changed cluster. It goes with the served one, or not at all, and the failure is
    # logged.
    it "never sends an exposure with a cluster the planner rejected" do
      geo = {}
      geo.store("city", +"Lisboa")
      bodies = []
      errors = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        bodies << [event.exposures&.map(&:variant), event.attributes&.map { |a| a.value.is_a?(Hash) ? a.value["city"] : a.value }]
        OpenStruct.new(success?: true)
      end
      logger = Object.new
      logger.define_singleton_method(:handle_event) { |type, data| errors << data if type == ContextEventLogger::EVENT_TYPE::ERROR }
      context = build_context(data_of([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "geo/city" })]),
                              units: { UNIT_TYPE => UID }, provider: provider, publisher: publisher, logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("geo", geo)
      served = context.treatment("exp_sb")
      expect(served).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      geo["city"].replace("Faro")
      context.track("goal")
      context.publish
      sent_with_exposure = bodies.select { |variants, _| variants&.any? }
      sent_with_exposure.each { |_, cities| expect(cities).not_to include("Faro") }
      # Dropped, logged, and out of the queue; the goal was still sent.
      expect(sent_with_exposure).to be_empty
      expect(errors).to include("Switchback exposure exp_sb dropped: its served cluster can't be published")
      expect(bodies.flat_map { |variants, _| variants || [] }).to be_empty
      expect(context.pending_count).to eq(0)
    end

    it "propagates a caller Timeout from a dropped exposure's notification and sends nothing after it" do
      geo = {}
      geo.store("city", +"Lisboa")
      sent = []
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, _data|
        sleep 0.5 if type == ContextEventLogger::EVENT_TYPE::ERROR
      end
      context = build_context(data_of([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "geo/city" })]),
                              units: { UNIT_TYPE => UID }, provider: provider,
                              publisher: recording_publisher(sent), logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("geo", geo)
      context.treatment("exp_sb")
      geo["city"].replace("Faro")
      context.track("goal")
      expect { Timeout.timeout(0.05, Timeout::Error) { context.close } }.to raise_error(Timeout::Error)
      expect(sent).to be_empty
      expect(context.closed?).to be(false)
      expect(context.pending_count).to eq(1)
    end

    # Cluster attribute names are compared as their serialized text: a UTF-16 "city" set in the
    # same millisecond after the read is the Collector's later "city", so the exposure goes in a
    # request of its own with the value that was served.
    it "matches cluster attribute names by their serialized text" do
      bodies = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        bodies << [event.exposures&.map(&:name), event.attributes&.map { |a| [a.name.to_s.encode("UTF-8"), a.value] }]
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      served = context.treatment("exp_sb")
      context.set_attribute("city".encode("UTF-16LE"), "Faro")
      context.track("goal")
      context.publish
      exposure_body = bodies.find { |names, _| names&.include?("exp_sb") }
      cities = exposure_body[1].select { |name, _| name == "city" }.map(&:last)
      expect(served).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      # The Collector's same-millisecond tie goes to the last "city" in the body.
      expect(cities.last).to eq("Lisboa")
    end

    def bodies_publisher(bodies, fail_first: false)
      # The name as the JSON writer publishes it.
      json_name = lambda do |name|
        text = name.to_s
        text = text.dup.force_encoding("UTF-8") if text.encoding == Encoding::BINARY
        JSON.parse(JSON.generate([text]))[0]
      end
      calls = 0
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, e|
        calls += 1
        bodies << [e.exposures&.map(&:name), e.goals&.map(&:name),
                   e.attributes&.map { |a| [json_name.call(a.name), a.value.is_a?(Hash) ? a.value["city"] : a.value.dup, a.set_at] }]
        fail_first && calls == 1 ? OpenStruct.new(success?: false, status: 503) : OpenStruct.new(success?: true)
      end
      publisher
    end

    # The rewind fallback drops a later UTF-16-named value of the cluster source.
    it "drops a later UTF-16-named cluster value the read skipped from the fallback body" do
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: bodies_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      clock.now = ANCHOR + 50
      context.set_attribute("city".encode("UTF-16LE"), "Faro")
      clock.now = ANCHOR + 30
      expect(context.peek_treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      clock.now = ANCHOR + 60
      context.treatment("exp_sb")
      context.publish
      exposure_body = bodies.find { |names, _, _| names&.include?("exp_sb") }
      expect(exposure_body).not_to be_nil
      expect(exposure_body[2]).to eq([["city", "Lisboa", ANCHOR + 10]])
    end

    # A rejected lone request still dequeues the exposure the planner dropped, so it is logged once.
    it "dequeues a dropped exposure when the lone remaining request is rejected" do
      geo = {}
      geo.store("city", +"Lisboa")
      bodies = []
      errors = []
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, data|
        errors << data if type == ContextEventLogger::EVENT_TYPE::ERROR && data.is_a?(String)
      end
      context = build_context(data_of([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "geo/city" })]),
                              units: { UNIT_TYPE => UID }, provider: provider,
                              publisher: bodies_publisher(bodies, fail_first: true), logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("geo", geo)
      context.treatment("exp_sb")
      geo["city"].replace("Faro")
      context.track("goal")
      context.publish
      expect(context.pending_count).to eq(1)
      context.publish
      expect(errors.count { |e| e.include?("dropped") }).to eq(1)
    end

    # An interrupt posted as a delivered request is dequeued can't leave that request queued; the
    # requests after it stay queued for the next publish.
    [[1, 1], [2, 0]].each do |removal, pending|
      it "keeps a delivered split request dequeued when an interrupt lands on removal #{removal}" do
        sent = []
        publisher = Object.new
        publisher.define_singleton_method(:publish) do |_c, e|
          sent << [e.exposures&.map(&:name), e.goals&.map(&:name)]
          OpenStruct.new(success?: true)
        end
        context = split_publish_context(publisher)
        stop = Class.new(StandardError)
        me = Thread.current
        calls = 0
        allow(context).to receive(:remove_delivered).and_wrap_original do |original, *args|
          calls += 1
          me.raise(stop.new) if calls == removal
          original.call(*args)
        end
        expect { context.publish }.to raise_error(stop)
        expect(context.pending_count).to eq(pending)
        context.publish
        expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
        expect(sent.flat_map { |exposures, _| exposures || [] }).to eq(["exp_sb"])
      end
    end

    # A binary name holding UTF-8 text is published as that text, so a same-millisecond binary
    # "città" after the read is the Collector's later "città": the exposure goes in a request of its
    # own with the value that was served.
    it "matches a binary UTF-8 cluster name by its published text" do
      bodies = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "città" })],
                               attributes: {}, publisher: bodies_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("città", "Lisboa")
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      context.set_attribute("città".b, "Faro")
      context.track("goal")
      context.publish
      exposure_body = bodies.find { |names, _, _| names&.include?("exp_sb") }
      expect(exposure_body[1]).to be_nil
      expect(exposure_body[2].select { |n, _, _| n == "città" }.map { |_, v, _| v }.last).to eq("Lisboa")
    end

    # An attribute name with invalid bytes has no JSON text: it never matches a cluster path and
    # never fails a switchback read.
    it "ignores a cluster attribute name with invalid bytes" do
      # Leading, middle and trailing invalid bytes, in UTF-8 and binary names: each version of Ruby's
      # strip raises on at least one of these.
      ["\xFFcity", "ci\xFFty", "city\xFF"].each do |raw|
        [raw.dup.force_encoding("UTF-8"), raw.b].each do |name|
          context = create_context([switchback], attributes: {})
          clock.now = ANCHOR + 10
          context.set_attribute(name, "Faro")
          context.set_attribute("city", "Lisboa")
          expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2)), name.inspect
          expect(context.peek_treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2)), name.inspect
        end
      end
      # A name that can't be converted to UTF-8 at all (a UTF-16 lone surrogate) is ignored too.
      context = create_context([switchback], attributes: {})
      clock.now = ANCHOR + 10
      context.set_attribute("\xD8\x00".dup.force_encoding("UTF-16BE"), "Faro")
      context.set_attribute("city", "Lisboa")
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.peek_treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
    end

    # An interrupt at the hand-off after every split request was accepted can't leave them queued.
    it "keeps an accepted split publish dequeued when an interrupt lands after the last request" do
      sent = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, e|
        sent << [e.exposures&.map(&:name), e.goals&.map(&:name)]
        OpenStruct.new(success?: true)
      end
      context = split_publish_context(publisher)
      stop = Class.new(StandardError)
      me = Thread.current
      # The interrupt is posted as the helper hands back to flush, before flush removes anything.
      allow(context).to receive(:publish_with_switchbacks).and_wrap_original do |original, *args|
        result = original.call(*args)
        me.raise(stop.new)
        result
      end
      expect { context.publish }.to raise_error(stop)
      context.publish
      expect(sent.length).to eq(2)
      expect(context.pending_count).to eq(0)
    end

    # An interrupt in the drop logger can't leave the dropped exposure queued (logged again, and
    # holding back the goal) for the next publish.
    it "dequeues a dropped exposure before logging the drop" do
      geo = {}
      geo.store("city", +"Lisboa")
      sent = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, e|
        sent << [e.exposures&.map(&:name), e.goals&.map(&:name)]
        OpenStruct.new(success?: true)
      end
      drops = 0
      # Not a StandardError, like the exception Timeout and Thread#kill unwind with, so the
      # SDK's logger guard does not swallow it.
      stop = Class.new(Exception) # rubocop:disable Lint/InheritException
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, data|
        next unless type == ContextEventLogger::EVENT_TYPE::ERROR && data.to_s.include?("dropped")

        drops += 1
        raise stop if drops == 1
      end
      context = build_context(data_of([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "geo/city" })]),
                              units: { UNIT_TYPE => UID }, provider: provider, publisher: publisher, logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("geo", geo)
      context.treatment("exp_sb")
      geo["city"].replace("Faro")
      context.track("goal")
      expect { context.publish }.to raise_error(stop)
      context.publish
      expect(drops).to eq(1)
      expect(sent.flat_map { |exposures, _| exposures || [] }).to be_empty
      expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
      expect(context.pending_count).to eq(0)
    end

    # close drops a rejected switchback request by identity, so an exposure queued during that
    # request is still sent before the context seals.
    it "keeps an exposure queued during close's rejected request" do
      geo = {}
      geo.store("city", +"Lisboa")
      context = nil
      sent = []
      queued_during = false
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, e|
        sent << [e.exposures&.map(&:name), e.goals&.map(&:name)]
        unless queued_during
          queued_during = true
          context.treatment("exp_unit")
          next OpenStruct.new(success?: false, status: 503)
        end
        OpenStruct.new(success?: true)
      end
      experiments = [switchback(path: nil, switchbackClusters: { UNIT_TYPE => "geo/city" }), unit_experiment(2, "exp_unit")]
      context = build_context(data_of(experiments), units: { UNIT_TYPE => UID }, provider: provider, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("geo", geo)
      context.treatment("exp_sb")
      geo["city"].replace("Faro")
      context.track("goal")
      context.close
      expect(sent.flat_map { |exposures, _| exposures || [] }).to include("exp_unit")
      expect(context.closed?).to be(true)
    end

    # An interrupt between the guard's registration and its cleanup scope can't leave the fiber
    # registered (which would make its next read serve control with no exposure).
    it "keeps no clock guard registration after an interrupt during registration" do
      context = create_context([switchback])
      clock.now = ANCHOR + 10
      stop = Class.new(StandardError)
      me = Thread.current
      raised = false
      guard = context.instance_variable_get(:@switchback_guard)
      allow(guard).to receive(:synchronize).and_wrap_original do |original, &block|
        result = original.call(&block)
        unless raised
          raised = true
          me.raise(stop.new)
        end
        result
      end
      expect { context.treatment("exp_sb") }.to raise_error(stop)
      expect(context.instance_variable_get(:@switchback_reader)).to be_nil
      expect(context.instance_variable_get(:@switchback_readers)).to be_empty
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
    end

    # An exposure the publisher queues during an accepted multi-request publish stays queued: the
    # helper dequeues the sent requests by identity and flush removes no prefix after it.
    it "keeps an exposure queued during an accepted split publish" do
      context = nil
      sent = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, e|
        sent << (e.exposures&.map(&:name) || [])
        context.treatment("exp_unit") if sent.length == 1
        OpenStruct.new(success?: true)
      end
      context = build_context(data_of([switchback, unit_experiment(2, "exp_unit")]), units: { UNIT_TYPE => UID },
                                                                                       provider: provider, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      context.treatment("exp_sb")
      context.set_attribute("city", "Faro")
      context.track("goal")
      context.publish
      expect(sent.length).to eq(2)
      expect(context.pending_count).to eq(1)
      context.publish
      expect(sent.flatten).to include("exp_unit")
    end

    # An exposure the drop logger queues, when the batch held nothing but the dropped exposure,
    # stays queued.
    it "keeps an exposure queued by the drop logger when nothing else is sent" do
      geo = {}
      geo.store("city", +"Lisboa")
      context = nil
      sent = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, e|
        sent << (e.exposures&.map(&:name) || [])
        OpenStruct.new(success?: true)
      end
      queued = false
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, data|
        next unless type == ContextEventLogger::EVENT_TYPE::ERROR && data.to_s.include?("dropped") && !queued

        queued = true
        context.treatment("exp_unit")
      end
      context = build_context(data_of([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "geo/city" }),
                                       unit_experiment(2, "exp_unit")]),
                              units: { UNIT_TYPE => UID }, provider: provider, publisher: publisher, logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("geo", geo)
      context.treatment("exp_sb")
      geo["city"].replace("Faro")
      context.publish
      expect(queued).to be(true)
      expect(context.pending_count).to eq(1)
      context.publish
      expect(sent.flatten).to eq(["exp_unit"])
    end

    # A Timeout around a switchback read whose clock blocks still fires promptly.
    it "lets a Timeout interrupt a blocking clock on a switchback read" do
      armed = false
      slow = Object.new
      slow.define_singleton_method(:call) do
        sleep 3 if armed
        ANCHOR + 10
      end
      config = ContextConfig.create
      config.set_units(UNIT_TYPE => UID)
      config.set_attributes("city" => "Lisboa")
      context = Context.create(slow, config, ready(data_of([switchback])), provider, SwitchbackSpecSupport::Publisher.new,
                               nil, DefaultVariableParser.new, AudienceMatcher.new(DefaultAudienceDeserializer.new))
      armed = true
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect { Timeout.timeout(0.2) { context.treatment("exp_sb") } }.to raise_error(Timeout::Error)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.5
      # The interrupted read left nothing registered: the next read serves and exposes.
      armed = false
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
    end

    # A switchback read keeps the caller's deferred interrupt mask, as an ordinary read does.
    it "keeps the caller's interrupt mask on a switchback read" do
      context = create_context([switchback])
      clock.now = ANCHOR + 10
      stop = Class.new(StandardError)
      log = []
      ready_q = Queue.new
      go = Queue.new
      thread = Thread.new do
        Thread.handle_interrupt(Object => :never) do
          ready_q << true
          go.pop
          context.peek_treatment("exp_sb")
          log << :read_returned
        end
      rescue stop
        log << :raised_after_mask
      end
      Timeout.timeout(5) { ready_q.pop }
      thread.raise(stop)
      go << true
      expect(thread.join(5)).not_to be_nil
      expect(log).to eq(%i[read_returned raised_after_mask])
    end

    # An interrupt posted as the guard starts its release is deferred until the release is done.
    it "releases the clock guard before an interrupt posted at release time is delivered" do
      context = create_context([switchback])
      clock.now = ANCHOR + 10
      stop = Class.new(StandardError)
      me = Thread.current
      calls = 0
      guard = context.instance_variable_get(:@switchback_guard)
      allow(guard).to receive(:synchronize).and_wrap_original do |original, &block|
        calls += 1
        me.raise(stop.new) if calls == 2
        original.call(&block)
      end
      expect { context.treatment("exp_sb") }.to raise_error(stop)
      expect(context.instance_variable_get(:@switchback_reader)).to be_nil
      expect(context.instance_variable_get(:@switchback_readers)).to be_empty
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
    end

    # A concurrent (secondary) reader whose clock re-enters twice stays guarded for the second
    # re-entry: a nested read never clears the outer reader's registration.
    it "keeps a secondary reader guarded across two re-entries" do
      context = nil
      armed = false
      depth = Hash.new(0)
      nested = []
      two_reads = Object.new
      two_reads.define_singleton_method(:call) do
        if armed
          fiber = Fiber.current
          depth[fiber] += 1
          raise "clock recursively entered" if depth[fiber] > 1

          begin
            Fiber.yield(:clock)
            2.times { nested << context.treatment("exp_sb") }
          ensure
            depth[fiber] -= 1
          end
        end
        ANCHOR + 10
      end
      config = ContextConfig.create
      config.set_units(UNIT_TYPE => UID)
      config.set_attributes("city" => "Lisboa")
      context = Context.create(two_reads, config, ready(data_of([switchback])), nil,
                               SwitchbackSpecSupport::Publisher.new, nil, DefaultVariableParser.new,
                               AudienceMatcher.new(DefaultAudienceDeserializer.new))
      armed = true
      primary = Fiber.new { context.treatment("exp_sb") }
      secondary = Fiber.new { context.treatment("exp_sb") }
      expect(primary.resume).to eq(:clock)
      expect(secondary.resume).to eq(:clock)
      expect(secondary.resume).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(primary.resume).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(nested).to eq([0, 0, 0, 0])
      expect(context.instance_variable_get(:@switchback_readers)).to be_empty
      expect(context.instance_variable_get(:@switchback_reader)).to be_nil
    end

    # With two exposures dropped, an interrupt in the first drop's callback leaves the second queued,
    # so the next publish still reports it (each drop is logged exactly once).
    it "reports every dropped exposure once when a drop callback is interrupted" do
      geos = [{}, {}]
      geos.each { |geo| geo.store("city", +"Lisboa") }
      stop = Class.new(Exception) # rubocop:disable Lint/InheritException
      drops = []
      logger = Object.new
      logger.define_singleton_method(:handle_event) do |type, data|
        next unless type == ContextEventLogger::EVENT_TYPE::ERROR && data.to_s.include?("dropped")

        drops << data
        raise stop if drops.length == 1
      end
      experiments = [switchback(1, "exp_a", path: nil, switchbackClusters: { UNIT_TYPE => "geo_a/city" }),
                     switchback(2, "exp_b", path: nil, switchbackClusters: { UNIT_TYPE => "geo_b/city" })]
      context = build_context(data_of(experiments), units: { UNIT_TYPE => UID }, provider: provider,
                                                    publisher: SwitchbackSpecSupport::Publisher.new, logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("geo_a", geos[0])
      context.set_attribute("geo_b", geos[1])
      context.treatment("exp_a")
      context.treatment("exp_b")
      geos.each { |geo| geo["city"].replace("Faro") }
      expect { context.publish }.to raise_error(stop)
      context.publish
      expect(drops.length).to eq(2)
      expect(drops.uniq.length).to eq(2)
      expect(context.pending_count).to eq(0)
    end

    # An interrupt that lands after the publisher accepted a request, before the SDK recorded it,
    # still keeps that request out of the queue; a rejected one stays retryable.
    [true, false].each do |split|
      it "keeps an accepted #{split ? 'split' : 'lone'} request dequeued when an interrupt lands after the publisher returns" do
        sent = []
        publisher = Object.new
        publisher.define_singleton_method(:publish) do |_c, e|
          sent << [e.exposures&.map(&:name), e.goals&.map(&:name)]
          OpenStruct.new(success?: true)
        end
        context = if split
          split_publish_context(publisher)
        else
          create_context([switchback], publisher: publisher).tap do |c|
            clock.now = ANCHOR + 10
            c.treatment("exp_sb")
            c.track("goal")
          end
        end
        # The response has not yet been inspected, so cancellation is raised
        # at the handoff; ensure performs the first inspection under the caller's mask.
        trace, stop = raise_at_classification(1)
        trace.enable
        expect { context.publish }.to raise_error(stop)
        trace.disable
        context.publish
        # Every event was accepted exactly once.
        expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
        expect(sent.flat_map { |exposures, _| exposures || [] }).to eq(["exp_sb"])
        expect(context.pending_count).to eq(0)
      end
    end

    # A publisher that clears a delivered request's goals must not make them queue again.
    it "removes delivered goals even when the publisher clears the request" do
      attempts = 0
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        attempts += 1
        if attempts == 1
          event.goals&.clear
          event.exposures&.clear
          next OpenStruct.new(success?: true)
        end
        OpenStruct.new(success?: false, status: 503)
      end
      context = split_publish_context(publisher)
      context.publish
      expect(context.pending_count).to eq(1)
    end

    # [17] and [17.0] differ: a Float entry admits no cluster, so the refresh is an epoch change.
    it "drops an eligible slot when an Integer allow-list entry becomes a Float" do
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "store" },
                                           switchbackClusterValues: [17])], attributes: { "store" => 17 })
      clock.now = ANCHOR + 10
      context.treatment("exp_sb")
      expect(context.send(:switchback_resolution_for_test, "exp_sb").eligible).to be(true)

      refresh_to(context, [switchback(path: nil, switchbackClusters: { UNIT_TYPE => "store" },
                                      switchbackClusterValues: [17])])
      expect(context.send(:switchback_resolution_for_test, "exp_sb").eligible).to be(true)

      refresh_to(context, [switchback(path: nil, switchbackClusters: { UNIT_TYPE => "store" },
                                      switchbackClusterValues: [17.0])])
      context.treatment("exp_sb")
      slot = context.send(:switchback_resolution_for_test, "exp_sb")
      expect([slot.eligible, slot.switchback_silent]).to eq([false, true])
    end

    def recording_publisher(sent, responses = [])
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        sent << [event.exposures&.map(&:name), event.goals&.map(&:name)]
        responses.empty? ? OpenStruct.new(success?: true) : responses.shift
      end
      publisher
    end

    # Raises in the publishing thread on the given calls to publish_failed?, that is, after a
    # response arrived but before it was recorded.
    def interrupt_on_check(context, calls)
      me = Thread.current
      n = 0
      stop = Class.new(StandardError)
      allow(context).to receive(:publish_failed?).and_wrap_original do |original, *args|
        n += 1
        me.raise(stop.new) if calls.include?(n)
        original.call(*args)
      end
      stop
    end

    def lone_publish_context(publisher)
      context = create_context([switchback], publisher: publisher)
      clock.now = ANCHOR + 10
      context.treatment("exp_sb")
      context.track("goal")
      context
    end

    it "does not resend an accepted request when a later response raises from success?" do
      sent = []
      bad = Object.new
      bad.define_singleton_method(:success?) { raise ArgumentError, "bad response" }
      context = split_publish_context(recording_publisher(sent, [OpenStruct.new(success?: true), bad]))
      expect { context.publish }.to raise_error(ArgumentError)
      context.publish
      expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
      expect(sent.flat_map { |exposures, _| exposures || [] }).to eq(%w[exp_sb exp_sb])
      expect(context.pending_count).to eq(0)
    end

    it "keeps the second accepted request dequeued when interrupted after its response" do
      sent = []
      context = split_publish_context(recording_publisher(sent))
      trace, stop = raise_at_classification(2)
      trace.enable
      expect { context.publish }.to raise_error(stop)
      trace.disable
      context.publish
      expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
      expect(sent.flat_map { |exposures, _| exposures || [] }).to eq(["exp_sb"])
      expect(context.pending_count).to eq(0)
    end

    it "drops a close-rejected request interrupted before its response was recorded" do
      sent = []
      context = lone_publish_context(recording_publisher(sent, [OpenStruct.new(success?: false, status: 503)]))
      trace, stop = raise_at_classification(1)
      trace.enable
      expect { context.close }.to raise_error(stop)
      trace.disable
      expect(context.pending_count).to eq(0)
      expect(sent.length).to eq(1)
    end

    # Interrupted once success? itself is running: the request stays unclassified and retryable, and
    # success? is not asked again.
    it "keeps an interrupted response inspection unclassified and retryable" do
      sent = []
      stop = Class.new(StandardError)
      checks = 0
      response = Object.new
      response.define_singleton_method(:success?) do
        checks += 1
        raise stop if checks == 1

        true
      end
      context = lone_publish_context(recording_publisher(sent, [response]))
      expect { context.publish }.to raise_error(stop)
      expect([checks, context.pending_count]).to eq([1, 2])
      context.publish
      expect(sent.length).to eq(2)
      expect(context.pending_count).to eq(0)
    end

    it "queues a switchback exposure with its attribution when the read is cancelled" do
      sent = []
      context = create_context([switchback], publisher: recording_attributes_publisher(sent))
      clock.now = ANCHOR + 10
      stop = Class.new(StandardError)
      me = Thread.current
      allow(context).to receive(:enqueue_exposure).and_wrap_original do |original, *args|
        exposure = original.call(*args)
        # Posted from another thread, so it arrives asynchronously, as Timeout's does.
        Thread.new { me.raise(stop.new) }.join
        exposure
      end
      expect { context.treatment("exp_sb") }.to raise_error(stop)
      context.set_attribute("city", "Faro")
      context.publish
      exposed = sent.find { |exposures, _| exposures == ["exp_sb"] }
      expect(exposed&.last).to eq(["Lisboa"])
    end

    it "keeps a close request queued when its response can't be classified" do
      sent = []
      bad = Object.new
      bad.define_singleton_method(:success?) { raise ArgumentError, "bad response" }
      context = lone_publish_context(recording_publisher(sent, [bad]))
      expect { context.close }.to raise_error(ArgumentError)
      expect(context.pending_count).to eq(2)
      context.close
      expect(context.closed?).to be(true)
      expect(sent).to eq([[["exp_sb"], ["goal"]], [["exp_sb"], ["goal"]]])
    end

    it "keeps an unclassified split close request queued and the accepted one dequeued" do
      sent = []
      bad = Object.new
      bad.define_singleton_method(:success?) { raise ArgumentError, "bad response" }
      context = split_publish_context(recording_publisher(sent, [OpenStruct.new(success?: true), bad]))
      expect { context.close }.to raise_error(ArgumentError)
      expect(context.pending_count).to eq(1)
      context.close
      expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
      expect(sent.flat_map { |exposures, _| exposures || [] }).to eq(%w[exp_sb exp_sb])
    end

    def recording_attributes_publisher(sent)
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        sent << [event.exposures&.map(&:name), event.attributes&.select { |a| a.name.to_s == "city" }&.map(&:value)]
        OpenStruct.new(success?: true)
      end
      publisher
    end

    it "keeps a close request queued when its response raises once and then reports a rejection" do
      sent = []
      flaky = Object.new
      checks = 0
      flaky.define_singleton_method(:success?) do
        checks += 1
        raise IOError, "unreadable response" if checks == 1

        false
      end
      flaky.define_singleton_method(:status) { 503 }
      context = lone_publish_context(recording_publisher(sent, [flaky]))
      expect { context.close }.to raise_error(IOError)
      expect([context.pending_count, context.closed?]).to eq([2, false])
      context.close
      expect(context.closed?).to be(true)
      expect(sent.length).to eq(2)
    end

    it "keeps an unclassified split close request queued when its response raises once" do
      sent = []
      flaky = Object.new
      checks = 0
      flaky.define_singleton_method(:success?) do
        checks += 1
        raise IOError, "unreadable response" if checks == 1

        false
      end
      flaky.define_singleton_method(:status) { 503 }
      context = split_publish_context(recording_publisher(sent, [OpenStruct.new(success?: true), flaky]))
      expect { context.close }.to raise_error(IOError)
      expect(context.pending_count).to eq(1)
      context.close
      expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
      expect(sent.flat_map { |exposures, _| exposures || [] }).to eq(%w[exp_sb exp_sb])
    end

    # A String subclass whose JSON is another city: the cluster is the one the request sends, so an
    # allow-list naming only the Ruby text admits nothing.
    it "keys the cluster by the JSON a String subclass value publishes" do
      published_as = Class.new(String) do
        def to_json(*args)
          "Faro".to_json(*args)
        end
      end
      sent = []
      context = create_context([switchback(switchbackClusterValues: ["Lisboa"])],
                               attributes: { "city" => published_as.new("Lisboa") },
                               publisher: recording_attributes_publisher(sent))
      clock.now = ANCHOR + 10
      context.treatment("exp_sb")
      slot = context.send(:switchback_resolution_for_test, "exp_sb")
      expect([slot.eligible, slot.switchback_silent]).to eq([false, true])

      allowed = create_context([switchback(switchbackClusterValues: ["Faro"])],
                               attributes: { "city" => published_as.new("Lisboa") })
      allowed.treatment("exp_sb")
      expect(allowed.send(:switchback_resolution_for_test, "exp_sb").eligible).to be(true)
    end

    # A String subclass name whose JSON is "city" is the cluster source the request carries.
    it "matches a String subclass attribute name by its published JSON" do
      published_as = Class.new(String) do
        def to_json(*args)
          "city".to_json(*args)
        end
      end
      context = create_context([switchback], attributes: {})
      clock.now = ANCHOR + 10
      context.set_attribute(published_as.new("town"), "Lisboa")
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
    end

    # The allocations of a long-running context that writes its cluster each period grow linearly, not
    # with the square of the periods.
    it "does not re-copy the cluster history on each new period" do
      context = create_context([switchback], attributes: {})
      measure = lambda do |periods|
        GC.start
        before = GC.stat(:total_allocated_objects)
        periods.times do |i|
          context.set_attribute("city", +"city#{i % 4}")
          context.peek_treatment("exp_sb")
          clock.now += HOUR
        end
        GC.stat(:total_allocated_objects) - before
      end
      clock.now = ANCHOR + 10
      measure.call(200)
      first = measure.call(200)
      second = measure.call(200)
      expect(second).to be < first * 1.5
    end

    # A clock rewound into a period whose read predates later writes still serves, and attributes,
    # the value set before that read.
    it "keeps the value an earlier read selects after the history is bounded" do
      recorded = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        exposure = event.exposures&.first
        unless exposure.nil?
          # The Collector's cluster: the latest city set at or before exposedAt.
          city = event.attributes.select { |a| a.name.to_s == "city" && a.set_at <= exposure.exposed_at }
                      .max_by(&:set_at)&.value
          recorded << city
        end
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      clock.now = ANCHOR + HOUR + 10
      context.set_attribute("city", +"Faro")
      context.peek_treatment("exp_sb")
      clock.now = ANCHOR + 20
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      context.publish
      expect(recorded).to eq(["Lisboa"])
    end

    # Raised at the line that classifies a response, after the publisher returned and before the
    # classification's mask: the ensure classifies it once, dequeuing an accepted request.
    [[true, 0, 1], [false, 2, 2]].each do |accepted, pending, sends|
      it "classifies a response interrupted before its mask in the ensure (accepted: #{accepted})" do
        sent = []
        response = OpenStruct.new(success?: accepted, status: 503)
        context = lone_publish_context(recording_publisher(sent, [response]))
        stop = Class.new(StandardError)
        source = Context.instance_method(:publish_with_switchbacks).source_location.first
        line = File.readlines(source).index { |l| l.strip == "failed = publish_failed?(response, inspection)" } + 1
        trace = TracePoint.new(:line) do |tp|
          next unless tp.path == source && tp.lineno == line

          trace.disable
          raise stop
        end
        trace.enable
        expect { context.publish }.to raise_error(stop)
        trace.disable
        expect(context.pending_count).to eq(pending)
        context.publish
        expect(sent.length).to eq(sends)
      end
    end

    # A superseded attribute whose name is renamed in place is published under its new name.
    it "publishes a superseded attribute under the name it was renamed to" do
      names = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        names << event.attributes.map { |a| a.name.to_s }
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      name = +"city"
      context.set_attribute(name, +"Lisboa")
      context.set_attribute("city", +"Faro")
      context.treatment("exp_sb")
      name.replace("town")
      context.publish
      expect(names).to eq([%w[town city]])
    end

    # The cluster each exposure of a batch is credited with, as the Collector picks it: the latest city
    # at or before exposedAt, and on a tie the last one in the body.
    def credited_clusters(bodies)
      bodies.flat_map do |body|
        (body["exposures"] || []).map do |exposure|
          cities = body["attributes"].select { |a| a["name"] == "city" && a["setAt"] <= exposure["exposedAt"] }
          latest = cities.map { |a| a["setAt"] }.max
          cities.reverse.find { |a| a["setAt"] == latest }&.dig("value")
        end
      end
    end

    def credited_region_cities(bodies)
      bodies.flat_map do |body|
        (body["exposures"] || []).map do |exposure|
          regions = body["attributes"].select { |a| a["name"] == "region" && a["setAt"] <= exposure["exposedAt"] }
          latest = regions.map { |a| a["setAt"] }.max
          regions.reverse.find { |a| a["setAt"] == latest }&.dig("value", "city")
        end
      end
    end

    def context_for_copy
      create_context([switchback], attributes: {})
    end

    def json_publisher(bodies, raw_bodies = [])
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        raw_bodies << DefaultContextEventSerializer.new.serialize(event)
        bodies << JSON.parse(raw_bodies.last)
        OpenStruct.new(success?: true)
      end
      publisher
    end

    # A switchback rejection is classified once, by the publish that received it: a response that
    # reports rejected and then accepted keeps its batch queued and logs an error, not a publish.
    it "classifies a switchback response once" do
      sent = []
      flipping = Object.new
      checks = 0
      flipping.define_singleton_method(:success?) do
        checks += 1
        checks > 1
      end
      flipping.define_singleton_method(:status) { 503 }
      events = []
      logger = Object.new
      logger.define_singleton_method(:handle_event) { |type, _data| events << type }
      context = build_context(data_of([switchback]), units: { UNIT_TYPE => UID }, attributes: { "city" => "Lisboa" },
                              provider: provider, publisher: recording_publisher(sent, [flipping]), logger: logger)
      clock.now = ANCHOR + 10
      context.treatment("exp_sb")
      context.track("goal")
      context.publish
      expect(context.pending_count).to eq(2)
      expect(events).to include(ContextEventLogger::EVENT_TYPE::ERROR)
      expect(events).not_to include(ContextEventLogger::EVENT_TYPE::PUBLISH)
    end

    # Raised at a request's classification, before its mask: the ensure classifies that request
    # (not an earlier one) and close's drop never applies to a response that raises.
    def raise_at_classification(hit)
      source = Context.instance_method(:publish_with_switchbacks).source_location.first
      line = File.readlines(source).index { |l| l.strip == "failed = publish_failed?(response, inspection)" } + 1
      stop = Class.new(StandardError)
      hits = 0
      trace = TracePoint.new(:line) do |tp|
        next unless tp.path == source && tp.lineno == line

        hits += 1
        next unless hits == hit

        trace.disable
        raise stop
      end
      [trace, stop]
    end

    it "classifies the second request when an interrupt lands before its mask" do
      sent = []
      context = split_publish_context(recording_publisher(sent))
      trace, stop = raise_at_classification(2)
      trace.enable
      expect { context.publish }.to raise_error(stop)
      trace.disable
      context.publish
      expect(sent.flat_map { |_, goals| goals || [] }).to eq(["goal"])
      expect(sent.flat_map { |exposures, _| exposures || [] }).to eq(["exp_sb"])
      expect(context.pending_count).to eq(0)
    end

    it "keeps a close request queued when interrupted before its mask with a response that raises" do
      sent = []
      bad = Object.new
      bad.define_singleton_method(:success?) { raise IOError, "unreadable response" }
      context = lone_publish_context(recording_publisher(sent, [bad]))
      trace, = raise_at_classification(1)
      trace.enable
      # The ensure's own check of the response raises in place of the interrupt.
      expect { context.close }.to raise_error(IOError)
      trace.disable
      expect(context.pending_count).to eq(2)
      context.close
      expect([context.closed?, sent.length]).to eq([true, 2])
    end

    # A String subclass name whose JSON raises matches no cluster source, without failing the read.
    it "ignores a String subclass attribute name whose JSON raises" do
      unpublishable = Class.new(String) do
        def to_json(*)
          raise IOError, "no JSON"
        end
      end
      context = create_context([switchback], attributes: {})
      clock.now = ANCHOR + 10
      context.set_attribute(unpublishable.new("city"), "Lisboa")
      expect(context.treatment("exp_sb")).to eq(0)
      expect(context.pending_count).to eq(0)
    end

    # The rows a long-running context's reads see are not retained beyond its periods' slots.
    # A plain String cluster value or name is read as its own text, as in Java and JS: a per-object
    # to_json on it is unsupported for cluster attributes and doesn't change the cluster served.
    it "serves a plain String cluster value and name by their text, ignoring a per-object to_json" do
      value = +"Lisboa"
      value.define_singleton_method(:to_json) { |*args| "Faro".to_json(*args) }
      name = +"city"
      name.define_singleton_method(:to_json) { |*args| "town".to_json(*args) }
      context = create_context([switchback], attributes: {})
      clock.now = ANCHOR + 10
      context.set_attribute(name, value)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
    end

    # Every request of a split publish hands the publisher a list of its own: a configured serializer
    # filtering rows in place sends the exposure's request too, and the context's rows stay as set.
    it "lets a configured serializer filter each split request's attribute list in place" do
      serializer = Object.new
      serializer.define_singleton_method(:serialize) do |event|
        event.attributes&.reject! { |a| a.name.to_s == "tier" }
        DefaultContextEventSerializer.new.serialize(event)
      end
      puts = []
      context = create_context([switchback], attributes: { "tier" => "gold" },
                                             publisher: configured_client_publisher(serializer, puts))
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      context.treatment("exp_sb")
      context.set_attribute("city", "Faro")
      context.track("goal")
      context.publish
      bodies = puts.map { |body| JSON.parse(body) }
      expect(bodies.length).to eq(2)
      exposure_body = bodies.find { |b| b["exposures"] }
      expect(exposure_body["attributes"].map { |a| [a["name"], a["value"]] }).to eq([%w[city Lisboa]])
      expect(context.pending_count).to eq(0)
      expect(context.send(:attributes).map { |a| a.name.to_s }).to eq(%w[tier city city])
    end

    # The rows a split request carries are a list of its own even when they are the whole history.
    it "gives a split request a list of its own when it carries the whole history" do
      context = create_context([switchback], attributes: {})
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      context.treatment("exp_sb")
      assignment = context.instance_variable_get(:@switchbacks).slots.values.first
      rows = context.send(:serving_rows, assignment)
      expect(rows).to eq(context.send(:attributes))
      expect(rows).not_to equal(context.send(:attributes))
    end

    # An ordinary publish hands the publisher the context's own rows (as 1.4.0 did); one that removes a
    # row there doesn't change which rows an earlier read saw, so its later exposure is still sent with
    # the served cluster.
    it "keeps an earlier read's rows when a publisher removes rows from an ordinary publish" do
      bodies = []
      errors = []
      shift_next = false
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        bodies << JSON.parse(DefaultContextEventSerializer.new.serialize(event))
        if shift_next && event.exposures.nil?
          shift_next = false
          event.attributes.shift
        end
        OpenStruct.new(success?: true)
      end
      logger = Object.new
      logger.define_singleton_method(:handle_event) { |type, data| errors << data if type == ContextEventLogger::EVENT_TYPE::ERROR }
      context = build_context(data_of([switchback]), units: { UNIT_TYPE => UID }, provider: provider,
                                                     publisher: publisher, logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("other", "x")
      context.set_attribute("city", "Lisboa")
      context.treatment("exp_sb")
      context.publish
      context.set_attribute("city", "Faro")
      context.track("goal")
      shift_next = true
      context.publish
      expect(shift_next).to be(false)
      context.set_custom_assignment("exp_sb", 1)
      expect(context.treatment("exp_sb")).to eq(1)
      context.publish
      expect(credited_clusters(bodies)).to eq(%w[Lisboa Lisboa])
      expect(errors).to be_empty
      expect(context.pending_count).to eq(0)
    end

    # Without the last row the read saw, the rows it saw can't be told from later ones in its millisecond:
    # the exposure is dropped and logged, never sent with another cluster.
    it "drops an earlier read's exposure when a publisher removes the read's last row" do
      bodies = []
      errors = []
      shift_next = false
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        bodies << JSON.parse(DefaultContextEventSerializer.new.serialize(event))
        if shift_next && event.exposures.nil?
          shift_next = false
          event.attributes.delete_at(1)
        end
        OpenStruct.new(success?: true)
      end
      logger = Object.new
      logger.define_singleton_method(:handle_event) { |type, data| errors << data if type == ContextEventLogger::EVENT_TYPE::ERROR }
      context = build_context(data_of([switchback]), units: { UNIT_TYPE => UID }, provider: provider,
                                                     publisher: publisher, logger: logger)
      clock.now = ANCHOR + 10
      context.set_attribute("city", "Lisboa")
      context.set_attribute("other", "x")
      context.treatment("exp_sb")
      context.publish
      context.set_attribute("city", "Faro")
      context.track("goal")
      shift_next = true
      context.publish
      expect(shift_next).to be(false)
      context.set_custom_assignment("exp_sb", 1)
      expect(context.treatment("exp_sb")).to eq(1)
      context.publish
      expect(credited_clusters(bodies)).to eq(%w[Lisboa])
      expect(errors).to eq(["Switchback exposure exp_sb dropped: its served cluster can't be published"])
      expect(context.pending_count).to eq(0)
    end

    # Queued exposures of a long-running context keep how much of the attribute history their read saw,
    # not a list of it each: the retained array slots grow with the history, not its square.
    it "does not retain an attribute list per queued period" do
      context = create_context([switchback], attributes: {})
      clock.now = ANCHOR + 10
      retained = lambda do
        GC.start
        ObjectSpace.each_object(Array).sum do |array|
          array.length.positive? && array.all? { |item| item.is_a?(Attribute) } ? array.length : 0
        end
      end
      400.times do |i|
        context.set_attribute("city", "city#{i % 4}")
        context.treatment("exp_sb")
        clock.now += HOUR
      end
      expect(context.pending_count).to eq(400)
      # The context's own history, plus a few transient lists.
      expect(retained.call).to be < 3 * 400
    end

    it "retains no per-period snapshot state" do
      # A publisher that keeps no event, so only the context can retain attributes.
      publisher = Object.new
      publisher.define_singleton_method(:publish) { |_c, _e| OpenStruct.new(success?: true) }
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      count = lambda do
        ObjectSpace.each_object(Attribute).count
      end
      20.times do |i|
        context.set_attribute("city", +"city#{i % 4}")
        context.treatment("exp_sb")
        context.publish
        clock.now += HOUR
      end
      GC.start
      before = count.call
      200.times do |i|
        context.set_attribute("city", +"city#{i % 4}")
        context.treatment("exp_sb")
        context.publish
        clock.now += HOUR
      end
      GC.start
      # Each period adds its one write; no per-read row is retained beyond that.
      expect(count.call - before).to be <= 200 + 20
    end

    # A cluster attribute name padded with any character Java's String.trim removes (U+0000 to U+0020)
    # at either end is the Collector's trimmed name.
    ["city ", "city\t", "\tcity", "\ncity", "city\n", "\rcity\v", "city\0", "\fcity", "\0city", "city\u001F",
     "\u0001city", "  city\u001F\u001F", "\0\0city", " \t\n\r\0city\u0001 \u001F"].each do |padded|
      it "serves a cluster set under the padded name #{padded.inspect}" do
        context = create_context([switchback], attributes: {})
        clock.now = ANCHOR + 10
        context.set_attribute(padded, "Lisboa")
        expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
        expect(context.pending_count).to eq(1)
      end
    end

    # The Collector trims U+0000 to U+0020 from attribute names (Java's String.trim), so a same-millisecond
    # write to "city\u001F" would win its last-write tie over the served "city": it is left out of the
    # exposure's body, as a later "city" is.
    ["city", "city\u001F"].each do |later|
      it "publishes the served cluster when a same-millisecond write goes to #{later.inspect}" do
        publisher = SwitchbackSpecSupport::Publisher.new
        context = create_context([switchback], attributes: {}, publisher: publisher)
        clock.now = ANCHOR + 10
        context.set_attribute("city", "Lisboa")
        expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
        context.set_attribute(later, "Faro")
        context.publish

        expect(publisher.events.length).to eq(1)
        expect(publisher.events[0].exposures.map(&:name)).to eq(["exp_sb"])
        expect(publisher.events[0].attributes.map { |a| [a.name, a.value] }).to eq([%w[city Lisboa]])
        expect(context.pending_count).to eq(0)
      end
    end

    it "trims ASCII control padding around a multibyte cluster name" do
      context = create_context([switchback(1, "exp_sb", "cité")], attributes: {})
      clock.now = ANCHOR + 10
      context.set_attribute("\u0001 cité\t\u001F", "Lisboa")
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      expect(context.pending_count).to eq(1)
    end

    it "keeps an attribute name with non-ASCII padding untrimmed, as String.trim does" do
      context = create_context([switchback], attributes: {})
      clock.now = ANCHOR + 10
      context.set_attribute("city\u00A0", "Lisboa")
      expect(context.treatment("exp_sb")).to eq(0)
      expect(context.pending_count).to eq(0)
    end

    %i[ordinary switchback split].each do |path|
      %i[publish close finalize].each do |operation|
        it "reuses the classified exception for #{operation} (#{path})" do
          error = IOError.new("collector rejected")
          checks = 0
          response = Object.new
          response.define_singleton_method(:exception) do
            checks += 1
            raise "exception inspected twice" if checks > 1

            error
          end
          logs = []
          logger = Object.new
          logger.define_singleton_method(:handle_event) { |type, data| logs << [type, data] }
          sent = []
          responses = path == :split ? [OpenStruct.new(success?: true), response] : [response]
          publisher = recording_publisher(sent, responses)
          context = case path
                    when :ordinary
                      create_context([unit_experiment(2, "exp_unit")], publisher: publisher).tap do |c|
                        c.track("goal")
                      end
                    when :split then split_publish_context(publisher)
                    else lone_publish_context(publisher)
          end
          context.instance_variable_set(:@event_logger, logger)
          queued = path == :switchback ? 2 : 1
          if operation == :finalize
            expect { context.finalize }.to raise_error { |e| expect(e).to equal(error) }
            expect(context.closed?).to be(false)
            expect(context.pending_count).to eq(queued)
          else
            result = context.public_send(operation)
            expect(result).to equal(response) if operation == :publish
            expect(context.closed?).to eq(operation == :close)
            expect(context.pending_count).to eq(operation == :close ? 0 : queued)
          end
          expect(checks).to eq(1)
          expect(logs).to include([ContextEventLogger::EVENT_TYPE::ERROR, "collector rejected"])
        end
      end
    end

    %i[ordinary switchback split].each do |path|
      it "reuses the status failure for finalize (#{path})" do
        checks = Hash.new(0)
        response = Object.new
        response.define_singleton_method(:exception) { checks[:exception] += 1; nil }
        response.define_singleton_method(:success?) { checks[:success] += 1; false }
        response.define_singleton_method(:status) do
          checks[:status] += 1
          raise "status inspected twice" if checks[:status] > 1

          503
        end
        logs = []
        logger = Object.new
        logger.define_singleton_method(:handle_event) { |type, data| logs << [type, data] }
        responses = path == :split ? [OpenStruct.new(success?: true), response] : [response]
        publisher = recording_publisher([], responses)
        context = case path
                  when :ordinary
                    create_context([unit_experiment(2, "exp_unit")], publisher: publisher).tap { |c| c.track("goal") }
                  when :split then split_publish_context(publisher)
                  else lone_publish_context(publisher)
        end
        context.instance_variable_set(:@event_logger, logger)
        expect { context.finalize }.to raise_error(StandardError, "Publish failed (status=503)")
        expect(logs).to include([ContextEventLogger::EVENT_TYPE::ERROR, "Publish failed (status=503)"])
        expect(checks).to eq(exception: 1, success: 1, status: 1)
        expect(context.closed?).to be(false)
        expect(context.pending_count).to eq(path == :switchback ? 2 : 1)
      end
    end

    # A response predicate is application code, not part of the masked queue commit.
    [false, true].each do |split|
      it "cancels a blocked response predicate and releases the publish lock (split: #{split})" do
        entered = Queue.new
        release = Queue.new
        sent = []
        checks = 0
        response = Object.new
        response.define_singleton_method(:success?) do
          checks += 1
          entered << true
          release.pop
          true
        end
        responses = split ? [OpenStruct.new(success?: true), response] : [response]
        context = split ? split_publish_context(recording_publisher(sent, responses)) :
          lone_publish_context(recording_publisher(sent, responses))
        stop = Class.new(StandardError)
        worker = Thread.new do
          context.publish
        rescue stop
          :cancelled
        end
        Timeout.timeout(5) { entered.pop }
        worker.raise(stop.new)
        stopped = worker.join(0.5)
        release << true
        worker.join(5)
        expect(stopped).not_to be_nil, "response predicate deferred cancellation"
        expect(worker.value).to eq(:cancelled)
        expect(checks).to eq(1)
        expect(context.pending_count).to eq(split ? 1 : 2)
        context.publish
        expect(context.pending_count).to eq(0)
        expect(sent.flat_map { |_, goals| goals || [] }).to eq(split ? ["goal"] : %w[goal goal])
      ensure
        release << true if release
        worker&.kill
        worker&.join(5)
      end
    end

    %i[success? exception].each do |predicate|
      it "lets Timeout cancel #{predicate} without reinspecting or dropping the request" do
        checks = 0
        response = Object.new
        response.define_singleton_method(predicate) do
          checks += 1
          sleep 5
          predicate == :success?
        end
        context = lone_publish_context(recording_publisher([], [response]))
        expect { Timeout.timeout(0.03) { context.publish } }.to raise_error(Timeout::Error)
        expect([checks, context.pending_count]).to eq([1, 2])
        context.publish
        expect(context.pending_count).to eq(0)
      end
    end

    it "cancels inspection in handoff cleanup without applying close's rejection drop" do
      entered = Queue.new
      release = Queue.new
      response = Object.new
      response.define_singleton_method(:success?) do
        entered << true
        release.pop
        true
      end
      context = lone_publish_context(recording_publisher([], [response]))
      trace, stop = raise_at_classification(1)
      worker = Thread.new do
        trace.enable(target_thread: Thread.current) { context.close }
      rescue stop
        :cancelled
      end
      Timeout.timeout(5) { entered.pop }
      worker.raise(stop.new)
      stopped = worker.join(0.5)
      release << true
      worker.join(5)
      expect(stopped).not_to be_nil
      expect(context.pending_count).to eq(2)
      context.close
      expect(context.closed?).to be(true)
    ensure
      trace&.disable
      release << true if release
      worker&.kill
      worker&.join(5)
    end

    it "applies a known acceptance when cancellation lands before its queue mask" do
      sent = []
      checks = 0
      response = Object.new
      response.define_singleton_method(:success?) { checks += 1; true }
      context = lone_publish_context(recording_publisher(sent, [response]))
      source, start = Context.instance_method(:publish_with_switchbacks).source_location
      lines = File.readlines(source)
      found = (start...lines.length).find do |n|
        l = lines[n]
        l.strip == "Thread.handle_interrupt(DEFER_INTERRUPTS) do" && l.start_with?("          ") && !l.start_with?("            ")
      end
      raise "line not found in publish_with_switchbacks" if found.nil?

      line = found + 1
      stop = Class.new(StandardError)
      trace = TracePoint.new(:line) do |tp|
        next unless tp.path == source && tp.lineno == line

        trace.disable
        raise stop
      end
      trace.enable
      expect { context.publish }.to raise_error(stop)
      trace.disable
      expect([checks, context.pending_count]).to eq([1, 0])
      context.publish
      expect(sent.length).to eq(1)
    ensure
      trace&.disable
    end

    it "keeps the caller's deferred mask during response inspection" do
      observed = []
      me = Thread.current
      stop = Class.new(StandardError)
      response = Object.new
      # The interrupt posted during inspection is delivered only once the caller's mask ends.
      response.define_singleton_method(:success?) do
        Thread.new { me.raise(stop.new) }.join
        observed << :inspected
        true
      end
      sent = []
      context = lone_publish_context(recording_publisher(sent, [response]))
      expect do
        Thread.handle_interrupt(stop => :never) do
          context.publish
          observed << :published
        end
      end.to raise_error(stop)
      expect(observed).to eq(%i[inspected published])
      expect(context.pending_count).to eq(0)
    end

    [false, true].each do |accepted|
      [false, true].each do |split|
        it "finalizes by the applied delivery verdict (accepted: #{accepted}, split: #{split})" do
          sent = []
          checks = 0
          response = Object.new
          response.define_singleton_method(:success?) do
            checks += 1
            checks == 1 ? accepted : !accepted
          end
          response.define_singleton_method(:status) { 503 }
          responses = split ? [OpenStruct.new(success?: true), response] : [response]
          context = split ? split_publish_context(recording_publisher(sent, responses)) :
            lone_publish_context(recording_publisher(sent, responses))
          if accepted
            expect { context.finalize }.not_to raise_error
            expect([context.closed?, context.pending_count]).to eq([true, 0])
          else
            expect { context.finalize }.to raise_error(StandardError, /503/)
            expect([context.closed?, context.pending_count]).to eq([false, split ? 1 : 2])
          end
          expect(checks).to eq(1)
          expect(sent.length).to eq(split ? 2 : 1)
          unless accepted
            context.finalize
            expect(context.closed?).to be(true)
          end
        end
      end

      it "returns the raw publisher response (accepted: #{accepted})" do
        response = OpenStruct.new(success?: accepted, status: 503)
        context = lone_publish_context(recording_publisher([], [response]))
        expect(context.publish).to equal(response)
      end
    end

    # The depth [root].to_json would give the value at each path; the request nests it deeper.
    { "city" => 1, "geo/city" => 2, "geo/0/city" => 3 }.each do |path, shallow_depth|
      it "uses the request JSON depth for a String subclass at #{path}" do
        depth_sensitive = Class.new(String) do
          define_method(:to_json) do |state = nil|
            (state && state.depth == shallow_depth ? "Lisboa" : "Faro").to_json(state)
          end
        end
        value = depth_sensitive.new("Lisboa")
        root = path == "city" ? value : path == "geo/city" ? { "city" => value } : [{ "city" => value }]
        bodies = []
        context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => path },
                                             switchbackClusterValues: ["Lisboa"])],
                                 attributes: { path.split("/").first => root }, publisher: json_publisher(bodies))
        context.treatment("exp_sb")
        expect(context.pending_count).to eq(0)
        admitted = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => path },
                                              switchbackClusterValues: ["Faro"])],
                                  attributes: { path.split("/").first => root }, publisher: json_publisher(bodies))
        expect(admitted.treatment("exp_sb")).to eq(draw("Faro", 0, SEED_HI, SEED_LO, 2))
        admitted.publish
        expect(bodies.last["exposures"].first["eligible"]).to be(true)
      end
    end

    it "uses the request JSON depth for a String subclass attribute name" do
      depth_name = Class.new(String) do
        def to_json(state = nil)
          (state && state.depth == 1 ? "town" : "city").to_json(state)
        end
      end
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
      context.set_attribute(depth_name.new("town"), "Lisboa")
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      context.publish
      expect(credited_clusters(bodies)).to eq(["Lisboa"])
    end

    def row_editing_publisher(&edit)
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        edit.call(event.attributes) unless event.attributes.nil?
        OpenStruct.new(success?: true)
      end
      publisher
    end

    # A publish passes the context's own rows, as 1.4.0 did.
    it "passes the context's own rows when no switchback is served" do
      seen = nil
      publisher = row_editing_publisher { |rows| seen = rows }
      context = create_context([unit_experiment(2, "exp_unit")], attributes: { "tier" => "gold" }, publisher: publisher)
      context.track("goal")
      context.publish
      expect(seen).to equal(context.send(:attributes))
    end

    # Without switchbacks too, finalize acts on its publish's one verdict of a response.
    [[false, true], [true, false]].each do |first, second|
      it "finalizes an ordinary publish by its one verdict (#{first} then #{second})" do
        checks = 0
        response = Object.new
        response.define_singleton_method(:success?) do
          checks += 1
          checks == 1 ? first : second
        end
        response.define_singleton_method(:status) { 503 }
        context = create_context([unit_experiment(2, "exp_unit")], publisher: recording_publisher([], [response]))
        context.treatment("exp_unit")
        if first
          context.finalize
          expect([context.finalized?, context.pending_count]).to eq([true, 0])
        else
          expect { context.finalize }.to raise_error(StandardError)
          expect([context.finalized?, context.pending_count]).to eq([false, 1])
        end
        expect(checks).to eq(1)
      end
    end

    # Without switchbacks, a rejected response whose status accessor raises fails publish as in 1.4.0.
    it "raises a status accessor error from an ordinary rejected publish" do
      response = Object.new
      response.define_singleton_method(:success?) { false }
      response.define_singleton_method(:status) { raise ArgumentError, "no status" }
      context = create_context([unit_experiment(2, "exp_unit")], publisher: recording_publisher([], [response]))
      context.track("goal")
      expect { context.publish }.to raise_error(ArgumentError, "no status")
      expect(context.pending_count).to eq(1)
    end
  end
end
