# frozen_string_literal: true

require "switchback_support"

# Regressions for the CodeRabbit review of ruby-sdk#48 (head 76ca0d1).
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
  end
end
