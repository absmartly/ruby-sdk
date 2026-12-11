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

    # A Hash subclass and an identity-compared Hash, whose keys dup doesn't copy: an earlier
    # request's publisher renaming the key can't change a later exposure request.
    { "a Hash subclass" => -> { Class.new(Hash).new }, "an identity-compared Hash" => -> { {}.compare_by_identity } }
      .each do |kind, build|
        it "keeps nested cluster keys of #{kind} independent across planned requests" do
          bodies = []
          publisher = json_publisher(bodies)
          allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
            result = original.call(c, event)
            if event.goals
              event.attributes.each do |a|
                a.value.each_key { |k| k.replace("other") unless k.frozen? } if a.value.is_a?(Hash)
              end
            end
            result
          end
          context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                                   attributes: {}, publisher: publisher)
          clock.now = ANCHOR + 10
          region = build.call
          # A String subclass key: a Hash (or subclass) copies only plain String keys itself.
          region[Class.new(String).new("city")] = +"Lisboa"
          context.set_attribute("region", region)
          expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
          context.set_attribute("region", { "city" => +"Faro" })
          context.track("goal")
          context.publish
          exposure_body = bodies.find { |b| b["exposures"] }
          regions = exposure_body["attributes"].select { |a| a["name"] == "region" }.map { |a| a["value"] }
          expect(regions.first).to eq("city" => "Lisboa")
        end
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

    # A key refill that fails part-way (here an unrelated key whose dup raises; Jervasion's case was a
    # Hash subclass whose default needs a key) keeps the copied cluster value, so the goal callback
    # can't change the later exposure's. A Hash subclass whose default needs a key is copied too.
    # Subclasses overriding the Hash methods the copy uses (each_pair, each_key, replace, default_proc)
    # don't change it: the copy calls Hash's own.
    [
      ["an unrelated key whose dup raises", Hash, Class.new(String) { define_method(:dup) { raise "no dup" } }],
      ["a Hash subclass whose default needs a key",
       Class.new(Hash) { define_method(:default) { |key| super(key) } }, Class.new(String)],
      ["a Hash subclass whose each_pair yields nothing",
       Class.new(Hash) { define_method(:each_pair) { |&_block| self } }, Class.new(String)],
      ["a Hash subclass whose each_key yields nothing",
       Class.new(Hash) { define_method(:each_key) { |&_block| [].each } }, Class.new(String)],
      ["a Hash subclass whose replace raises",
       Class.new(Hash) { define_method(:replace) { |_other| raise "no replace" } }, Class.new(String)],
      ["a Hash subclass whose default_proc raises",
       Class.new(Hash) { define_method(:default_proc) { raise "no default_proc" } }, Class.new(String)]
    ].each do |label, region_class, other_key_class|
      it "keeps copied cluster values when copying the keys meets #{label}" do
        bodies = []
        publisher = json_publisher(bodies)
        allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
          result = original.call(c, event)
          if event.goals
            event.attributes.each { |a| a.value["city"].replace("Porto") if a.value.is_a?(Hash) && a.value["city"] }
          end
          result
        end
        context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                                 attributes: {}, publisher: publisher)
        clock.now = ANCHOR + 10
        region = region_class.new
        region["city"] = +"Lisboa"
        region[other_key_class.new("other")] = 1
        context.set_attribute("region", region)
        expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
        context.set_attribute("region", { "city" => +"Faro" })
        context.track("goal")
        context.publish
        expect(bodies.length).to eq(2)
        expect(credited_region_cities(bodies)).to eq(["Lisboa"])
      end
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

    it "propagates a caller Timeout from copying a split snapshot" do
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

    [
      ["raises", proc { raise "no dup" }],
      ["returns the key itself", proc { self }]
    ].each do |label, dup|
      it "keeps the checked cluster key when an unrelated key's dup #{label}" do
        bad_key = Class.new(String) { define_method(:dup, &dup) }
        bodies = []
        raw_bodies = []
        publisher = json_publisher(bodies, raw_bodies)
        allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
          result = original.call(c, event)
          if event.goals
            event.attributes.each do |a|
              next unless a.value.is_a?(Hash)

              a.value.each_key do |k|
                k.replace("city") if k == "unrelated" && !k.frozen?
              end
            end
          end
          result
        end
        context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                                 attributes: {}, publisher: publisher)
        clock.now = ANCHOR + 10
        region = { Class.new(String).new("city") => +"Lisboa", bad_key.new("unrelated") => +"Porto" }
        context.set_attribute("region", region)
        expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
        context.set_attribute("region", { "city" => +"Faro" })
        context.track("goal")
        context.publish
        expect(bodies.length).to eq(2)
        expect(credited_region_cities(bodies)).to eq(["Lisboa"])
        exposure_body = bodies.find { |body| body["exposures"] }
        expect(raw_bodies.last.scan('"city"').length).to eq(1)
        expect(exposure_body["attributes"].find { |a| a["name"] == "region" }["value"]).to include("unrelated" => "Porto")
      end
    end

    # Copied keys keep the original wire fields: a key whose to_s names another key's Ruby text doesn't
    # merge with it, so the cluster served is the one the original attribute serializes.
    it "keeps distinct JSON keys distinct when copying keys whose to_s differs from their text" do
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

    it "isolates a frozen plain String key with a mutable singleton to_s" do
      text = +"city"
      key = +"city"
      key.define_singleton_method(:to_s) { text }
      key.freeze
      copy = context_for_copy.send(:copy_attribute_value, { key => 1 })
      text.replace("town")
      expect(copy.to_json).to eq("{\"city\":1}")
    end

    it "isolates a frozen String subclass key whose to_s text can change" do
      text = +"city"
      key = Class.new(String) { define_method(:to_s) { text } }.new("city").freeze
      copy = context_for_copy.send(:copy_attribute_value, { key => 1 })
      text.replace("town")
      expect(copy.to_json).to eq("{\"city\":1}")
    end

    it "copies keys whose to_s differs from their text as frozen plain Strings of their JSON text" do
      named = ->(text, json) { Class.new(String) { define_method(:to_s) { json } }.new(text) }
      original = { named.call("a", "city") => +"Lisboa", named.call("b", "zone") => +"Porto", "tier" => 1 }
      copy = context_for_copy.send(:copy_attribute_value, original)
      expect(copy.to_json).to eq(original.to_json)
      copy.each_key do |key|
        expect(original.keys.any? { |k| k.equal?(key) && !k.frozen? }).to be(false)
        expect([key.class, key.frozen?]).to eq([String, true])
      end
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

    it "keeps distinct wire fields for same-text keys with different to_s values" do
      key = Class.new(String) do
        define_method(:to_s) { @wire }
        attr_writer :wire
      end
      first = key.new("same"); first.wire = "zone"
      second = key.new("same"); second.wire = "city"
      original = {}.compare_by_identity
      original[first] = +"Porto"
      original[second] = +"Lisboa"
      copy = context_for_copy.send(:copy_attribute_value, original)
      expect(JSON.parse(copy.to_json)).to eq("zone" => "Porto", "city" => "Lisboa")
      expect(copy.keys.map(&:to_s)).to eq(%w[zone city])
      expect(copy.keys.map { |k| k.frozen? }).to all(be(true))
    end

    it "propagates a Timeout raised while materializing a custom wire value" do
      context = context_for_copy
      deadline = Class.new(Timeout::Error)
      allow(Absmartly::Switchback).to receive(:attribute_json).and_raise(deadline)
      expect { context.send(:materialize_wire_field, Object.new, :value, nil) }.to raise_error(deadline)
    end

    it "keeps a custom Hash serializer's ordinary lookup when copied keys would merge" do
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

    it "keeps the checked cluster when an earlier publisher renames keys that compare by identity" do
      bodies = []
      raw_bodies = []
      publisher = json_publisher(bodies, raw_bodies)
      allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
        result = original.call(c, event)
        if event.goals
          event.attributes.each do |a|
            next unless a.value.is_a?(Hash)

            a.value.each_key { |k| k.replace("city") if k == "unrelated" && !k.frozen? }
          end
        end
        result
      end
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      identity_key = Class.new(String) do
        define_method(:hash) { object_id }
        define_method(:eql?) { |other| equal?(other) }
      end
      region = { identity_key.new("city") => +"Lisboa", identity_key.new("unrelated") => +"Porto",
                 identity_key.new("unrelated") => +"Braga" }
      context.set_attribute("region", region)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      context.set_attribute("region", { "city" => +"Faro" })
      context.track("goal")
      context.publish
      expect(bodies.length).to eq(2)
      expect(credited_region_cities(bodies)).to eq(["Lisboa"])
      expect(raw_bodies.last.scan('"city"').length).to eq(1)
      expect(region.keys.map(&:to_s)).to eq(%w[city unrelated unrelated])
    end

    # The same for a custom-JSON root's copied key, which also keeps its own text.
    [["a plain Hash", false], ["a custom-JSON Hash", true]].each do |label, custom|
      it "copies a key's JSON text without freezing or sharing the key's own to_s (#{label})" do
        text = +"zone"
        key = Class.new(String) { define_method(:to_s) { text } }.new("other")
        original = { key => 1 }
        original.define_singleton_method(:to_json) { |*| transform_keys(&:to_s).to_json } if custom
        copy = context_for_copy.send(:copy_attribute_value, original)
        expect(text.frozen?).to be(false)
        expect(copy.keys[0].to_s).to eq("zone")
        expect(copy.keys[0].to_s.equal?(text)).to be(false)
        text.replace("town")
        expect(copy.to_json).to eq('{"zone":1}')
      end
    end

    it "keeps the class, default and comparison mode of a copied Hash" do
      key = Class.new(String) { define_method(:to_s) { "zone" } }
      original = Class.new(Hash).new { |_h, k| "default #{k}" }
      original[key.new("internal")] = 1
      identity = Class.new(Hash).new.compare_by_identity
      identity[key.new("internal")] = 2
      [original, identity].each do |hash|
        copy = context_for_copy.send(:copy_attribute_value, hash)
        expect([copy.class, copy.compare_by_identity?]).to eq([hash.class, hash.compare_by_identity?])
        expect(copy.to_json).to eq(hash.to_json)
      end
      expect(context_for_copy.send(:copy_attribute_value, original)[:missing]).to eq("default missing")
    end

    it "keeps a field whose key overrides method" do
      town = +"town"
      town.define_singleton_method(:method) { |_name| raise NameError, "no method" }
      town.freeze
      original = { Class.new(String).new("city") => +"Lisboa", town => +"Faro" }
      copy = context_for_copy.send(:copy_attribute_value, original)
      expect(JSON.parse(copy.to_json)).to eq("city" => "Lisboa", "town" => "Faro")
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

    it "keeps a frozen plain key itself, and copies one with its own to_s" do
      plain = "city"
      custom = +"zone"
      custom.define_singleton_method(:to_s) { "zone" }
      custom.freeze
      copy = context_for_copy.send(:copy_attribute_value, { plain => 1, custom => 2 })
      expect(copy.keys[0]).to equal(plain)
      expect(copy.keys[1]).not_to equal(custom)
      expect(copy.to_json).to eq('{"city":1,"zone":2}')
    end

    it "copies a frozen plain key overriding method and its own to_s, keeping its field" do
      town = +"internal"
      town.define_singleton_method(:method) { |_name| raise NameError, "no method" }
      town.define_singleton_method(:to_s) { "town" }
      town.freeze
      original = {}.compare_by_identity
      original[Class.new(String).new("city")] = +"Lisboa"
      original[town] = +"Faro"
      copy = context_for_copy.send(:copy_attribute_value, original)
      expect(JSON.parse(copy.to_json)).to eq(JSON.parse(original.to_json))
      expect(copy.keys).not_to include(satisfy { |k| k.equal?(town) })
    end

    it "detects a custom-JSON value whose method raises" do
      value = +"city"
      value.define_singleton_method(:method) { |_name| raise NameError, "no method" }
      value.define_singleton_method(:to_json) { |*| '"zone"' }
      expect(context_for_copy.send(:custom_wire_value?, value)).to be(true)
    end

    it "copies a checked custom-JSON value whose rendering fails, sharing nothing" do
      region = { +"city" => +"Lisboa" }
      region.define_singleton_method(:to_json) { |*| raise "render failed" }
      snapshot = context_for_copy.send(:snapshot_value, region)
      expect(snapshot).not_to equal(region)
      expect(snapshot["city"]).not_to equal(region["city"])
    end

    it "propagates a caller Timeout from a cluster name's JSON" do
      deadline = Class.new(Timeout::Error)
      name = Class.new(String) { define_method(:to_json) { |*| raise deadline } }.new("city")
      expect { context_for_copy.send(:cluster_name, name) }.to raise_error(deadline)
    end

    it "keeps a period's checked custom-JSON value as rendered, whatever the caller changes later" do
      text = +"Lisboa"
      region = Object.new
      region.define_singleton_method(:to_json) { |*| { "city" => text }.to_json }
      bodies = []
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      slot = context.send(:switchback_slots).values.find(&:switchback)
      text.replace("Faro")
      expect(slot.serving_attributes.find { |a| a.name == "region" }.value).to eq("city" => "Lisboa")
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

    # The edit rewrites the wire text a key's to_s returns, found by the row's published name, as a
    # configured serializer normalizing outbound keys would.
    [["goal-only", false, 0], ["split, in the batch request", true, 0], ["split, in the fallback request", true, 1]]
      .each do |label, split, edited_request|
      it "keeps another installed switchback's key when a configured serializer edits it (#{label})" do
        wire = +"city"
        key = Class.new(String) { define_method(:to_s) { wire } }.new("city")
        requests = 0
        edit = lambda do |event|
          index = requests
          requests += 1
          next unless index == edited_request

          row = event.attributes.find { |a| a.name.to_s == "region" }
          row.value.each_key { |k| k.to_s.replace("town") if k.to_s == "city" && !k.to_s.frozen? }
        end
        puts = []
        context = create_context([switchback, switchback(2, "exp_region", "region/city")], attributes: {},
                                 publisher: configured_client_publisher(stamping_serializer(edit), puts))
        clock.now = ANCHOR + 10
        context.set_attribute("city", +"Lisboa")
        context.set_attribute("region", { key => +"Lisboa" })
        if split
          context.treatment("exp_sb")
          context.set_attribute("city", +"Faro")
        end
        context.track("goal")
        context.publish
        expect(requests).to eq(split ? 2 : 1)
        expect(wire).to eq("city")
        expect(context.treatment("exp_region")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
        expect(context.pending_count).to eq(1)
      end
    end

    it "keeps a typed metadata Hash's siblings independent across split requests" do
      meta = { "at" => Time.at(0).utc, "data" => +"original" }
      bodies = []
      publisher = json_publisher(bodies)
      allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
        result = original.call(c, event)
        event.attributes.find { |a| a.name == "meta" }.value["data"].replace("changed") if event.goals
        result
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      context.set_attribute("meta", meta)
      context.treatment("exp_sb")
      context.set_attribute("city", +"Faro")
      context.track("goal")
      context.publish
      expect(bodies.length).to eq(2)
      expect(bodies.map { |b| b["attributes"].find { |a| a["name"] == "meta" }["value"]["data"] }).to eq(%w[original original])
      expect(meta["data"]).to eq("original")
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

    # A custom-JSON installed root's changing keys are replaced by their own text, so its serializer still
    # finds them and an earlier publisher's rename can't reach the caller's Hash or the next read.
    [
      ["a Hash subclass's to_json", false],
      ["a singleton to_json", true]
    ].each do |label, singleton|
      it "keeps a custom-JSON installed root's keys from a goal-only publisher rename (#{label})" do
        key = Class.new(String).new("city")
        writer = ->(hash) { hash.transform_keys(&:to_s).to_json }
        region = singleton ? {} : Class.new(Hash) { define_method(:to_json) { |*| writer.call(self) } }.new
        region.define_singleton_method(:to_json) { |*| writer.call(self) } if singleton
        region[key] = +"Lisboa"
        publisher = json_publisher([])
        copied_frozen = nil
        allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
          result = original.call(c, event)
          row = event.attributes.find { |a| a.name.to_s == "region" }
          copied_frozen = row.value.keys.all?(&:frozen?) if event.goals
          row.value.each_key { |k| k.replace("town") if k == "city" && !k.frozen? } if event.goals
          result
        end
        context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                                 attributes: {}, publisher: publisher)
        clock.now = ANCHOR + 10
        context.set_attribute("region", region)
        context.track("goal")
        context.publish
        expect(copied_frozen).to be(true)
        expect(key).to eq("city")
        expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
        expect(context.pending_count).to eq(1)
      end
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

    # An installed root whose class overrides method or singleton_methods is still inspected through
    # Object's own, so it is copied, not handed out as the caller's object.
    %i[method singleton_methods].each do |overridden|
      it "copies an installed root whose class overrides #{overridden}" do
        region = Class.new(Hash) do
          define_method(overridden) { |*| raise "no #{overridden}" }
          define_method(:to_json) { |*args| { "city" => self["city"] }.to_json(*args) }
        end.new
        region["city"] = +"Lisboa"
        copy = context_for_copy.send(:copy_attribute_value, region)
        expect(copy).not_to equal(region)
        expect(copy.to_json).to eq('{"city":"Lisboa"}')
        expect(copy["city"]).not_to equal(region["city"])
      end
    end

    # An installed root's copy keeps fields its keys' own comparison keeps apart, and a hook from a module
    # the value was extended with: both through a real Client on a goal-only close.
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

    # The class it reports includes the module, so only Object's own class tells the hook is per object.
    it "detects an extended to_json on an installed root whose class overrides class" do
      hook = Module.new { define_method(:to_json) { |*args| { "city" => "Lisboa" }.to_json(*args) } }
      claimed = Class.new(Hash) { include hook }
      region = Class.new(Hash) { define_method(:class) { claimed } }.new
      region["city"] = +"raw"
      region.extend(hook)
      copy = context_for_copy.send(:copy_attribute_value, region)
      expect(copy).not_to equal(region)
      expect(copy.to_json).to eq('{"city":"Lisboa"}')
    end

    # A copied custom-JSON root's keys compare by value: a serializer looking a key up by an equal copy, or
    # filtering by plain text, still finds it.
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

    # A key class that compares by wire name rejects a plain String of its own text; the copy must too.
    def wire_compared_key(text, wire)
      key = Class.new(String) do
        attr_accessor :w

        define_method(:to_s) { w }
        define_method(:hash) { w.hash }
        define_method(:eql?) { |other| other.respond_to?(:w) && other.w == w }
      end.new(text)
      key.w = wire
      key
    end

    it "keeps a plain key apart from a copied key whose own comparison rejects plain Strings" do
      region = { "internal" => +"P" }
      region[wire_compared_key("internal", "city")] = +"S"
      region.define_singleton_method(:to_json) { |*args| transform_keys(&:to_s).to_json(*args) }
      expect(region.size).to eq(2)
      copy = context_for_copy.send(:copy_attribute_value, region)
      expect(copy.size).to eq(2)
      expect(copy.to_json).to eq(region.to_json)
    end

    it "filters a copied key out by plain text when the caller's key rejected plain Strings" do
      region = { wire_compared_key("city", "city") => +"Lisboa" }
      region.define_singleton_method(:to_json) { |*args| slice(*(keys & ["city"])).transform_keys(&:to_s).to_json(*args) }
      expect(region.to_json).to eq("{}")
      copy = context_for_copy.send(:copy_attribute_value, region)
      expect(copy.to_json).to eq("{}")
    end

    it "finds a copied key by its own text when its wire name differs" do
      region = { Class.new(String) { define_method(:to_s) { "city" } }.new("internal") => +"Lisboa" }
      region.define_singleton_method(:to_json) { |*args| transform_keys(&:to_s).to_json(*args) }
      copy = context_for_copy.send(:copy_attribute_value, region)
      expect(copy["internal"]).to eq("Lisboa")
      expect(copy.to_json).to eq('{"city":"Lisboa"}')
    end

    # The copied key compares as the caller's: a comparison with a plain String that raises still
    # raises, so a serializer recovering from it writes what it wrote for the caller's object.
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

    # The copied key has its own copy of the key's mutable state, so a later edit to the caller's key
    # can't change what the copy writes; a key that can't be cloned still writes its field.
    it "gives a custom-JSON root's copied key its own state" do
      key = Class.new(String) do
        attr_reader :tag

        define_method(:initialize) { |text, tag| super(text) && (@tag = tag) }
      end.new("city", +"primary")
      region = { key => +"Lisboa" }
      region.define_singleton_method(:to_json) { |*args| transform_keys(&:tag).to_json(*args) }
      copy = context_for_copy.send(:copy_attribute_value, region)
      key.tag.replace("other")
      expect(copy.to_json).to eq('{"primary":"Lisboa"}')
    end

    it "keeps a custom-JSON root's field when its key can't be cloned" do
      key = Class.new(String) { define_method(:initialize_clone) { |*| raise "no clone" } }.new("city")
      region = { key => +"Lisboa" }
      region.define_singleton_method(:to_json) { |*args| transform_keys(&:to_s).to_json(*args) }
      copy = context_for_copy.send(:copy_attribute_value, region)
      expect(copy).not_to equal(region)
      expect(copy.to_json).to eq('{"city":"Lisboa"}')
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

    it "copies an installed root whose class undefines to_json but which has its own" do
      region = Class.new(Hash) { undef_method :to_json }.new
      region["city"] = +"Lisboa"
      region.define_singleton_method(:to_json) { |*args| { "city" => self["city"] }.to_json(*args) }
      raw_bodies = []
      publisher = json_publisher([], raw_bodies)
      allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
        result = original.call(c, event)
        event.attributes.find { |a| a.name.to_s == "region" }.value["city"].replace("Faro") if event.goals
        result
      end
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("region", region)
      context.track("goal")
      context.publish
      expect(raw_bodies.last).to include('"name":"region","value":{"city":"Lisboa"}')
      expect(region["city"]).to eq("Lisboa")
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
    end

    # The hook check goes through Module's own instance_method, so a class overriding it can't change it.
    it "detects a per-object to_json on a value whose class overrides instance_method" do
      region = Class.new(Hash) do
        define_singleton_method(:instance_method) { |_name| raise "no instance_method" }
      end.new
      region["city"] = +"raw"
      region.extend(Module.new { define_method(:to_json) { |*args| { "city" => "Lisboa" }.to_json(*args) } })
      copy = context_for_copy.send(:copy_attribute_value, region)
      expect(copy).not_to equal(region)
      expect(copy.to_json).to eq('{"city":"Lisboa"}')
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

    it "scans a cluster source Array or Hash through its class's own traversal" do
      list = Class.new(Array) { define_method(:any?) { |*| raise "no any?" } }.new([+"ok"])
      table = Class.new(Hash) { define_method(:any?) { |*| raise "no any?" } }.new
      table["city"] = +"ok"
      expect(context_for_copy.send(:custom_wire_value?, list)).to be(false)
      expect(context_for_copy.send(:custom_wire_value?, table)).to be(false)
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

    it "writes a checked cluster attribute's custom-JSON name as rendered when it was checked" do
      name_class = Class.new(String) do
        attr_accessor :wire

        define_method(:to_json) { |*args| wire.to_json(*args) }
      end
      name = name_class.new("city")
      name.wire = +"city"
      bodies = []
      publisher = json_publisher(bodies)
      allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
        result = original.call(c, event)
        name.wire.replace("town") if event.goals
        result
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute(name, +"Lisboa")
      context.treatment("exp_sb")
      context.set_attribute("city", +"Faro")
      context.track("goal")
      context.publish
      exposure_body = bodies.find { |body| body["exposures"] }
      expect(exposure_body["attributes"].map { |a| a["name"] }).to eq(["city"])
    end

    # An uncopyable key is never shared; one with no String text, or whose to_s raises, is left out.
    [
      ["dup returns the key itself", proc { define_method(:dup) { self } }, true],
      ["to_s returns itself", proc { define_method(:to_s) { self } }, true],
      ["to_s returns a Symbol", proc { define_method(:to_s) { :unrelated } }, false],
      ["to_s returns a non-String with to_str",
       proc { define_method(:to_s) { Object.new.tap { |o| o.define_singleton_method(:to_str) { "unrelated" } } } },
       false],
      ["frozen? raises", proc { define_method(:frozen?) { raise "no frozen?" } }, true],
      ["is_a? is false", proc { define_method(:is_a?) { |_klass| false } }, true],
      ["to_s raises", proc { define_method(:to_s) { raise "no to_s" } }, false]
    ].each do |label, extra, kept|
      it "never shares an uncopyable key whose #{label}" do
        bad_key = Class.new(String) do
          define_method(:dup) { raise "no dup" }
          class_eval(&extra)
        end.new("unrelated")
        copy = context_for_copy.send(:copy_attribute_value, { "city" => +"Lisboa", bad_key => +"Porto" })
        copied_key = copy.keys.find { |k| k.to_s == "unrelated" || k.equal?(bad_key) }
        expect(copied_key.equal?(bad_key)).to be(false)
        expect(copy.key?("unrelated")).to be(kept)
        expect(copy["city"]).to eq("Lisboa")
      end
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

    # The key copy keeps a Hash's default value and default proc.
    it "keeps a Hash's default and default proc when copying its keys" do
      key = Class.new(String).new("city")
      with_default = Hash.new(:missing)
      with_default[key] = +"Lisboa"
      with_proc = Hash.new { |_h, k| "default #{k}" }
      with_proc[Class.new(String).new("city")] = +"Lisboa"
      helper = Context.allocate
      expect(helper.send(:copy_attribute_value, with_default)[:other]).to eq(:missing)
      expect(helper.send(:copy_attribute_value, with_proc)[:other]).to eq("default other")
    end

    # A subclass overriding the Hash methods the key copy uses still gets its own keys, with its default:
    # the copy calls Hash's own each_key, each_pair, replace, clear and store, and never default or
    # default_proc.
    {
      "each_key" => -> { Class.new(Hash) { define_method(:each_key) { |&_block| [].each } } },
      "each_pair" => -> { Class.new(Hash) { define_method(:each_pair) { |&_block| self } } },
      "default" => -> { Class.new(Hash) { define_method(:default) { |key| super(key) } } },
      "default_proc" => -> { Class.new(Hash) { define_method(:default_proc) { raise "no default_proc" } } },
      "replace" => -> { Class.new(Hash) { define_method(:replace) { |_other| raise "no replace" } } }
    }.each do |method, build|
      it "gives a Hash subclass overriding #{method} its own keys in the copy" do
        key = Class.new(String).new("city")
        region = build.call.new(:missing)
        Hash.instance_method(:store).bind_call(region, key, +"Lisboa")
        copy = Context.allocate.send(:copy_attribute_value, region)
        copied_key = Hash.instance_method(:keys).bind_call(copy).first
        expect(copied_key).to eq("city")
        expect(copied_key).not_to equal(key)
        expect(Hash.instance_method(:default).bind_call(copy)).to eq(:missing)
      end
    end

    # Identity keys of equal text stay distinct entries in the copy, and none is shared.
    it "copies identity-compared Hash keys of equal text without merging or sharing them" do
      first = +"city"
      second = +"city"
      region = {}.compare_by_identity
      region[first] = +"Lisboa"
      region[second] = +"Faro"
      copy = Context.allocate.send(:copy_attribute_value, region)
      expect(copy.compare_by_identity?).to be(true)
      expect(copy.size).to eq(2)
      expect(copy.values.sort).to eq(%w[Faro Lisboa])
      expect(copy.keys.none? { |k| k.equal?(first) || k.equal?(second) }).to be(true)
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

    # A Hash keyed by a mutable String subclass: an earlier request's publisher renaming the key
    # can't change the checked cluster of a later exposure request.
    it "keeps nested cluster keys independent across planned requests" do
      key_class = Class.new(String)
      bodies = []
      publisher = json_publisher(bodies)
      allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
        result = original.call(c, event)
        if event.goals
          event.attributes.each do |a|
            next unless a.value.is_a?(Hash)

            a.value.each_key { |k| k.replace("other") if k.is_a?(key_class) }
          end
        end
        result
      end
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "region/city" })],
                               attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("region", { key_class.new("city") => +"Lisboa" })
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      context.set_attribute("region", { "city" => +"Faro" })
      context.track("goal")
      context.publish
      exposure_body = bodies.find { |b| b["exposures"] }
      regions = exposure_body["attributes"].select { |a| a["name"] == "region" }.map { |a| a["value"] }
      expect(regions.first).to eq("city" => "Lisboa")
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

    # A separate request carries copies of the served cluster values: a publisher that changes one
    # in place and rejects the request can't change the cluster the retry is credited to.
    it "keeps the served cluster when a publisher mutates a rejected separate request" do
      attempts = 0
      bodies = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        attempts += 1
        if event.exposures&.any?
          bodies << event.attributes.select { |a| a.name.to_s == "city" }.map { |a| a.value.dup }
          if attempts <= 2
            event.attributes.each { |a| a.value.replace("Faro") if a.value.is_a?(String) && a.value == "Lisboa" }
            next OpenStruct.new(success?: false, status: 503)
          end
        end
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      context.treatment("exp_sb")
      context.set_attribute("city", "Faro")
      context.track("goal")
      context.publish
      # The rejected exposure stays queued for the retry, and the retry sends it with Lisboa.
      expect(bodies).to eq([["Lisboa"]])
      expect(context.pending_count).to eq(1)
      context.publish
      expect(bodies).to eq([["Lisboa"], ["Lisboa"]])
      expect(context.pending_count).to eq(0)
      expect(context.send(:switchback_resolution_for_test, "exp_sb").serving.cluster_key).to eq("Lisboa")
    end

    # The batch snapshot copies attribute names too: renaming a set name in place after the check
    # can't change the request.
    it "publishes the attribute names the batch check saw" do
      captured = []
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_context, event|
        captured.concat(event.attributes&.map { |a| a.name.to_s.dup } || [])
        OpenStruct.new(success?: true)
      end
      name = +"city"
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute(name, "Lisboa")
      context.treatment("exp_sb")
      checked = false
      allow(context).to receive(:separate_switchback_exposures).and_wrap_original do |original, *args|
        result = original.call(*args)
        name.replace("region") unless checked
        checked = true
        result
      end
      context.publish
      expect(captured).to include("city")
      expect(captured).not_to include("region")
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

    # A cluster value the SDK could not copy (its dup raises) and the caller then changed in place:
    # the exposure is never sent with the changed cluster. It goes with the served one, or not at
    # all, and the failure is logged.
    it "never sends an exposure with a cluster the planner rejected" do
      undupable = Class.new(Hash) do
        def dup
          raise "no dup"
        end
      end
      geo = undupable.new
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
      undupable = Class.new(Hash) { define_method(:dup) { raise "no dup" } }
      geo = undupable.new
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

    # The read's snapshot copies a cluster source named in UTF-16 too.
    it "keeps a UTF-16-named cluster value served when the caller changes it in place" do
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: bodies_publisher(bodies))
      clock.now = ANCHOR + 10
      city = +"Lisboa"
      context.set_attribute("city".encode("UTF-16LE"), city)
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      city.replace("Faro")
      context.publish
      exposure_body = bodies.find { |names, _, _| names&.include?("exp_sb") }
      expect(exposure_body).not_to be_nil
      expect(exposure_body[2].select { |n, _, _| n == "city" }.map { |_, v, _| v }).to eq(["Lisboa"])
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
      undupable = Class.new(Hash) do
        def dup
          raise "no dup"
        end
      end
      geo = undupable.new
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
      undupable = Class.new(Hash) do
        def dup
          raise "no dup"
        end
      end
      geo = undupable.new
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
      undupable = Class.new(Hash) do
        def dup
          raise "no dup"
        end
      end
      geo = undupable.new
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

    # The snapshot decides which attributes are cluster sources by the name it publishes, so a name
    # renamed in place during the snapshot can't leave a published cluster value uncopied.
    it "classifies snapshot attributes by the copied name" do
      context = create_context([switchback], attributes: {})
      clock.now = ANCHOR + 10
      name = +"region"
      context.set_attribute(name, +"Lisboa")
      calls = 0
      allow(context).to receive(:copy_attribute_name).and_wrap_original do |original, n|
        copied = original.call(n)
        calls += 1
        name.replace("city") if n.equal?(name)
        copied
      end
      snapshot = context.send(:attributes_copying, Set["region"], clock.now)
      expect(calls).to eq(1)
      expect(snapshot[0].name).to eq("region")
      expect(snapshot[0].value).not_to equal(context.send(:attributes)[0].value)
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
      undupable = Class.new(Hash) do
        def dup
          raise "no dup"
        end
      end
      geo = undupable.new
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
      undupable = Class.new(Hash) do
        def dup
          raise "no dup"
        end
      end
      geos = [undupable.new, undupable.new]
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

    # The request carries the cluster value its check saw, even if the caller changes the set
    # String in place before dispatch.
    it "publishes the cluster value the batch check saw" do
      captured = []
      publisher = Object.new
      city = +"Lisboa"
      publisher.define_singleton_method(:publish) do |_context, event|
        captured << event.attributes&.map { |a| [a.name, a.value.dup] }
        OpenStruct.new(success?: true)
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", city)
      context.treatment("exp_sb")
      checked = false
      allow(context).to receive(:separate_switchback_exposures).and_wrap_original do |original, *args|
        result = original.call(*args)
        city.replace("Faro") unless checked
        checked = true
        result
      end
      context.publish
      expect(captured.flatten(1)).to include(["city", "Lisboa"])
      expect(captured.flatten(1)).not_to include(["city", "Faro"])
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

    # A new period copies only the cluster values it can select: the allocations of a long-running
    # context that writes its cluster each period grow linearly, not with the square of the periods.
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

    # A value set after the batch's first exposure, which a later exposure selects, is copied with
    # the batch: a caller changing it in place after the check can't change the cluster it publishes.
    it "copies a later exposure's cluster value in the batch body" do
      sent = []
      context = create_context([switchback], attributes: {}, publisher: recording_attributes_publisher(sent))
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      context.treatment("exp_sb")
      clock.now = ANCHOR + HOUR + 10
      faro = +"Faro"
      context.set_attribute("city", faro)
      context.treatment("exp_sb")
      checked = false
      allow(context).to receive(:separate_switchback_exposures).and_wrap_original do |original, *args|
        result = original.call(*args)
        faro.replace("Porto") unless checked
        checked = true
        result
      end
      context.publish
      expect(sent.flat_map(&:last)).to eq(%w[Lisboa Faro])
    end

    # A superseded attribute whose name is renamed in place is published under its new name: the
    # copy kept for it is dropped once the name changes.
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

    # A value kept uncopied once a later write superseded it is copied again for a slot whose read a
    # rewound clock puts before that write: the caller changing it in place can't change that slot.
    it "copies a superseded value again for a read before the write that superseded it" do
      context = create_context([switchback], attributes: {})
      clock.now = ANCHOR + 10
      lisboa = +"Lisboa"
      context.set_attribute("city", lisboa)
      clock.now = ANCHOR + HOUR + 10
      context.set_attribute("city", +"Faro")
      context.peek_treatment("exp_sb")
      clock.now = ANCHOR + 20
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 0, SEED_HI, SEED_LO, 2))
      lisboa.replace("Porto")
      expect(context.send(:switchback_resolution_for_test, "exp_sb").serving.cluster_key).to eq("Lisboa")
      snapshot = context.send(:switchback_resolution_for_test, "exp_sb").serving_attributes
      expect(snapshot.find { |a| a.set_at == ANCHOR + 10 }.value).to eq("Lisboa")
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

    # Changes a value in place once the batch's clusters were checked: a value the batch selects for
    # an exposure was copied, so the request still carries the checked one.
    def publish_changing_after_check(context, value, text)
      checked = false
      allow(context).to receive(:separate_switchback_exposures).and_wrap_original do |original, *args|
        result = original.call(*args)
        value.replace(text) unless checked
        checked = true
        result
      end
      context.publish
    end

    it "keeps a checked split exposure independent of an earlier goal callback's custom JSON state" do
      wire_string = Class.new(String) do
        attr_accessor :wire

        def to_json(*args)
          wire.to_json(*args)
        end
      end
      bodies = []
      city = wire_string.new("Lisboa")
      city.wire = +"Lisboa"
      publisher = json_publisher(bodies)
      allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
        result = original.call(c, event)
        event.attributes.find { |a| a.name == "other" }.value.wire.replace("Porto") if event.goals
        result
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", city)
      context.set_attribute("other", city)
      context.treatment("exp_sb")
      context.set_attribute("city", "Faro")
      context.track("goal")
      context.publish
      expect(bodies.length).to eq(2)
      expect(bodies.first["goals"].length).to eq(1)
      expect(credited_clusters(bodies)).to eq(["Lisboa"])
    end

    it "copies the earlier exposure's cluster value in a batch of two periods" do
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      lisboa = +"Lisboa"
      context.set_attribute("city", lisboa)
      context.treatment("exp_sb")
      clock.now = ANCHOR + HOUR + 10
      context.set_attribute("city", +"Faro")
      context.treatment("exp_sb")
      publish_changing_after_check(context, lisboa, "Porto")
      expect(credited_clusters(bodies)).to eq(%w[Lisboa Faro])
    end

    it "copies the later of two same-millisecond cluster values" do
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      faro = +"Faro"
      context.set_attribute("city", faro)
      context.treatment("exp_sb")
      publish_changing_after_check(context, faro, "Porto")
      expect(credited_clusters(bodies)).to eq(["Faro"])
    end

    it "copies a later exposure's value written after an earlier one superseded a value" do
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      clock.now += 1
      context.set_attribute("city", +"Faro")
      context.treatment("exp_sb")
      clock.now = ANCHOR + HOUR + 10
      braga = +"Braga"
      context.set_attribute("city", braga)
      context.treatment("exp_sb")
      publish_changing_after_check(context, braga, "Porto")
      expect(credited_clusters(bodies)).to eq(%w[Faro Braga])
    end

    # A value written after the batch's earliest exposure is copied even when an older value of the
    # same source is superseded: changing it in place after the check reaches no request.
    it "copies a value written after the earliest exposure in every request of a split batch" do
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      context.treatment("exp_sb")
      context.set_attribute("city", +"Faro")
      clock.now = ANCHOR + HOUR + 10
      braga = +"Braga"
      context.set_attribute("city", braga)
      clock.now += 1
      context.treatment("exp_sb")
      publish_changing_after_check(context, braga, "Porto")
      expect(bodies.length).to eq(2)
      expect(bodies.to_json).not_to include("Porto")
    end

    # A kept (superseded) value is reused only while the write that superseded it keeps its name: once
    # that name is renamed in place, the older value is selected again, and copied.
    it "copies a superseded value again once the write that superseded it is renamed" do
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      lisboa = +"Lisboa"
      context.set_attribute("city", lisboa)
      clock.now += 1
      faro_name = +"city"
      context.set_attribute(faro_name, +"Faro")
      clock.now = ANCHOR + HOUR + 10
      context.peek_treatment("exp_sb")
      faro_name.replace("town")
      clock.now = ANCHOR + 2 * HOUR + 10
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 2, SEED_HI, SEED_LO, 2))
      lisboa.replace("Porto")
      context.publish
      expect(credited_clusters(bodies)).to eq(["Lisboa"])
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

    # The snapshots a long-running context takes are not retained beyond its periods' slots.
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
      # Each period adds its one write and the kept attribute for the value it supersedes; no
      # snapshot copy is retained beyond that.
      expect(count.call - before).to be <= 2 * 200 + 20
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

    %i[set_at name value].each do |field|
      it "isolates a retained publisher attribute's #{field} from future periods" do
        bodies = []
        retained = nil
        publisher = json_publisher(bodies)
        allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
          result = original.call(c, event)
          retained ||= event.attributes.first
          result
        end
        context = create_context([switchback], attributes: {}, publisher: publisher)
        clock.now = ANCHOR + 10
        context.set_attribute("city", +"Lisboa")
        clock.now += 1
        context.set_attribute("city", +"Faro")
        context.treatment("exp_sb")
        context.publish
        case field
        when :set_at then retained.set_at += 2 * HOUR
        when :name then retained.name = "town"
        when :value then retained.value = "Porto"
        end
        clock.now = ANCHOR + 3 * HOUR + 10
        expect(context.treatment("exp_sb")).to eq(draw("Faro", 3, SEED_HI, SEED_LO, 2))
        context.publish
        expect(bodies.last["attributes"]).to eq(bodies.first["attributes"])
        expect(credited_clusters(bodies)).to eq(%w[Faro Faro])
      end
    end

    # The same when the publish itself first keeps the superseded record: two writes in the
    # exposure's millisecond after its read supersede the served value only in the batch.
    it "isolates a batch row whose superseded record the publish created" do
      bodies = []
      publisher = json_publisher(bodies)
      edited = false
      allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
        result = original.call(c, event)
        if !edited && event.goals
          edited = true
          event.attributes.first.set_at += 2 * HOUR
        end
        result
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      context.treatment("exp_sb")
      context.set_attribute("city", +"Faro")
      context.set_attribute("city", +"Braga")
      context.track("goal")
      context.publish
      expect(edited).to be(true)
      clock.now = ANCHOR + 4 * HOUR + 10
      expect(context.treatment("exp_sb")).to eq(draw("Braga", 4, SEED_HI, SEED_LO, 2))
    end

    # A publisher editing a delivered request's values in place, a current cluster value or a
    # superseded one, changes neither a later assignment nor a later request's attribution.
    it "isolates values a publisher edits in place from later periods" do
      bodies = []
      publisher = json_publisher(bodies)
      edited = false
      allow(publisher).to receive(:publish).and_wrap_original do |original, c, event|
        result = original.call(c, event)
        unless edited
          edited = true
          event.attributes.each { |a| a.value["city"].replace("Porto") if a.value.is_a?(Hash) }
        end
        result
      end
      context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "geo/city" })],
                               attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("geo", { "city" => +"Lisboa" })
      clock.now += 1
      context.set_attribute("geo", { "city" => +"Faro" })
      context.treatment("exp_sb")
      context.publish
      clock.now = ANCHOR + 3 * HOUR + 10
      expect(context.treatment("exp_sb")).to eq(draw("Faro", 3, SEED_HI, SEED_LO, 2))
      context.publish
      credited = bodies.map do |body|
        exposed_at = body["exposures"].first["exposedAt"]
        body["attributes"].select { |a| a["setAt"] <= exposed_at }.max_by { |a| a["setAt"] }["value"]["city"]
      end
      expect(credited).to eq(%w[Faro Faro])
    end

    it "copies a historical fallback before checking an exposure earlier than the slot read" do
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      city = +"Lisboa"
      context.set_attribute("city", city)
      clock.now = ANCHOR + 30
      context.set_attribute("city", +"Faro")
      context.peek_treatment("exp_sb")
      clock.now = ANCHOR + 20
      expect(context.treatment("exp_sb")).to eq(draw("Faro", 0, SEED_HI, SEED_LO, 2))
      context.set_attribute("city", +"Porto")
      city.replace("Faro")
      publish_changing_after_check(context, city, "Porto")
      expect(credited_clusters(bodies)).to eq(["Faro"])
    end

    it "rechecks the wire name of a superseder whose Ruby text is unchanged" do
      wire_name = Class.new(String) do
        attr_accessor :published_name

        def to_json(*args)
          (published_name || "city").to_json(*args)
        end
      end
      bodies = []
      context = create_context([switchback], attributes: {}, publisher: json_publisher(bodies))
      clock.now = ANCHOR + 10
      city = +"Lisboa"
      context.set_attribute("city", city)
      clock.now += 1
      name = wire_name.new("city")
      context.set_attribute(name, +"Faro")
      context.peek_treatment("exp_sb")
      name.published_name = "town"
      clock.now += HOUR
      expect(context.treatment("exp_sb")).to eq(draw("Lisboa", 1, SEED_HI, SEED_LO, 2))
      city.replace("Porto")
      context.publish
      expect(credited_clusters(bodies)).to eq(["Lisboa"])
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

    # Declared with the other ivars: added lazily by a context's first switchback publish, it would
    # change the context's object shape and slow its later reads.
    it "declares the superseded-attributes cache when the context is created" do
      context = create_context([switchback])
      expect(context.instance_variables).to include(:@superseded_attributes)
    end

    # A publisher that keeps or edits the attribute rows of any request it is given can't change a
    # later switchback period: Lisboa (variant 1) at +10, Faro (variant 0) at +11.
    def edited_rows_context(publisher)
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Lisboa")
      clock.now = ANCHOR + 11
      context.set_attribute("city", +"Faro")
      context
    end

    def row_editing_publisher(&edit)
      publisher = Object.new
      publisher.define_singleton_method(:publish) do |_c, event|
        edit.call(event.attributes) unless event.attributes.nil?
        OpenStruct.new(success?: true)
      end
      publisher
    end

    it "keeps a later period's cluster when a goal-only publish's rows are edited" do
      context = edited_rows_context(row_editing_publisher { |rows| rows.first.set_at += 2 * HOUR })
      context.track("goal")
      context.publish
      clock.now = ANCHOR + 3 * HOUR
      expect(context.treatment("exp_sb")).to eq(draw("Faro", 3, SEED_HI, SEED_LO, 2))
    end

    it "keeps a later period's cluster when a goal-only publish after a switchback publish is edited" do
      context = edited_rows_context(row_editing_publisher { |rows| rows.last.set_at += 5 * HOUR if rows.length == 2 })
      context.treatment("exp_sb")
      context.publish
      context.track("goal")
      context.publish
      clock.now = ANCHOR + 3 * HOUR
      expect(context.treatment("exp_sb")).to eq(draw("Faro", 3, SEED_HI, SEED_LO, 2))
    end

    it "keeps a later period's cluster when a non-cluster row of a switchback batch is renamed" do
      renamed = false
      publisher = row_editing_publisher do |rows|
        row = rows.find { |a| a.name.to_s == "region" }
        next if row.nil? || renamed

        renamed = true
        row.name = "city"
        row.set_at = ANCHOR + 12
      end
      context = create_context([switchback], attributes: {}, publisher: publisher)
      clock.now = ANCHOR + 10
      context.set_attribute("city", +"Faro")
      context.set_attribute("region", +"Lisboa")
      context.treatment("exp_sb")
      context.publish
      expect(renamed).to be(true)
      clock.now = ANCHOR + 3 * HOUR
      expect(context.treatment("exp_sb")).to eq(draw("Faro", 3, SEED_HI, SEED_LO, 2))
    end

    [false, true].each do |split|
      it "isolates in-place edits to request names and nested values (split: #{split})" do
        requests = 0
        publisher = row_editing_publisher do |rows|
          requests += 1
          rows.each do |row|
            row.name.replace("town") if row.name == "geo" && !row.name.frozen?
            row.value.fetch("city").replace("Lisboa") if row.value.is_a?(Hash)
            row.value.replace("changed") if row.name == "tier"
          end
        end
        context = create_context([switchback(path: nil, switchbackClusters: { UNIT_TYPE => "geo/city" })],
                                 attributes: {}, publisher: publisher)
        context.set_attribute(+"geo", { "city" => +"Faro" })
        context.set_attribute("tier", +"gold")
        if split
          context.treatment("exp_sb")
          context.set_attribute("geo", { "city" => +"Porto" })
        end
        context.track("goal")
        context.publish
        expect(requests).to eq(split ? 2 : 1)
        expect(context.get_attribute("tier")).to eq("gold")
        expect(context.get_attribute("geo")).to eq("city" => (split ? "Porto" : "Faro"))
        clock.now = ANCHOR + 3 * HOUR
        context.treatment("exp_sb")
        expect(context.send(:switchback_resolution_for_test, "exp_sb").serving.cluster_key).to eq(split ? "Porto" : "Faro")
      end
    end

    it "isolates in-place edits to array elements across publishes" do
      received = []
      publisher = row_editing_publisher do |rows|
        tags = rows.find { |row| row.name == "tags" }.value
        received << tags.map(&:dup)
        tags.first.replace("changed")
      end
      context = create_context([switchback], publisher: publisher)
      context.set_attribute("tags", [+"original"])
      %w[first second].each do |goal|
        context.track(goal)
        context.publish
        expect(context.get_attribute("tags")).to eq(["original"])
      end
      expect(received).to eq([["original"], ["original"]])
    end

    # Without switchbacks, a publish passes the context's rows as 1.4.0 did.
    it "passes the context's own rows when no switchback is served" do
      seen = nil
      publisher = row_editing_publisher { |rows| seen = rows }
      context = create_context([unit_experiment(2, "exp_unit")], attributes: { "tier" => "gold" }, publisher: publisher)
      context.track("goal")
      context.publish
      expect(seen.first).to equal(context.send(:attributes).first)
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
