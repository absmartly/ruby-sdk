# frozen_string_literal: true

# Fiber.current and Fiber#alive? before Ruby 3.1.
require "fiber"
require "set"
require "timeout"
require "net/protocol"
require "resolv"
require_relative "hashing"
require_relative "type_utils"
require_relative "variant_assigner"
require_relative "audience_matcher"
require_relative "default_audience_deserializer"
require_relative "context_event_logger"
require_relative "json/unit"
require_relative "json/attribute"
require_relative "json/exposure"
require_relative "json/publish_event"
require_relative "json/goal_achievement"
require_relative "absmartly/switchback"

class Context
  # Immutable-by-convention snapshot swapped in with a single assignment so
  # readers see either the complete old or the complete new state.
  State = Struct.new(:data, :index, :index_variables, :custom_fields)
  # A State whose data has a switchback.
  SwitchbackSnapshot = Class.new(State)
  NO_RULES = ""
  SEAL_FLUSH_PASSES = 2
  private_constant :SEAL_FLUSH_PASSES
  class EventsQueuedWhileClosing < StandardError; end
  private_constant :EventsQueuedWhileClosing
  NO_HOLDOUTS = {}.freeze
  private_constant :NO_HOLDOUTS
  # After this many overtaken walks a read returns the default, exposing nothing.
  VARIABLE_WALK_ATTEMPTS = 3
  private_constant :VARIABLE_WALK_ATTEMPTS
  SWITCHBACK = "switchback"
  # Joins a switchback's name and period index in its period slot's key in
  # the switchback state's slots, a cache of its own, so no experiment name can collide
  # with (and evict) a period slot.
  SWITCHBACK_KEY_SEPARATOR = "\u001f"
  SWITCHBACK_RETAINED_PERIODS = 2
  # The Collector's anchor bounds: hour aligned, in [0, 10000-01-01T00:00:00Z).
  SWITCHBACK_ANCHOR_ALIGNMENT_MS = 3_600_000
  SWITCHBACK_MAX_ANCHOR_MS = 253_402_300_800_000
  # One switchback's cache slots, all created under one generation.
  SwitchbackEpoch = Struct.new(:generation, :periods)
  # A context's switchback state, created when the first switchback is
  # installed, so contexts without switchbacks carry none of it: the epochs by
  # experiment name, the last generation handed out, the queued switchback
  # exposures with the slot each was served from, and the period slots by
  # period key (exposures is guarded by @queue_mutex, the rest by
  # @assignment_mutex).
  SwitchbackState = Struct.new(:epochs, :generation, :exposures, :slots)
  # A switchback experiment's linked unit types and cluster attribute paths
  # (nil on the legacy path), their root attribute names, the cache
  # generation and the schedule identity.
  SwitchbackEntry = Struct.new(:source_types, :source_paths, :source_roots, :generation, :grid)
  # Returned by a variable walk that reached a switchback without a clock
  # reading: the walk starts again with one.
  NEEDS_CLOCK = Object.new.freeze

  # No publisher response pending classification (see publish_with_switchbacks).
  NO_RESPONSE = Object.new.freeze
  # The clock guard's interrupt mask, frozen so it is not allocated per read.
  DEFER_INTERRUPTS = { Object => :never }.freeze
  # Characters the Collector's String.trim removes from either end of a name:
  # U+0000 to U+0020.
  EDGE_WHITESPACE = /\A[\x00-\x20]|[\x00-\x20]\z/.freeze
  # Symbol#name (Ruby 3.0+) returns a cached frozen String; to_s allocates.
  SYMBOL_NAME = Symbol.method_defined?(:name)
  # String#eql? as defined by String, for a name a subclass may redefine it on.
  SAME_TEXT = String.instance_method(:eql?)
  private_constant :SWITCHBACK, :SWITCHBACK_KEY_SEPARATOR, :SWITCHBACK_RETAINED_PERIODS,
                   :SWITCHBACK_ANCHOR_ALIGNMENT_MS, :SWITCHBACK_MAX_ANCHOR_MS, :SwitchbackEpoch, :SwitchbackState,
                   :SwitchbackEntry, :SwitchbackSnapshot, :NEEDS_CLOCK, :NO_RESPONSE,
                   :DEFER_INTERRUPTS, :EDGE_WHITESPACE, :SYMBOL_NAME, :SAME_TEXT

  attr_reader :pending_count

  def self.create(clock, config, data_future, data_provider,
                  event_handler, event_logger, variable_parser, audience_matcher,
                  application: nil, environment: nil)
    Context.new(clock, config, data_future, data_provider,
                event_handler, event_logger, variable_parser, audience_matcher,
                application: application, environment: environment)
  end

  def self.create_async(clock, config, data_provider,
                        event_handler, event_logger, variable_parser, audience_matcher,
                        application: nil, environment: nil)
    context = Context.allocate
    context.send(:initialize_async, clock, config, data_provider,
                 event_handler, event_logger, variable_parser, audience_matcher,
                 application: application, environment: environment)
    context
  end

  def initialize(clock, config, data_future, data_provider,
                 event_handler, event_logger, variable_parser, audience_matcher,
                 application: nil, environment: nil)
    init_common(clock, config, data_provider, event_handler, event_logger,
                variable_parser, audience_matcher, application, environment)

    if data_future.success?
      state = build_state(data_future.data_future)
      prepare_switchbacks(state)
      @state = state
      log_event(ContextEventLogger::EVENT_TYPE::READY, data_future.data_future)
    else
      set_data_failed(data_future.exception)
      log_error(data_future.exception)
    end
  end

  def set_data(data_future)
    ready_data = nil
    failure = nil
    # Skip building a payload a refresh has already superseded; ready? is
    # rechecked under the lock before a built snapshot is installed.
    state = data_future.success? && !ready? ? build_state(data_future.data_future) : nil
    @ready_mutex.synchronize do
      # A refresh may already have installed data while the initial fetch was
      # in flight: keep it, so a late success doesn't replace newer data and
      # a late failure is only logged.
      if ready?
        failure = data_future.exception unless data_future.success?
      elsif state
        prepare_switchbacks(state)
        @state = state
      else
        failure = data_future.exception
        set_data_failed(failure)
      end
      ready_data = @state.data unless @failed
      @ready_condvar.broadcast
    end

    # User callbacks run outside the readiness lock so they may call
    # wait_until_ready.
    log_error(failure) unless failure.nil?
    log_event(ContextEventLogger::EVENT_TYPE::READY, ready_data) unless ready_data.nil?
  end

  def wait_until_ready(timeout = nil)
    # Called from a variable parser while this thread builds the data that
    # would make the context ready: waiting here could never finish.
    return self if building?

    @ready_mutex.synchronize do
      unless ready? || failed?
        if timeout
          deadline = Time.now + timeout
          until ready? || failed?
            remaining = deadline - Time.now
            break if remaining <= 0
            @ready_condvar.wait(@ready_mutex, remaining)
          end
        else
          @ready_condvar.wait(@ready_mutex) until ready? || failed?
        end
      end
    end
    self
  end

  def ready?
    !@state.data.nil?
  end

  def failed?
    @failed
  end

  def closed?
    @closed
  end

  def finalized?
    closed?
  end

  def finalizing?
    !@closed && @sealing.positive?
  end

  attr_reader :ready_error

  def get_unit(unit_type)
    @units[unit_type.to_sym]
  end

  def get_units
    @units.dup
  end

  def get_attribute(name)
    result = nil
    @attributes.each do |attr|
      result = attr.value if attr.name == name
    end
    result
  end

  def get_attributes
    user_attributes
  end

  def experiments
    check_ready?(false)
    check_not_closed_by_close?

    @state.data.experiments.map(&:name)
  end

  def set_override(experiment_name, variant)
    check_not_closed_by_close?

    @overrides[experiment_name.to_s.to_sym] = variant
  end

  def set_overrides(overrides)
    check_not_closed_by_close?

    @overrides.merge!(overrides.transform_keys(&:to_sym))
  end

  def override(experiment_name)
    check_not_closed?

    @overrides[experiment_name.to_s.to_sym]
  end

  def set_custom_assignment(experiment_name, variant)
    check_not_closed?

    @cassignments[experiment_name.to_s.to_sym] = variant
  end

  def set_custom_assignments(custom_assignments)
    check_not_closed?

    @cassignments.merge!(custom_assignments.transform_keys(&:to_sym))
  end

  def custom_assignment(experiment_name)
    check_not_closed?

    @cassignments[experiment_name.to_s.to_sym]
  end

  def set_unit(unit_type, uid)
    check_not_closed?

    if Absmartly::TypeUtils.numeric?(uid)
      trimmed = uid
    else
      # Like v1.3.0, any other value (Symbol, session id, UUID object) is
      # stored as its to_s text.
      uid = uid.respond_to?(:to_str) ? uid.to_str : uid.to_s
      trimmed = uid.strip
    end

    previous = @units[unit_type.to_sym]
    # Compared as text, so 123456 and "123456" are the same unit, as in v1.3.0.
    if !previous.nil? && previous.to_s != trimmed.to_s
      raise IllegalStateException.new("Unit '#{unit_type}' already set.")
    end

    if trimmed.is_a?(String) && trimmed.empty?
      raise IllegalStateException.new("Unit '#{unit_type}' UID must not be blank.")
    end

    if previous.nil?
      @units[unit_type.to_sym] = trimmed
      invalidate_assignments_missing_unit(unit_type.to_s)
    end
    trimmed.to_s
  end

  def set_units(units)
    check_not_closed?

    units.each { |key, value| self.set_unit(key, value) }
  end

  def set_attribute(name, value)
    check_not_closed?

    @attributes.push(Attribute.new(name, value, now_millis))
    @attrs_seq += 1
  end

  def set_attributes(attributes)
    check_not_closed?

    attributes.each { |key, value| self.set_attribute(key, value) }
  end

  def treatment(experiment_name)
    check_ready?(true)

    now = nil
    while true # rubocop:disable Style/InfiniteLoop -- no block allocation on the read path
      assignment = assignment(experiment_name, now, true)
      # A switchback is resolved, and exposed, at this call's one clock
      # reading, taken only once the lookup found a switchback: an ordinary
      # experiment keeps 1.4.0's claim-first path, so a clock that reads it is
      # not re-entered.
      if assignment.nil?
        now = switchback_reading
        # Called from this context's own clock while it reads it for a
        # switchback: control, with no exposure, instead of recursing.
        return 0 if now.nil?

        next
      end
      # set_unit may evict it between the lookup and the exposure claim:
      # then it is resolved again, so the variant served is the one exposed.
      return assignment.variant unless claim_and_queue_exposure(assignment, experiment_name, now) == :evicted
    end
  end

  # A held-out experiment publishes no exposure of its own, unless an override
  # or rule chose its variant. The holdouts covering it then expose once each,
  # in id order, from the arms pinned when the assignment was made, so a
  # refresh in between can't publish another holdout epoch (as in JS).
  # A switchback the Collector records nothing for (no linked unit, an
  # ineligible cluster, pre-anchor) exposes nothing.
  def queue_exposure(assignment)
    result = nil
    claim_and_queue_exposure(assignment) { |logged| result = logged }
    result
  end

  def peek_treatment(experiment_name)
    check_ready?(true)

    assignment(experiment_name).variant
  end

  alias peek peek_treatment

  # Maps each variable key to one experiment name, as in v1.3.0: the
  # lowest-id experiment defining it, which is not necessarily the one whose
  # value variable_value returns (see variable_keys_list).
  def variable_keys
    check_ready?(true)

    hsh = {}
    @state.index_variables.each { |key, values| hsh[key] = values.first.data.name }
    hsh
  end

  # Maps each variable key to the names of every experiment that defines it.
  def variable_keys_list
    check_ready?(true)

    hsh = {}
    @state.index_variables.each do |key, values|
      hsh[key] = values.map { |v| v.data.name }
    end
    hsh
  end

  def variable_value(key, default_value)
    check_ready?(true)

    resolve_variable_value(key, default_value, true)
  end

  def custom_field_keys
    check_ready?(true)

    keys = []

    @state.data.experiments.each do |experiment|
      custom_field_values = experiment.custom_field_values
      if custom_field_values != nil
        custom_field_values.each do |custom_field|
          keys.append(custom_field.name)
        end
      end
    end

    keys.sort.uniq
  end

  def custom_field_value(experimentName, key)
    custom_field(experimentName, key)&.value
  end

  def custom_field_value_type(experimentName, key)
    custom_field(experimentName, key)&.type
  end

  def custom_field_type(experimentName, key)
    custom_field_value_type(experimentName, key)
  end

  def peek_variable_value(key, default_value)
    check_ready?(true)

    resolve_variable_value(key, default_value, false)
  end

  def track(goal_name, properties = nil)
    check_not_closed?
    # Hash-like objects such as ActionController::Parameters are accepted
    # through to_unsafe_h or to_h, as v1.3.0 accepted any properties object.
    # to_unsafe_h comes first because Parameters#to_h raises unless permitted.
    if !properties.nil? && !Absmartly::TypeUtils.object?(properties) && !properties.is_a?(Array)
      if properties.respond_to?(:to_unsafe_h)
        properties = properties.to_unsafe_h
      elsif properties.respond_to?(:to_h)
        properties = properties.to_h
      end
    end
    unless properties.nil? || Absmartly::TypeUtils.object?(properties)
      raise ArgumentError, "Goal '#{goal_name}' properties must be of type object."
    end

    achievement = GoalAchievement.new
    achievement.achieved_at = now_millis
    achievement.name = goal_name
    achievement.properties = properties.nil? ? nil : properties.dup

    @queue_mutex.synchronize do
      check_not_closed?

      @pending_count += 1
      @achievements.push(achievement)
    end
    log_event(ContextEventLogger::EVENT_TYPE::GOAL, achievement)
  end

  def publish
    check_not_closed?

    flush
  end

  def refresh
    check_not_closed?
    return nil if @failed

    data_future = @data_provider.context_data
    if data_future.success?
      state = build_state(data_future.data_future)
      # Committed under the readiness lock, so a waiter on a context created
      # asynchronously wakes, and an initial fetch that failed while this
      # refresh was in flight no longer leaves the context failed.
      Thread.handle_interrupt(Object => :never) do
        @ready_mutex.synchronize do
          prepare_switchbacks(state)
          @state = state
          @failed = false
          @data_failed = nil
          @ready_error = nil
          @ready_condvar.broadcast
        end
      end
      log_event(ContextEventLogger::EVENT_TYPE::REFRESH, data_future.data_future)
    else
      log_error(data_future.exception)
    end
  end

  # Publishes pending events, then seals the context and logs "close", as in
  # v1.3.0: a publish the collector rejects is logged as an error and the
  # context is still sealed. A publisher that raises propagates the error and
  # leaves the context open with the events queued.
  def close
    seal(ContextEventLogger::EVENT_TYPE::CLOSE)
  end

  # Like close, but as the JavaScript SDK does: if the final publish fails, the
  # failure is raised and the context stays open with the events queued, so
  # finalize can be retried. Logs "finalize" once sealed, and set_override,
  # set_overrides and experiments keep working afterwards.
  def finalize
    seal(ContextEventLogger::EVENT_TYPE::FINALIZE)
  end

  def data
    check_ready?(true)

    @state.data
  end

  def inspect
    "#<Context ready=#{ready?} closed=#{closed?}>"
  end

  private
    # SDK reads check the cache under the assignment lock; a direct
    # queue_exposure call has nothing to check and may already hold it (from a
    # custom matcher), so it skips it.
    def with_assignment_lock_if(locked, &block)
      locked ? @assignment_mutex.synchronize(&block) : yield
    end

    # Claims and queues assignment's exposure. With experiment_name, the claim
    # is taken only while the assignment is still the cached one for that
    # experiment (checked under the assignment lock, which set_unit also
    # takes to evict), and a no-unit split assignment whose unit has since
    # been set counts as stale; then nothing is queued and :evicted is
    # returned so the caller resolves it again. Returns nil otherwise, never
    # the logger's result (that is passed to the block). now is the reading
    # that chose a switchback's period; its exposure is stamped with it.
    def claim_and_queue_exposure(assignment, experiment_name = nil, now = nil)
      return if assignment.exposed

      claimed = false
      begin
        loop do
          status = nil
          # Waiting for the assignment lock stays interruptible; only the claim
          # bookkeeping under it is masked.
          with_assignment_lock_if(experiment_name) do
            Thread.handle_interrupt(Object => :never) do
              @queue_mutex.synchronize do
                check_not_closed?
                owner = @exposing[assignment]
                status =
                  if owner
                    # Another thread's exposure is in flight; this thread's own
                    # (a reentrant read from its clock) uses the outer one.
                    owner.equal?(Thread.current) ? :reentered : :waiting
                  elsif assignment.exposed
                    :exposed
                  # On the SDK's read paths (experiment_name given), a no-unit
                  # split assignment whose unit has since been set is stale too
                  # (a failed exposure left it cached): resolved again. A
                  # direct queue_exposure call queues what it is given.
                  elsif experiment_name.nil? ||
                        (cached_slot(assignment, experiment_name).equal?(assignment) &&
                         !unit_now_set?(assignment))
                    @exposing[assignment] = Thread.current
                    claimed = true
                    :claimed
                  else
                    :evicted
                  end
              end
            end
          end
          return :evicted if status == :evicted
          break unless status == :waiting

          @queue_mutex.synchronize do
            owner = @exposing[assignment]
            @exposure_condvar.wait(@queue_mutex) if owner && !owner.equal?(Thread.current)
          end
        end
        return unless claimed

        # Only this assignment is claimed, without holding a lock over the
        # supplied clock; distinct nested or concurrent exposures can proceed.
        # An SDK read exposes a switchback at the reading that chose its
        # period; a direct queue_exposure call (no reading) at its own.
        exposed_at = assignment.switchback && !now.nil? ? now : now_millis
        exposure = nil
        holdout_exposures = nil
        @queue_mutex.synchronize do
          # Checked under the queue lock so an exposure cannot slip in after close
          # sealed the queue and be stranded.
          check_not_closed?

          # The exposed markers, the exposures, a switchback's attribution and
          # the claim's release are committed in one step, so a cancellation
          # (Timeout, Thread#raise) can't leave an assignment marked exposed
          # with nothing queued, or an exposure to be credited to a later
          # cluster. Releasing the claim here spares a second masked step.
          Thread.handle_interrupt(DEFER_INTERRUPTS) do
            unless assignment.exposed
              assignment.exposed = true

              # A held-out experiment publishes no exposure of its own, unless
              # an override or rule chose its variant. The holdouts covering
              # it then expose once each, in id order, from the arms pinned
              # when the assignment was made (as in JS). A switchback the
              # Collector records nothing for exposes nothing.
              if assignment.switchback
                unless assignment.switchback_silent
                  exposure = enqueue_exposure(assignment.name, assignment, exposed_at)
                  (@switchbacks.exposures ||= {}.compare_by_identity)[exposure] = assignment
                end
              elsif !assignment.suppressed || assignment.overridden || assignment.rule_override
                exposure = enqueue_exposure(assignment.name, assignment, exposed_at)
              end
              assignment.holdout_assignments&.each_with_index do |holdout_assignment, i|
                next if holdout_assignment.nil? || holdout_assignment.exposed

                holdout_assignment.exposed = true
                (holdout_exposures ||= []) << enqueue_exposure(assignment.holdouts[i].name, holdout_assignment, exposed_at)
              end
            end
            @exposing.delete(assignment)
            @exposure_condvar.broadcast
            claimed = false
          end
        end
      ensure
        # Otherwise (the clock or check_not_closed? raised) only the claim is
        # released here (no assignment lock, so an unwinding timeout is not
        # held up). A no-unit assignment left unexposed after its unit was set
        # is rebuilt by the next read (see cached_or_new_assignment).
        if claimed
          Thread.handle_interrupt(Object => :never) do
            @queue_mutex.synchronize do
              @exposing.delete(assignment)
              @exposure_condvar.broadcast
            end
          end
        end
      end
      # User callbacks run outside the lock so they can call publish/track.
      logged = log_event(ContextEventLogger::EVENT_TYPE::EXPOSURE, exposure) unless exposure.nil?
      holdout_exposures&.each { |e| log_event(ContextEventLogger::EVENT_TYPE::EXPOSURE, e) }
      yield logged if block_given? && !exposure.nil?
      nil
    end

    def seal(event_type)
      return nil if @closed

      # Called from a logger callback while a publish is in flight: defer so the
      # events queued by the callback are still sent before finalizing. A seal
      # that is already running does not claim it, so the request survives if
      # that seal fails or gives up.
      if @publish_mutex.owned?
        @deferred_mutex.synchronize do
          @close_pending = event_type
          @close_requests += 1
        end
        return nil
      end

      close = event_type == ContextEventLogger::EVENT_TYPE::CLOSE
      registered = false
      begin
        Thread.handle_interrupt(Object => :never) do
          @queue_mutex.synchronize { @sealing += 1 }
          registered = true
        end
        # One extra pass sends events a logger callback queued during the
        # first publish; after that raise with the remaining events queued,
        # so a callback can't keep close publishing forever or lose events.
        SEAL_FLUSH_PASSES.times do |pass|
          # close drops a batch the collector rejected, as in v1.3.0, but only
          # that batch; anything queued meanwhile is still sent or kept.
          _result, failed, failure = flush(sealing: true, drop_rejected: close)
          last_pass = pass == SEAL_FLUSH_PASSES - 1
          raise_publish_failure(failure) if !close && failed

          sealed = @queue_mutex.synchronize do
            next :done if @closed

            unless @exposures.empty? && @achievements.empty?
              raise EventsQueuedWhileClosing.new("Events queued while closing; retry close or finalize") if last_pass

              next :retry
            end

            Thread.handle_interrupt(Object => :never) do
              @sealed_by = event_type
              @closed = true
            end
            :sealed
          end
          return nil if sealed == :done
          next if sealed == :retry

          logged = log_event(event_type, nil)
          return close ? logged : nil
        end
        nil
      ensure
        if registered
          Thread.handle_interrupt(Object => :never) do
            @queue_mutex.synchronize { @sealing -= 1 }
          end
        end
      end
    end

    # sealing: this flush is a seal's own pass, so it neither starts another
    # seal nor claims a deferred one. Any other publish (on any thread) may.
    # A seal receives the raw response, its verdict and the captured failure.
    def flush(sealing: false, drop_rejected: false)
      dropped, failure = @failed ? @ready_mutex.synchronize { drop_if_failed(sealing) } : [false, nil]
      return failure if dropped

      # Serialize publishes so a queued event is part of at most one in-flight
      # request; on failure the events stay queued for the next attempt.
      # A logger callback that calls publish from inside a publish must not
      # deadlock or re-send the in-flight snapshot; the outer call owns it.
      return nil if @publish_mutex.owned?

      claimed = nil
      begin
        result = @publish_mutex.synchronize do
          exposures = achievements = nil
          sent = nil
          switchback_exposures = nil
          event_count = 0
          # Failure installation and recovery both take this lock. Keep the
          # decision and snapshot together, but never hold it across publishing.
          dropped, failure = @ready_mutex.synchronize do
            failed_result = drop_if_failed(sealing)
            unless failed_result.first
              @queue_mutex.synchronize do
                exposures = @exposures.dup
                achievements = @achievements.dup
                event_count = exposures.size + achievements.size
                # Which arrays were sent and how much of each: the queues only
                # grow by appending or are replaced whole, so a handler that
                # mutates its payload can't change what is removed.
                sent = [@exposures, exposures.size, @achievements, achievements.size]
                switchback_exposures = @switchbacks&.exposures&.dup
              end
            end
            failed_result
          end
          next failure if dropped

          if event_count.zero?
            # Assigned under the mask, so an interrupt can't land between
            # clearing the request and recording that this publish holds it.
            Thread.handle_interrupt(Object => :never) { claimed = take_close_pending } unless sealing
            next nil
          end

          event = nil
          if switchback_exposures.nil?
            # With switchbacks served, the request gets its own attribute rows,
            # so a publisher editing them can't change a later period's
            # cluster; without, the rows are passed as in 1.4.0.
            attributes = @switchbacks.nil? ? @attributes : publish_attributes(@attributes, EMPTY_ROOTS, switchback_source_roots)
            event = publish_event(now_millis, @units, attributes, exposures, achievements)
            # Like the JavaScript SDK, the publish event is logged once the batch is
            # delivered; a failed delivery logs an error event instead.
            begin
              response = @event_handler.publish(self, event)
            rescue StandardError => e
              log_error(e)
              raise
            end
          else
            response, failure = publish_with_switchbacks(exposures, achievements, switchback_exposures, sent,
                                                         drop_rejected)
          end

          if switchback_exposures && failure
            # Rejected, already classified (once) by the helper; its events stay
            # queued. A caller's deadline in the logger reaches the caller.
            notify_delivery(ContextEventLogger::EVENT_TYPE::ERROR, failure)
            sealing ? [response, true, failure] : response
          elsif switchback_exposures.nil? && (failed = publish_failed?(response))
            failure = publish_failure(response, failed)
            log_error(failure)
            remove_published(sent) if drop_rejected
            sealing ? [response, true, failure] : response
          else
            # Delivered. The helper already logged and dequeued each of its
            # requests (an empty batch, nothing but dropped exposures, too).
            unless event.nil?
              log_event(ContextEventLogger::EVENT_TYPE::PUBLISH, event)
              remove_published(sent)
            end
            # Claim a deferred close while still holding the lock, so only this
            # successful publish can carry it out; a request made by another
            # thread after a rejected publish waits for its own success.
            # Assigned under the mask, so an interrupt can't land between
            # clearing the request and recording that this publish holds it.
            Thread.handle_interrupt(Object => :never) { claimed = take_close_pending } unless sealing
            sealing ? [response, false] : response
          end
        end

        if claimed
          claimed = nil if run_deferred_seal(claimed)
        end
        result
      ensure
        # A deferred seal claimed by this publish that did not finish stays
        # pending for the next successful publish: one not started (an
        # interrupt landed after the claim), one that left events queued, or
        # one whose own publish was rejected, raised or was interrupted (a
        # Timeout or Thread#kill). Any error still propagates.
        restore_close_pending(claimed) if claimed
      end
    end

    # A failed context drops its queued events. Called under the readiness
    # lock, which a recovering refresh also holds while it clears @failed, so
    # goals tracked after recovery are never dropped by a publish that saw the
    # context failed. publish gets the load error, as in v1.3.0; a seal's own
    # pass gets nil, since dropping them is not a publish failure.
    def drop_if_failed(sealing)
      return [false, nil] unless @failed

      @queue_mutex.synchronize do
        @exposures = []
        @achievements = []
        @switchbacks.exposures = nil unless @switchbacks.nil?
        @pending_count = 0
      end
      [true, sealing ? nil : @data_failed]
    end

    # Removes the sent prefix of each queue, unless a failed-context publish
    # replaced that queue while the request was in flight (then the batch is
    # already gone and the new queue holds only newer events).
    def remove_published((exposures, exposure_count, achievements, achievement_count))
      @queue_mutex.synchronize do
        @exposures.shift(exposure_count) if @exposures.equal?(exposures)
        @achievements.shift(achievement_count) if @achievements.equal?(achievements)
        @pending_count = @exposures.size + @achievements.size
      end
    end

    # Removes one delivered (or, for close, dropped) request's queued events;
    # the rest stay queued for the next attempt.
    def remove_delivered((exposures, _, achievements, _), members)
      sent = Set.new.compare_by_identity.merge(members)
      @queue_mutex.synchronize do
        if @exposures.equal?(exposures)
          @exposures.reject! { |e| sent.include?(e) }
          forget_switchback_exposures(members)
        end
        @achievements.reject! { |g| sent.include?(g) } if @achievements.equal?(achievements)
        @pending_count = @exposures.size + @achievements.size
      end
    end

    # Drops the served state of switchback exposures just dequeued, so an
    # ordinary publish returns to the single-request path once none are
    # queued. An exposure is attributed in the step that queues it, and a
    # replaced queue clears every attribution (drop_if_failed), so the
    # dequeued members are the only entries to drop (and remove_published,
    # used only when none was attributed at the snapshot, has none). Caller
    # holds @queue_mutex.
    def forget_switchback_exposures(dequeued)
      switchback_exposures = @switchbacks&.exposures
      return if switchback_exposures.nil?

      dequeued.each { |e| switchback_exposures.delete(e) }
      @switchbacks.exposures = nil if switchback_exposures.empty?
    end

    # A publish body: hashed units, the attributes and the events. Its
    # publishedAt is never before one of its events, which the Collector would
    # reject with the whole batch, if the wall clock stepped back.
    def publish_event(published_at, units, attributes, exposures, achievements)
      event = PublishEvent.new
      event.hashed = true
      latest = published_at
      i = 0
      while i < exposures.length
        latest = exposures[i].exposed_at if exposures[i].exposed_at > latest
        i += 1
      end
      i = 0
      while i < achievements.length
        latest = achievements[i].achieved_at if achievements[i].achieved_at > latest
        i += 1
      end
      event.published_at = latest
      event.units = units.map do |key, value|
        Unit.new(key.to_s, unit_hash(key.to_sym, value))
      end
      event.exposures = exposures unless exposures.empty?
      event.attributes = attributes unless attributes.empty?
      event.goals = achievements unless achievements.empty?
      event
    end

    # Publishes a batch holding switchback exposures. The Collector resolves a
    # switchback's serving unit and cluster again from the batch's units and
    # attributes at exposedAt; an exposure the batch would credit to another
    # unit or cluster (a later set_unit, an attribute set in its millisecond, a
    # clock rewind) is sent in a request of its own, with the units and
    # attributes its period read. Requests go in order and stop at the first
    # failure (close, with drop_rejected, drops the rejected request's events
    # and sends the rest). Each request is logged, and its events removed by
    # identity, as it is handled. Returns [response, failure]: the failure is
    # nil unless a rejected request stopped the call. An exposure whose served
    # cluster can't be rebuilt is dropped and logged, never sent with another
    # cluster.
    def publish_with_switchbacks(exposures, achievements, switchback_exposures, sent, drop_rejected = false)
      published_at = now_millis
      response = nil
      # The batch body is the snapshot the exposures are checked against, so a
      # set_unit or set_attribute racing this publish can't change it; the
      # cluster-source values are copied, so the request carries the values
      # that were checked even if the caller changes them in place.
      units = @units.dup
      checked = exposures.flat_map do |exposure|
        switchback_exposures[exposure]&.switchback_entry&.switchback&.source_roots&.to_a || []
      end.to_set
      installed = switchback_source_roots
      attributes = publish_attributes(@attributes, checked, installed)
      separate = separate_switchback_exposures(exposures, switchback_exposures, units, attributes, installed)
      batch_exposures = separate.nil? ? exposures : exposures.reject { |exposure| separate.key?(exposure) }
      # [request, its queued events], the events captured before the publisher
      # sees (and may change) the request.
      requests = []
      unless batch_exposures.empty? && achievements.empty?
        requests << [publish_event(published_at, units, attributes, batch_exposures, achievements),
                     batch_exposures + achievements]
      end
      unattributable = nil
      separate&.each do |exposure, payload|
        if payload.nil?
          (unattributable ||= []) << exposure
          next
        end

        served_units, served = payload
        # served_payload built fresh rows with copied values, so a publisher
        # changing them can't change the slot's cluster or a retry.
        requests << [publish_event(published_at, served_units, served, [exposure], []), [exposure]]
      end
      # Each dropped exposure is dequeued by identity (masked) just before its
      # own drop is logged: an interrupt in that callback can't leave it
      # queued to be logged again, and the drops not yet logged stay queued
      # for the next publish to report.
      unattributable&.each do |exposure|
        Thread.handle_interrupt(Object => :never) { remove_delivered(sent, [exposure]) }
        notify_delivery(ContextEventLogger::EVENT_TYPE::ERROR,
                        StandardError.new("Switchback exposure #{exposure.name} dropped: its served cluster can't be published"))
      end
      # Nothing else to send; the dropped exposures are already dequeued.
      return [nil, nil] if requests.empty?

      requests.each do |event, queued|
        response = NO_RESPONSE
        failed = NO_RESPONSE
        # Set by publish_failed? in the expression that calls the response's
        # own success? or exception, so it is true only once one of them ran.
        inspection = [false]
        recorded = false
        begin
          begin
            response = @event_handler.publish(self, event)
          rescue StandardError => e
            notify_delivery(ContextEventLogger::EVENT_TYPE::ERROR, e)
            raise
          end
          # Predicates run under the caller's mask. Once one has started, a
          # raise leaves this request unclassified, not checked a second time.
          # The verdict is recorded in the statement that classifies, so a
          # cancellation right after it still has it for the ensure to apply.
          failed = publish_failed?(response, inspection)
          failure = publish_failure(response, failed) if failed
          Thread.handle_interrupt(DEFER_INTERRUPTS) do
            remove_delivered(sent, queued) if !failed || drop_rejected
            recorded = true
          end
        ensure
          # A response received before cancellation still gets inspected, but
          # never under the queue mask. A known verdict is applied even when
          # cancellation lands between inspection and the queue transition.
          failed = publish_failed?(response, inspection) unless response.equal?(NO_RESPONSE) || inspection[0]
          unless recorded || failed.equal?(NO_RESPONSE)
            Thread.handle_interrupt(DEFER_INTERRUPTS) do
              remove_delivered(sent, queued) if !failed || drop_rejected
            end
          end
        end
        return [response, failure] if failed && !drop_rejected

        # A caller's Timeout that interrupts the delivery notification (or a
        # non-StandardError such as Interrupt) reaches the caller before any
        # later request is sent; a logger that fails is still ignored, as on
        # the ordinary path.
        if failed
          notify_delivery(ContextEventLogger::EVENT_TYPE::ERROR, failure)
        else
          notify_delivery(ContextEventLogger::EVENT_TYPE::PUBLISH, event)
        end
      end
      [response, nil]
    end

    # A switchback publish's notification (a delivered or rejected request, a
    # dropped exposure): data is the event, or the error, formatted only when a
    # logger takes it. A caller's deadline (Timeout::Error or a subclass) that
    # interrupts the logger propagates, so no later request is sent. The
    # logger's own failures are ignored, as log_event does, including a sink's
    # network timeouts, which are indistinguishable from a caller's deadline
    # raised with those classes.
    def notify_delivery(event, data)
      return if @event_logger.nil?

      data = data.message if event == ContextEventLogger::EVENT_TYPE::ERROR
      @event_logger.handle_event(event, data)
    rescue Net::ReadTimeout, Net::OpenTimeout, Net::WriteTimeout, Resolv::ResolvTimeout
      nil
    rescue Timeout::Error
      raise
    rescue StandardError
      nil
    end

    # Roots of every installed switchback source, including ones not yet exposed.
    EMPTY_ROOTS = Set.new.freeze
    private_constant :EMPTY_ROOTS

    def switchback_source_roots
      roots = Set.new
      @state.index.each_value do |entry|
        roots.merge(entry.switchback.source_roots) if entry.switchback&.source_roots
      end
      roots
    end

    # Publisher-owned snapshots do not share attribute rows or copyable values
    # with the context. Copy before checking attribution, not after dispatch.
    # Materialize custom JSON at the same nesting depth the request serializer
    # uses, before checking attribution and before any publisher callback.
    # checked: roots an exposure in this request is checked against, rendered
    # as the request carries them. isolated: every installed switchback's
    # roots, copied with their own keys so a publisher's edit can't change a
    # later read. Any other attribute keeps its keys and custom JSON objects.
    def publish_attributes(attributes, checked = nil, isolated = checked)
      attributes.map do |attribute|
        name = copy_attribute_name(attribute.name)
        name = materialize_wire_field(name, :name, name) if isolated && name.is_a?(String) && custom_wire_value?(name)
        root = cluster_name(name)
        value = if checked&.include?(root)
          snapshot_value(attribute.value)
        elsif isolated&.include?(root)
          copy_attribute_value(attribute.value)
        else
          copy_attribute_value(attribute.value, keys: false)
        end
        Attribute.new(name, value, attribute.set_at)
      end
    end

    # A cluster source's value as the request will carry it: custom JSON is
    # rendered from the caller's own object, before any copy, so its
    # serializer sees what it would see when published; any other value is
    # copied.
    def snapshot_value(value)
      return copy_attribute_value(value) unless custom_wire_value?(value)

      materialize_wire_field(value, :value, COPY_FAILED).then do |rendered|
        rendered.equal?(COPY_FAILED) ? copy_attribute_value(value) : rendered
      end
    end

    # Searched to the depth the copy goes; deeper parts are published as the
    # caller's own objects either way.
    def custom_wire_value?(value, seen = {}.compare_by_identity, depth = 0)
      return false if seen.key?(value) || depth > Absmartly::Switchback::AttributePath::MAX_DEPTH

      seen[value] = true
      case value
      when String then own_method_owner(value, :to_json) != STRING_TO_JSON_OWNER
      when Array
        own_method_owner(value, :to_json) != ARRAY_TO_JSON_OWNER ||
          ARRAY_ANY.bind_call(value) { |item| custom_wire_value?(item, seen, depth + 1) }
      when Hash
        own_method_owner(value, :to_json) != HASH_TO_JSON_OWNER ||
          HASH_ANY.bind_call(value) do |key, item|
            custom_wire_value?(key, seen, depth + 1) || custom_wire_value?(item, seen, depth + 1)
          end
      when NilClass, TrueClass, FalseClass, Numeric, Symbol then false
      else true
      end
    end

    STRING_TO_JSON_OWNER = String.instance_method(:to_json).owner
    ARRAY_TO_JSON_OWNER = Array.instance_method(:to_json).owner
    HASH_TO_JSON_OWNER = Hash.instance_method(:to_json).owner
    ARRAY_ANY = Array.instance_method(:any?)
    HASH_ANY = Hash.instance_method(:any?)
    private_constant :STRING_TO_JSON_OWNER, :ARRAY_TO_JSON_OWNER, :HASH_TO_JSON_OWNER, :ARRAY_ANY, :HASH_ANY

    def materialize_wire_field(value, field, fallback)
      Absmartly::Switchback.attribute_json(value, field)
    rescue Timeout::Error
      raise
    rescue StandardError
      fallback
    end

    # Preserve history for fallback publishes without deep-copying values that
    # a lookup at or after since cannot select for this period.
    def attributes_copying(roots, since)
      kept = (@superseded_attributes ||= {}.compare_by_identity)
      superseded = false
      latest = nil
      copies = @attributes.map do |attribute|
        # Reused only while it keeps its name, the write that superseded it
        # keeps the cluster name it is published under (a String subclass's
        # JSON may change it without changing its text), and for a lookup no
        # earlier than that write, so a clock rewound before it (or a rename
        # in place) gets a copy again.
        reused, superseder, superseder_root = kept[attribute]
        if !reused.nil? && since >= superseder.set_at && same_name?(reused.name, attribute.name) &&
           superseder_root == cluster_name(superseder.name) &&
           (attribute.name.instance_of?(String) || attribute.name.is_a?(Symbol) ||
            superseder_root == cluster_name(attribute.name))
          next reused
        end

        name = copy_attribute_name(attribute.name)
        # Classified by the copied name, the one that is published.
        root = cluster_name(name)
        if roots.include?(root)
          unless attribute.set_at > since
            previous = (latest ||= {})[root]
            superseded ||= !previous.nil?
            latest[root] = attribute if previous.nil? || attribute.set_at >= previous.set_at
          end
          Attribute.new(name, snapshot_value(attribute.value), attribute.set_at)
        elsif name.equal?(attribute.name)
          attribute
        else
          Attribute.new(name, attribute.value, attribute.set_at)
        end
      end
      return copies unless superseded

      # A value copied above that no lookup at or after since can select (a
      # later write at or before since supersedes it) is kept as set instead,
      # under its copied name, and reused by later calls.
      @attributes.each_with_index do |attribute, i|
        next if attribute.set_at > since

        copy = copies[i]
        next if copy.equal?(attribute) || kept[attribute]&.first.equal?(copy)

        root = cluster_name(copy.name)
        selected = latest[root]
        next if selected.nil? || selected.equal?(attribute)

        # root is selected's cluster name; frozen, so the record keeps it.
        cached = Attribute.new(copy.name, attribute.value, attribute.set_at)
        kept[attribute] = [cached, selected, root.frozen? ? root : root.dup.freeze].freeze
        copies[i] = cached
      end
      copies
    end

    # A mutable String name is copied (frozen), so a caller renaming the
    # object it set can't change a checked snapshot; Symbols and frozen names
    # are kept as they are.
    def copy_attribute_name(name)
      name.is_a?(String) && !name.frozen? ? name.dup.freeze : name
    end

    # Whether a name copied by copy_attribute_name still has the text of the
    # name it was copied from (renamed in place since, it does not).
    def same_name?(copy, name)
      return copy.equal?(name) unless name.is_a?(String)

      copy.equal?(name) || (copy.is_a?(String) && SAME_TEXT.bind_call(copy, name))
    end

    # The failure a rejected response reports. A status accessor that raises
    # (or is cancelled) fails the publish as in 1.4.0; on the switchback path
    # the verdict is already recorded, so the ensure still applies it.
    def publish_failure(response, verdict)
      return response if response.is_a?(Exception)
      return verdict.first if verdict.is_a?(Array)

      status = response.respond_to?(:status) ? response.status : "unknown"
      StandardError.new("Publish failed (status=#{status})")
    end

    # exposure => [units, attributes] for each switchback exposure that the
    # batch body would credit to another unit or cluster, or nil.
    def separate_switchback_exposures(exposures, switchback_exposures, units, attributes, installed)
      batch_units = units.transform_keys(&:to_s)
      separate = nil
      # No assignment lock: this reads only what a slot fixed before it was
      # cached (its serving, entry, units and attributes) and the batch's own
      # snapshot. Taking it under the publish lock would invert the order a
      # read takes them in, so a custom audience matcher that publishes from
      # inside a read (as in 1.4.0) could deadlock with another publish.
      exposures.each do |exposure|
        assignment = switchback_exposures[exposure]
        next if assignment.nil? || assignment.serving.status != Absmartly::Switchback::Serving::ELIGIBLE
        next if served_at?(assignment, exposure.exposed_at, batch_units, attributes)

        # nil when the served cluster can't be rebuilt either (a value the
        # SDK could not copy and the caller changed afterwards): the exposure
        # is then never sent, rather than sent with a cluster known to be wrong.
        (separate ||= {}.compare_by_identity)[exposure] = served_payload(assignment, exposure.exposed_at, installed)
      end
      separate
    end

    # The units and the attributes set by the slot's read, as fresh rows with
    # their values copied before they are checked, so a value the read kept
    # uncopied (one a later write superseded, which a rewound exposure can
    # still select) is sent as checked. Should a clock rewind leave the
    # attributes the read selected after exposedAt, those are sent stamped at
    # exposedAt instead.
    def served_payload(assignment, exposed_at, installed)
      units = assignment.serving_units
      read = publish_attributes(assignment.serving_attributes, assignment.switchback_entry.switchback.source_roots,
                                installed)
      return [units, read] if served_at?(assignment, exposed_at, units, read)

      selected = assignment.switchback_entry.switchback.source_paths.filter_map do |path|
        latest_attribute(path.root_key, assignment.serving_read_at, read)
      end.to_set
      # Attributes that are not cluster sources are kept as they are. Of the
      # cluster-source attributes only those the read selected stay, stamped no
      # later than exposedAt, so a later value of the same name can't win.
      roots = assignment.switchback_entry.switchback.source_roots
      clamped = read.select do |a|
        a.set_at = exposed_at if selected.include?(a) && a.set_at > exposed_at
        selected.include?(a) || !roots.include?(cluster_name(a.name))
      end
      served_at?(assignment, exposed_at, units, clamped) ? [units, clamped] : nil
    end

    # Whether the Collector, resolving the cluster from these units and
    # attributes at the exposure's instant, finds the one the slot served.
    def served_at?(assignment, at, units, attributes)
      view = resolve_switchback_serving(assignment.switchback_entry, at, units, attributes)
      slot = assignment.serving
      view.status == slot.status && view.unit_type == slot.unit_type && view.cluster_key == slot.cluster_key
    end

    def take_close_pending
      @deferred_mutex.synchronize do
        next nil unless @close_pending

        claimed = [@close_pending, @close_requests]
        @close_pending = false
        claimed
      end
    end

    # True once the seal finished; false when events were still queued.
    def run_deferred_seal(claimed)
      seal(claimed.first)
      true
    rescue EventsQueuedWhileClosing
      false
    end

    # Unless the context sealed or a newer request was made meanwhile (even
    # one another publish has already claimed).
    def restore_close_pending((event_type, request))
      Thread.handle_interrupt(Object => :never) do
        @deferred_mutex.synchronize do
          @close_pending = event_type unless @closed || @close_requests != request
        end
      end
    end

    # Keep an exception separately from the boolean rejection, including when it is true.
    # With inspection, its first element is set in the same expression that
    # calls the response's own exception or success?, so an interrupt can't
    # land between marking the inspection started and starting it.
    def publish_failed?(result, inspection = nil)
      return true if result.is_a?(Exception)

      # Marked in the expression that first calls the response's own code (its
      # respond_to? may run respond_to_missing?), so a raise or cancellation
      # there leaves it unclassified, its events queued. Each capability is
      # queried once, so a response can't answer differently the second time.
      exception = result.exception if (inspection.nil? || (inspection[0] = true)) && result.respond_to?(:exception)
      return [exception] if exception

      result.respond_to?(:success?) && !result.success?
    end

    def raise_publish_failure(failure)
      if failure.is_a?(StandardError)
        raise failure
      elsif failure.is_a?(Exception)
        raise StandardError.new(failure.message), cause: failure
      else
        raise StandardError.new("Publish failed (status=unknown)")
      end
    end

    # Called under the queue lock; exposed_at is read before taking it, since a
    # supplied clock may call back into the context.
    def enqueue_exposure(name, assignment, exposed_at)
      exposure = Exposure.new
      exposure.id = assignment.id || 0
      # A switchback slot already holds its own frozen name (see
      # switchback_assignment); an ordinary exposure keeps the caller's, as
      # in 1.4.0.
      exposure.name = name
      exposure.unit = assignment.unit_type
      exposure.variant = assignment.variant
      exposure.exposed_at = exposed_at
      exposure.assigned = assignment.assigned
      exposure.eligible = assignment.eligible
      exposure.overridden = assignment.overridden
      exposure.full_on = assignment.full_on
      exposure.custom = assignment.custom
      exposure.audience_mismatch = assignment.audience_mismatch
      exposure.rule_override = assignment.rule_override

      @pending_count += 1
      @exposures.push(exposure)
      exposure
    end

    # Epoch milliseconds, as the Collector reads every timestamp. A clock that
    # responds to call is read on every call; a Time (or its ISO 8601 text) is
    # a fixed instant, and an Integer is taken as milliseconds already.
    def now_millis
      clock = @clock
      if clock.respond_to?(:call)
        clock.call
      elsif clock.is_a?(Time)
        # Cached: the cached read path must not allocate.
        @fixed_millis ||= (clock.to_r * 1000).floor
      else
        clock.to_i
      end
    end

    def check_not_closed?
      if @closed
        raise IllegalStateException.new("ABSmartly Context is closed")
      end
    end

    # After finalize these still work, as in the JavaScript SDK.
    def check_not_closed_by_close?
      check_not_closed? if @sealed_by == ContextEventLogger::EVENT_TYPE::CLOSE
    end

    def check_ready?(expect_not_closed)
      if !ready?
        raise IllegalStateException.new("ABSmartly Context is not yet ready")
      elsif expect_not_closed
        check_not_closed?
      end
    end

    def custom_field(experiment_name, key)
      check_ready?(true)
      @state.custom_fields.dig(experiment_name, key)
    end

    def experiment_matches(experiment, assignment)
      experiment.id == assignment.id &&
        experiment.unit_type == assignment.unit_type &&
        experiment.iteration == assignment.iteration &&
        experiment.full_on_variant == assignment.full_on_variant &&
        experiment.traffic_split == assignment.traffic_split
    end

    # System values go in first, then user-set attributes overlay them, so a
    # user attribute always wins over the system value for the same name, even
    # when set after the context was created (the @attrs_seq bump re-evaluates
    # the cached assignment). Empty system values were skipped at init, so a
    # missing config leaves the key out rather than matching on "".
    # The latest value per name, keyed as the caller set it. Private so an
    # override of the public get_attributes doesn't change matcher inputs.
    def user_attributes
      result = {}
      @attributes.each { |attr| result[attr.name] = attr.value }
      result
    end

    def attributes_map
      # User attributes keep the caller's key, as v1.3.0 passed them to custom
      # matchers. A system entry is added only when no user attribute has that
      # name as a String or Symbol, the forms audience conditions can read.
      user = user_attributes
      attrs = {}
      @system_attributes.each do |name, value|
        attrs[name] = value unless user.key?(name) || user.key?(name.to_sym)
      end
      attrs.merge!(user)
    end

    # The built-in evaluator reads a name as a String or a Symbol, so it gets
    # one entry per name: the latest value set under either spelling.
    def evaluator_attributes
      attrs = {}
      @system_attributes.each { |name, value| attrs[name] = value }
      @attributes.each { |attr| attrs[attr.name.to_s] = attr.value }
      attrs
    end

    # Custom matchers get the caller's keys (as in v1.3.0); the built-in one
    # gets the latest value per name.
    def matcher_attributes(matcher)
      matcher.instance_of?(AudienceMatcher) ? evaluator_attributes : attributes_map
    end

    # A built-in audience matcher is also the rule matcher, and the evaluator
    # never changes its input, so the map built for the rules is reused.
    def audience_attributes(rule_attrs)
      return rule_attrs if !rule_attrs.nil? && @audience_matcher.instance_of?(AudienceMatcher)

      matcher_attributes(@audience_matcher)
    end

    # A split rule or a holdout resolved while its unit was missing gave the
    # no-unit result; once the unit is set, unexposed ones are rebuilt. Exposed ones
    # stay, so the user never switches variant or gets a second exposure.
    # One being exposed right now (its clock is running) is kept: it is
    # about to be queued with its variant, so evicting it would serve one
    # variant and expose two. If that exposure fails, the next read or claim
    # finds it stale and resolves it again.
    def invalidate_assignments_missing_unit(unit_type)
      @assignment_mutex.synchronize do
        exposing = @queue_mutex.synchronize { @exposing.dup }
        @assignment_cache.delete_if { |_name, assignment| stale_for_unit?(assignment, unit_type, exposing) }
        @switchbacks&.slots&.delete_if { |_key, assignment| stale_for_unit?(assignment, unit_type, exposing) }
      end
    end

    def stale_for_unit?(assignment, unit_type, exposing)
      # A switchback resolved before any linked unit was set is resolved
      # again; unless overridden it published nothing, so even an exposed one.
      if assignment.switchback && assignment.serving.status == Absmartly::Switchback::Serving::ABSENT
        return !assignment.overridden || !assignment.exposed
      end

      assignment.unit_type.to_s == unit_type && !assignment.exposed && missing_unit?(assignment) &&
        !exposing.key?(assignment)
    end

    def cached_slot(assignment, experiment_name)
      key = assignment.switchback_key
      return @assignment_cache[experiment_name.to_s] if key.nil?

      key == experiment_name.to_s ? @assignment_cache[key] : @switchbacks.slots[key]
    end

    # A no-unit split assignment whose unit has since been set, that is not
    # exposed and not being exposed: set_unit skipped evicting it because its
    # exposure was in progress, and that exposure did not complete.
    def stale_missing_unit?(assignment)
      return false unless unit_now_set?(assignment)

      !exposed_or_exposing?(assignment)
    end

    # Read together under the queue lock: an exposure completing sets exposed
    # and releases its claim under that lock, so a reader can't see neither.
    def exposed_or_exposing?(assignment)
      # exposed only moves false -> true: the positive result is stable.
      return true if assignment.exposed

      @queue_mutex.synchronize { assignment.exposed || @exposing.key?(assignment) }
    end

    # Resolved while its unit was missing: a no-unit split rule, or a holdout
    # whose arm could not be computed yet.
    def missing_unit?(assignment)
      assignment.rule_missing_unit || (!assignment.holdout_assignments.nil? && assignment.holdout_assignments.include?(nil))
    end

    def unit_now_set?(assignment)
      missing_unit?(assignment) && !assignment.unit_type.nil? && !@units[assignment.unit_type.to_sym].nil?
    end

    # Arm 0 always holds the unit out. In a 3-arm holdout arm 1 is "full-on
    # only", so it holds out experiments that are not full-on. The arm count
    # comes from the split, never from holdoutType.
    def held_out_by?(variant, arm_count, full_on_variant)
      return true if variant == 0

      arm_count == 3 && variant == 1 && full_on_variant == 0
    end

    # Only (id, iteration) per holdout: a same-iteration seed or split edit
    # must not rebuild an exposed assignment and expose it again.
    def holdout_set_matches(entry, assignment)
      fresh = entry.holdouts
      pinned = assignment.holdouts
      return true if fresh.equal?(pinned) || (!fresh.nil? && fresh.equal?(assignment.matched_holdouts))
      return false if fresh.nil? || pinned.nil?
      return false unless fresh.length == pinned.length

      matches = fresh.each_with_index.all? do |holdout, i|
        holdout_id(holdout.id) == holdout_id(pinned[i].id) && holdout.iteration == pinned[i].iteration
      end
      # The pinned list still names the exposures, so an equivalent list from a
      # refresh is remembered apart and later reads compare it by identity.
      assignment.matched_holdouts = fresh if matches
      matches
    end

    # The arm is computed with the covered experiment's unit type, cached per
    # (holdout id, unit type) and kept while the holdout's iteration is
    # unchanged, together with the arm count it was computed against. nil
    # means the unit is not set yet; it is never cached.
    def holdout_assignment(holdout, unit_type)
      id = holdout_id(holdout.id)
      key = [id, unit_type]
      cached = @holdout_assignments&.[](key)
      return cached if cached && cached.iteration == holdout.iteration

      uid = @units[unit_type.to_sym]
      return nil if uid.nil?

      assignment = Assignment.new
      assignment.id = id
      assignment.iteration = holdout.iteration
      assignment.unit_type = unit_type
      assignment.variant = variant_assigner(unit_type, uid).assign(holdout.split, holdout.seed_hi || 0,
                                                                   holdout.seed_lo || 0)
      assignment.assigned = true
      assignment.holdout_arm_count = holdout.split.length
      (@holdout_assignments ||= {})[key] = assignment
    end

    def audience_matches(entry, assignment, unit_type = entry.data.unit_type)
      experiment = entry.data
      key = entry.rule_key
      cached_key = assignment.rule_key || NO_RULES
      # The environment is fixed per context, so the rules text alone
      # identifies them. Equal text from a refresh is acknowledged by
      # adopting the new object, so later reads compare by identity.
      key_changed = !key.equal?(cached_key)
      if key_changed && key == cached_key
        assignment.rule_key = key
        key_changed = false
      end

      return false if key_changed && key.empty? && assignment.rule_override

      if @attrs_seq > (assignment.attrs_seq || 0) || key_changed
        rule_attrs = nil
        unless key.empty?
          # Exposed, or being exposed right now (its clock may set the unit):
          # the no-unit variant stays, so a unit arriving can't switch it.
          pinned_missing = assignment.rule_missing_unit && exposed_or_exposing?(assignment)
          rule_attrs = matcher_attributes(rule_matcher)
          rule = resolve_rule(entry, rule_attrs, pinned_missing, unit_type)
          return false if rule&.first != assignment.rule_variant

          assignment.rule_missing_unit = rule ? rule.last : false
        end

        # A held-out unit skipped the audience when assigned, so it is not
        # evaluated here either; only a rule can take it out of suppression.
        if !assignment.rule_override && !assignment.suppressed &&
           !experiment.audience.nil? && experiment.audience.size > 0
          match = @audience_matcher.evaluate(experiment.audience, audience_attributes(rule_attrs))
          # An indeterminate result (no filter, bad JSON) keeps the cached flag.
          new_audience_mismatch = match.nil? ? assignment.audience_mismatch : !match.result

          return false if new_audience_mismatch != assignment.audience_mismatch
        end

        assignment.rule_key = key
        assignment.attrs_seq = @attrs_seq
      end
      true
    end

    # A custom audience matcher written for v1.3.0 only implements
    # evaluate(audience, attributes); rules then use the default engine.
    def rule_matcher
      @rule_matcher ||= begin
        rule_capable = @audience_matcher.respond_to?(:parse_rules) &&
                       @audience_matcher.respond_to?(:evaluate_parsed_rules)
        rule_capable ? @audience_matcher : AudienceMatcher.new(DefaultAudienceDeserializer.new)
      end
    end

    # Returns [variant, missing_unit], or nil to fall back to normal
    # assignment (as JS and Java do for an out-of-range variant or a split
    # without one percentage per variant).
    # A switchback's split rule randomizes over its serving unit (unit_type).
    def resolve_rule(entry, attrs, unit_pinned_missing, unit_type = entry.data.unit_type)
      experiment = entry.data
      return nil if entry.rules.nil?

      action = rule_matcher.evaluate_parsed_rules(entry.rules, @environment, attrs)
      return nil if action.nil?

      variant_count = experiment.variants.length
      unless action.split?
        return action.variant >= 0 && action.variant < variant_count ? [action.variant, false] : nil
      end
      return nil if action.split.length != variant_count

      uid = unit_type.nil? || unit_pinned_missing ? nil : @units[unit_type.to_sym]
      return [experiment.full_on_variant || 0, true] if uid.nil?

      assigner = variant_assigner(unit_type, uid)
      [assigner.assign(action.split, experiment.seed_hi, experiment.seed_lo), false]
    end

    # The state is read under the lock, so each holder sees data at least as
    # new as the previous one: a read that started before a refresh can't
    # overwrite assignments (or holdout arms) already built from newer data,
    # which would reset their exposed flag and expose them again.
    # now is the caller's clock reading, so a switchback's period, its cluster
    # attributes and its exposure's exposedAt all agree; without one, the
    # clock is read, outside the lock, once a switchback is found.
    # With defer_clock, nil is returned for a switchback found without a
    # reading instead, so the caller takes the reading it also exposes with.
    def assignment(experiment_name, now = nil, defer_clock = false)
      @assignment_mutex.synchronize { cached_or_new_assignment(experiment_name, @state, now) } ||
        (defer_clock ? nil : switchback_peek(experiment_name))
    end

    # A switchback looked up without a reading: resolved at one taken now, or,
    # from this context's own clock while it is read for a switchback, a
    # control placeholder that is never cached or exposed.
    def switchback_peek(experiment_name)
      now = switchback_reading
      return assignment(experiment_name, now) unless now.nil?

      placeholder = Assignment.new
      placeholder.name = experiment_name.to_s
      placeholder.exposed = true
      placeholder
    end

    # The clock reading a switchback read is resolved and exposed at, or nil
    # when this thread is already reading this context's clock for one (the
    # clock called back into a switchback read), so the read does not recurse.
    def switchback_reading
      fiber = Fiber.current
      # Per context and per fiber: another context's clock read, or another
      # thread's, is not a re-entry. The first reader is held in an ivar and
      # only concurrent ones go to the Hash. The check and the registration
      # are one step under a small lock, and each fiber clears only its own
      # registration. Registration and release run with interrupts deferred,
      # and the release is in the ensure of the scope that registered, so an
      # interrupt can't leave this fiber registered (which would make its
      # next read serve control with no exposure). The supplied clock runs
      # under the caller's own interrupt mask: interruptible by default, and
      # still deferred when the caller deferred interrupts.
      primary = nil
      begin
        Thread.handle_interrupt(DEFER_INTERRUPTS) { primary = switchback_register(fiber) }
        return nil if primary.nil?

        now_millis
      ensure
        Thread.handle_interrupt(DEFER_INTERRUPTS) { switchback_release(fiber, primary) } unless primary.nil?
      end
    end

    # true when fiber became the primary reader, false when it was added to
    # the Hash, nil when it is already reading (a re-entry).
    def switchback_register(fiber)
      @switchback_guard.synchronize do
        reader = @switchback_reader
        return nil if fiber.equal?(reader) || @switchback_readers.key?(fiber)

        if reader.nil?
          @switchback_reader = fiber
          true
        else
          @switchback_readers[fiber] = true
          false
        end
      end
    end

    def switchback_release(fiber, primary)
      @switchback_guard.synchronize do
        if primary
          @switchback_reader = nil if @switchback_reader.equal?(fiber)
        else
          @switchback_readers.delete(fiber)
        end
      end
    end

    # nil for a switchback when now is nil.
    def cached_or_new_assignment(experiment_name, state, now = nil)
      exp_key = experiment_name.to_s.to_sym
      custom = @cassignments[exp_key]
      override = @overrides[exp_key]
      # The index is keyed as experiment() keys it; exp_key is that key already.
      experiment = state.index[exp_key]
      if @switchbacks
        if !experiment.nil? && experiment.switchback
          return nil if now.nil?

          return switchback_assignment(experiment_name.to_s, experiment, custom, override, now)
        end

        drop_switchback_epoch(experiment_name.to_s)
      end
      assignment = @assignment_cache[experiment_name.to_s]

      # Built from the empty snapshot of a failed context that a refresh has
      # since recovered with the experiment: resolved again against the
      # recovered data. The marker stays on the old assignment, so a rebuild
      # that raises leaves it ineligible for reuse.
      # (The failed snapshot has no experiments, so a read on it never matches.)
      if @failed_marked && !assignment.nil? && !experiment.nil? &&
         assignment.instance_variable_get(:@failed_snapshot)
        assignment = nil
      end
      # Inline guard: only an unexposed no-unit result can be stale, and the
      # check itself takes the queue lock.
      if !assignment.nil? && !assignment.exposed &&
         (assignment.rule_missing_unit || assignment.holdout_assignments&.include?(nil)) &&
         stale_missing_unit?(assignment)
        assignment = nil
      end

      if !assignment.nil?
        if !override.nil?
          if assignment.overridden && assignment.variant == override &&
             (experiment.nil? || holdout_set_matches(experiment, assignment))
            return assignment
          end
        elsif experiment.nil?
          # A rule-won assignment came from the experiment's rules, so it is
          # rebuilt once the experiment is gone.
          return assignment if !assignment.assigned && !assignment.rule_override && !assignment.overridden
        elsif (custom.nil? || assignment.rule_override || assignment.suppressed ||
               (custom == assignment.variant && (assignment.custom || assignment.exposed))) &&
              experiment_matches(experiment.data, assignment) &&
              # Inline nil check: a method call here costs ~4% on the no-holdout path.
              (experiment.holdouts.nil? ? assignment.holdouts.nil? : holdout_set_matches(experiment, assignment)) &&
              ((experiment.unconditional && assignment.rule_key.equal?(NO_RULES)) ||
               audience_matches(experiment, assignment))
          # A rule wins over a custom assignment, and a held-out unit never
          # takes one. An unexposed assignment that merely equals a new custom
          # variant is rebuilt to flag it custom.
          return assignment
        end
      end

      assignment = Assignment.new
      assignment.name = experiment_name
      assignment.eligible = true

      if !experiment.nil? && !experiment.holdouts.nil?
        data = experiment.data
        unit_type = data.unit_type
        assignment.holdouts = experiment.holdouts
        assignment.holdout_assignments = experiment.holdouts.map do |holdout|
          unit_type.nil? ? nil : holdout_assignment(holdout, unit_type)
        end
        assignment.suppressed = assignment.holdout_assignments.any? do |holdout_assignment|
          !holdout_assignment.nil? &&
            held_out_by?(holdout_assignment.variant, holdout_assignment.holdout_arm_count, data.full_on_variant)
        end
      end

      if !override.nil?
        unless experiment.nil?
          assignment.id = experiment.data.id
          assignment.unit_type = experiment.data.unit_type
        end
        assignment.overridden = true
        assignment.variant = override
      elsif !experiment.nil?
        data = experiment.data
        assignment.unit_type = data.unit_type
        assignment.id = data.id
        assignment.iteration = data.iteration
        assignment.traffic_split = data.traffic_split
        assignment.full_on_variant = data.full_on_variant
        assignment.rule_key = experiment.rule_key
        rule_attrs = assignment.rule_key.empty? ? nil : matcher_attributes(rule_matcher)
        rule = rule_attrs.nil? ? nil : resolve_rule(experiment, rule_attrs, false)
        assignment.rule_variant = rule&.first
        assignment.rule_missing_unit = rule ? rule.last : false

        # A matching rule wins over holdout suppression, as an override does;
        # suppression skips the audience, full-on, traffic and custom paths.
        if rule
          assignment.rule_override = true
          assignment.variant = rule.first
        elsif assignment.suppressed
          assignment.variant = 0
        else
          if !data.audience.nil? && data.audience.size > 0
            match = @audience_matcher.evaluate(data.audience, audience_attributes(rule_attrs))
            assignment.audience_mismatch = true if match && !match.result
          end

          if data.audience_strict && assignment.audience_mismatch
            assignment.variant = 0
          elsif data.full_on_variant == 0
            uid = @units[data.unit_type.to_sym]
            unless uid.nil?
              assigner = VariantAssigner.new(uid)
              eligible = assigner.assign(data.traffic_split, data.traffic_seed_hi, data.traffic_seed_lo) == 1
              if eligible
                if !custom.nil?
                  assignment.variant = custom
                  assignment.custom = true
                else
                  assignment.variant = assigner.assign(data.split, data.seed_hi, data.seed_lo)
                end
              else
                assignment.eligible = false
                assignment.variant = 0
              end
              assignment.assigned = true
            end
          else
            assignment.assigned = true
            assignment.variant = data.full_on_variant
            assignment.full_on = true
          end
        end
        assignment.attrs_seq = @attrs_seq
      end

      if !experiment.nil? && assignment.variant >= 0 && assignment.variant < experiment.data.variants.length
        assignment.variables = experiment.variables[assignment.variant] || {}
      end

      failed_built = state.equal?(@failed_state)
      # A read that finishes after a refresh recovered the context must not
      # replace what was resolved against the recovered data, unless that
      # data lacks the experiment too and would resolve it the same way.
      if failed_built && !@state.equal?(@failed_state) && !experiment(experiment_name.to_s).nil?
        return assignment
      end

      # Provenance belongs to the new assignment before the single cache
      # write. An interrupted replacement leaves the old assignment marked;
      # a marker on an uncached replacement has no effect on later reads.
      if failed_built
        assignment.instance_variable_set(:@failed_snapshot, true)
        @failed_marked = true
      end
      @assignment_cache[experiment_name.to_s] = assignment
      assignment
    end

    # As java-sdk Context.getVariableAssignment resolves a key shared by
    # several experiments: the first one, in experiment id order, that the
    # unit is assigned to, overridden in or rule-assigned in wins, and only
    # that one is exposed. A winner whose variant lacks the key gives the
    # default; the walk never moves past it. When none wins, a held-out unit
    # reads the first held-out experiment (control, or the default if its
    # control lacks the key). A non-peek read still exposes the holdouts of
    # each candidate it visits, as java-sdk does.
    def resolve_variable_value(key, default_value, expose)
      key = key.to_s.to_sym
      winner = nil
      now = nil
      attempts = 0
      while true # rubocop:disable Style/InfiniteLoop -- no block allocation on the read path
        return default_value if attempts >= VARIABLE_WALK_ATTEMPTS

        attempts += 1
        state = @state
        # Read once a candidate is a switchback, so every switchback the walk
        # resolves shares a reading and an ordinary walk reads no clock
        # before its claim; the walk then starts again with that reading.
        winner = variable_assignment(key, expose, state, now)
        if @switchbacks && winner.equal?(NEEDS_CLOCK)
          attempts -= 1
          now = switchback_reading
          # From this context's own clock while it reads it for a switchback:
          # the default, with no exposure, instead of recursing.
          return default_value if now.nil?

          next
        end
        visited = nil
        winner, visited = winner if winner.is_a?(Array)
        # A refresh, even one from a holdout's logger, restarts the walk.
        next unless @state.equal?(state)

        unless visited.nil?
          i = 0
          while i < visited.length && @state.equal?(state)
            queue_holdout_exposures(visited[i])
            i += 1
          end
          next unless @state.equal?(state)
        end
        break if winner.nil? || !expose || winner.exposed
        # The unit was set in between, so the walk may now pick another
        # candidate: it starts again, as java-sdk's settleExposure does.
        break unless claim_and_queue_exposure(winner, winner.name, now) == :evicted
      end
      return default_value if winner.nil? || winner.variables.nil? || !winner.variables.key?(key)

      winner.variables[key]
    end

    # Returns the winner, or, when exposing and a visited candidate still has
    # a holdout to expose, [winner, those candidates] (only then allocated);
    # the caller exposes them once the walk stands.
    def variable_assignment(key, expose, state = @state, now = nil)
      candidates = state.index_variables[key]
      return nil if candidates.nil?

      visited = nil
      suppressed_fallback = nil
      i = 0
      # An index loop, not each: no block frame per candidate on the read path.
      while i < candidates.length
        # Resolved from the state current under the assignment lock, so a read
        # that a refresh overtook can't reinstall an old assignment.
        assignment = assignment(candidates[i].data.name, now, true) || (return NEEDS_CLOCK)
        # As in java-sdk, visited candidates' holdouts precede the winner's exposure.
        if expose && !assignment.holdout_assignments.nil? &&
           (!assignment.exposed || assignment.overridden) && holdouts_pending?(assignment)
          (visited ||= []) << assignment
        end
        if assignment.assigned || assignment.overridden || assignment.rule_override
          return visited ? [assignment, visited] : assignment
        end

        suppressed_fallback ||= assignment if assignment.suppressed
        i += 1
      end
      visited ? [suppressed_fallback, visited] : suppressed_fallback
    end

    # Whether a candidate has a holdout arm still to expose (or, for an
    # override, one still to resolve). A warm read past an exposed loser then
    # collects nothing.
    def holdouts_pending?(assignment)
      arms = assignment.holdout_assignments
      i = 0
      while i < arms.length
        arm = arms[i]
        if arm.nil?
          unit_type = assignment.unit_type
          return true if assignment.overridden && !unit_type.nil? && !@units[unit_type.to_sym].nil?
        elsif !arm.exposed
          return true
        end

        i += 1
      end
      false
    end

    # Replaces the arms of an override still missing them, once its unit is
    # set; the holdout arm cache is written under the assignment lock.
    def resolve_late_holdout_arms(assignment)
      arms = assignment.holdout_assignments
      return unless unit_now_set?(assignment) && arms.include?(nil)

      @assignment_mutex.synchronize do
        arms = assignment.holdout_assignments
        # The live holdouts (a refresh's equivalent list, if any): the arms are
        # decided now, so they and their exposures' names come from those, as
        # java-sdk resolves an override's holdouts against the installed data.
        holdouts = assignment.matched_holdouts || assignment.holdouts
        if arms.include?(nil)
          assignment.holdout_assignments = arms.each_with_index.map do |arm, i|
            arm || holdout_assignment(holdouts[i], assignment.unit_type)
          end
          assignment.holdouts = holdouts
        end
      end
    end

    # Exposes the holdouts covering a visited candidate, from the arms pinned
    # in its assignment, without exposing the candidate itself.
    def queue_holdout_exposures(assignment)
      return if assignment.exposed && !assignment.overridden

      # As java-sdk resolves an override's holdouts live on each visit, an
      # arm an override could not get before its unit was set is resolved
      # once the unit is, so its holdout is exposed even after the override.
      resolve_late_holdout_arms(assignment) if assignment.overridden
      holdout_assignments = assignment.holdout_assignments
      return if holdout_assignments.nil?

      # Checked again under the lock; this keeps warm reads off the clock and lock.
      return if holdout_assignments.all? { |holdout_assignment| holdout_assignment.nil? || holdout_assignment.exposed }

      exposed_at = now_millis
      holdout_exposures = nil
      @queue_mutex.synchronize do
        check_not_closed?
        # Markers and exposures commit together, as on the exposure claim
        # path, so a cancelled read can't leave a holdout marked with nothing
        # queued.
        Thread.handle_interrupt(DEFER_INTERRUPTS) do
          holdout_assignments.each_with_index do |holdout_assignment, i|
            next if holdout_assignment.nil? || holdout_assignment.exposed

            holdout_assignment.exposed = true
            (holdout_exposures ||= []) << enqueue_exposure(assignment.holdouts[i].name, holdout_assignment, exposed_at)
          end
        end
      end
      holdout_exposures&.each { |e| log_event(ContextEventLogger::EVENT_TYPE::EXPOSURE, e) }
    end

    def experiment(experiment, state = @state)
      state.index[experiment.to_s.to_sym]
    end

    def unit_hash(unit_type, unit_uid)
      @hashed_units[unit_type] = Hashing.hash_unit(unit_uid)
    end

    def variant_assigner(unit_type, unit_hash)
      @assigners[unit_type] ||= VariantAssigner.new(unit_hash)
    end

    # Builds the snapshot for data, calling the variable parser; callers run
    # it outside the readiness lock so a parser may call wait_until_ready.
    # The membership bookkeeping defers asynchronous interrupts (Timeout,
    # Thread#raise), so one landing while it waits for the lock can't leave
    # this thread registered or unbalanced. The parsing keeps the caller's
    # interrupt mask: interruptible by default, deferred if the caller masked.
    # Ruby can't run the parse under the caller's mask inside a masked
    # cleanup, so an interrupt landing as the cleanup starts can skip it; a
    # registration only counts while the thread is inside build_state (see
    # building?), and the next build or wait drops one left behind.
    def build_state(data)
      thread = Thread.current
      # Only this thread adds or removes its own entry, so without one now
      # there is none under the lock either, and the stack walk is skipped.
      nested = @building_threads.key?(thread) && build_state_on_stack?(1)
      registered = false
      begin
        Thread.handle_interrupt(Object => :never) do
          @ready_mutex.synchronize do
            # [count, fiber that registered first]. A count left by an
            # interrupted cleanup in this fiber, with no build of it still
            # running further up the stack, is dropped first.
            entry = @building_threads[thread]
            # (The stack is checked above, before entering these blocks.)
            entry = nil if entry && (entry[1].equal?(Fiber.current) ? !nested : !entry[1].alive?)
            @building_threads[thread] = entry ? [entry[0] + 1, entry[1]] : [1, Fiber.current]
          end
          registered = true
        end
        build_state_maps(data)
      ensure
        if registered
          Thread.handle_interrupt(Object => :never) do
            @ready_mutex.synchronize do
              entry = @building_threads[thread]
              if entry && entry[0] > 1
                @building_threads[thread] = [entry[0] - 1, entry[1]]
              elsif entry
                @building_threads.delete(thread)
              end
            end
          end
        end
      end
    end

    # True while this thread is building a snapshot (a variable parser calling
    # back). A registration whose build has unwound without its cleanup is
    # dropped here, so the thread waits like any other.
    def building?
      thread = Thread.current
      entry = @ready_mutex.synchronize { @building_threads[thread] }
      return false if entry.nil?
      return true unless stale_build_entry?(entry)

      Thread.handle_interrupt(Object => :never) do
        @ready_mutex.synchronize { @building_threads.delete(thread) if @building_threads[thread].equal?(entry) }
      end
      false
    end

    # A backtrace covers only the current fiber, so the stack is checked only
    # from the fiber that registered; a parser that waits from a nested fiber
    # still counts as building. A registering fiber that has ended is stale.
    def stale_build_entry?(entry)
      fiber = entry[1]
      return !build_state_on_stack?(0) if fiber.equal?(Fiber.current)
      return true unless fiber.alive?
      # Ruby 3.0+ can read the registering fiber's stack from a fiber it
      # resumed; 2.7 cannot, so there a live registering fiber still counts.
      return false unless fiber.respond_to?(:backtrace_locations)

      !build_state_on_stack?(0, fiber.backtrace_locations || [])
    end

    # Whether more than skip build_state frames are on this thread's stack.
    # Called only outside build_state's blocks, so each frame is one build.
    def build_state_on_stack?(skip, locations = caller_locations)
      locations.count { |location| location.path == __FILE__ && location.base_label == "build_state" } > skip
    end

    def build_state_maps(data)
      index = {}
      index_variables = {}
      custom_fields = {}
      holdouts_by_id = NO_HOLDOUTS

      # Only holdouts with a numeric split and seeds can assign a unit; the
      # others are ignored, and so are holdoutIds that name none of them.
      # A custom deserializer's data may predate holdouts, so they are optional.
      holdouts = data.holdouts if data.respond_to?(:holdouts)
      holdouts.each do |holdout|
        next unless holdout.is_a?(Experiment)

        id = holdout_id(holdout.id)
        split = holdout.split
        next if id.nil? || !split.is_a?(Array) || split.empty? || !split.all?(Numeric)
        next unless [holdout.seed_hi, holdout.seed_lo].all? { |seed| seed.nil? || seed.is_a?(Integer) }

        holdouts_by_id = {} if holdouts_by_id.frozen?
        holdouts_by_id[id] = holdout
      end if holdouts.is_a?(Array)

      if data && !data.experiments.nil? && !data.experiments.empty?
        data.experiments.each do |experiment|
          experiment_custom_field_values = {}

          experiment_variables = ExperimentVariables.new
          experiment_variables.data = experiment
          rules = experiment.assignment_rules
          if rules.is_a?(String) && !rules.empty?
            experiment_variables.rule_key = rules
            experiment_variables.rules = rule_matcher.parse_rules(rules)
          else
            experiment_variables.rule_key = NO_RULES
          end
          experiment_variables.unconditional = experiment_variables.rule_key.equal?(NO_RULES) &&
                                               (experiment.audience.nil? || experiment.audience.empty?)
          holdout_ids = experiment.holdout_ids unless holdouts_by_id.empty? || !experiment.respond_to?(:holdout_ids)
          if holdout_ids.is_a?(Array) && !holdout_ids.empty?
            holdouts = holdout_ids.filter_map { |id| holdouts_by_id[holdout_id(id)] }.uniq.sort_by { |h| holdout_id(h.id) }
            experiment_variables.holdouts = holdouts unless holdouts.empty?
          end
          experiment_variables.variables ||= []
          experiment.variants.each do |variant|
            if !variant.config.nil? && !variant.config.empty?
              variables = @variable_parser.parse(self, experiment.name, variant.name,
                                                 variant.config) || {}
              variables.keys.each do |key|
                # Kept sorted and unique by experiment id, as the JavaScript SDK does.
                list = (index_variables[key] ||= [])
                at = list.bsearch_index { |other| other.data.id >= experiment.id } || list.length
                list.insert(at, experiment_variables) unless list[at]&.data&.id == experiment.id
              end
              experiment_variables.variables.push(variables)
            else
              experiment_variables.variables.push({})
            end
          end

          if !experiment.custom_field_values.nil?
            experiment.custom_field_values.each do |custom_field_value|
              value = ContextCustomFieldValues.new
              value.type = custom_field_value.type

              if !custom_field_value.value.nil?
                custom_value = custom_field_value.value
                type = custom_field_value.type.to_s

                if type.start_with?("json")
                  value.value = @variable_parser.parse(self, experiment.name, custom_field_value.name, custom_value)

                elsif type.start_with?("boolean")
                  value.value = custom_value == "true"

                elsif type.start_with?("number")
                  value.value = custom_value.to_i

                else
                  value.value = custom_field_value.value
                end

                experiment_custom_field_values[custom_field_value.name] = value

              end
            end
          end

          index[experiment.name.to_sym] = experiment_variables
          custom_fields[experiment.name] = experiment_custom_field_values
        end
      end

      state = State.new(data, index, index_variables, custom_fields)
      mark_switchbacks(state)
    end

    # Marks each switchback experiment of a built snapshot; a snapshot with
    # one becomes a SwitchbackSnapshot. Holdouts never apply to a switchback.
    # A custom deserializer's data may predate switchbacks, so the field is
    # optional.
    def mark_switchbacks(state)
      experiments = state.data&.experiments
      return state if experiments.nil?

      switchback_state = nil
      experiments.each do |experiment|
        next unless experiment.respond_to?(:randomization_type) && experiment.randomization_type == SWITCHBACK

        entry = state.index[experiment.name.to_sym]
        next if entry.nil? || !entry.data.equal?(experiment)

        entry.switchback = switchback_entry(experiment)
        entry.holdouts = nil
        switchback_state ||= SwitchbackSnapshot.new(state.data, state.index, state.index_variables, state.custom_fields)
      end
      switchback_state || state
    end

    # Called right before state is installed, under the readiness lock (or
    # from the constructor): a switchback keeps its generation while it is
    # unchanged (see assign_switchback_generations).
    def prepare_switchbacks(state)
      return if @switchbacks.nil? && !state.instance_of?(SwitchbackSnapshot)

      # Set before the state, and kept once a switchback was installed: its
      # epochs must still be dropped.
      @switchbacks ||= SwitchbackState.new({}, 0, nil, {})
      assign_switchback_generations(state.index, @state.index)
    end

    # A switchback keeps its generation while its previous definition was a
    # switchback with the same identity; otherwise it gets a fresh one, so its
    # cached slots are dropped on its next resolution (an epoch change).
    def assign_switchback_generations(index, previous_index)
      index.each do |name, installed|
        next unless installed.switchback

        previous = previous_index[name]
        installed.switchback.generation = if same_switchback_identity?(previous, installed)
          previous.switchback.generation
        else
          @switchbacks.generation += 1
        end
      end
    end

    # id, iteration, the ordered cluster map, the allow-list, startAt,
    # periodMs and design, plus unitType when either side takes the legacy
    # path. Seed, split and the analysis-only fields are not identity.
    def same_switchback_identity?(previous, installed)
      return false if previous.nil? || !previous.switchback

      a = previous.data
      b = installed.data
      a.id == b.id && a.iteration == b.iteration && previous.switchback.grid == installed.switchback.grid &&
        ((!previous.switchback.source_paths.nil? && !installed.switchback.source_paths.nil?) ||
         a.unit_type == b.unit_type)
    end

    def switchback_entry(experiment)
      clusters = experiment.switchback_clusters
      paths = Absmartly::Switchback::Serving.source_paths(clusters)
      SwitchbackEntry.new(Absmartly::Switchback::Serving.source_types(clusters), paths,
                          paths&.to_set(&:root_key)&.freeze, nil, switchback_grid(experiment))
    end

    def switchback_grid(experiment)
      values = experiment.switchback_cluster_values
      # By the text each entry admits, so [17] and [17.0] (which admits
      # nothing) differ although Ruby's == finds them equal.
      values = values.map { |value| Absmartly::Switchback::Serving.allowed_text(value) } if values.is_a?(Array)
      [Experiment.ordered_clusters(experiment.switchback_clusters), values,
       experiment.switchback_start_at, experiment.switchback_period_ms, experiment.switchback_design_type]
    end

    # Whether the Collector can serve the schedule: an hour-aligned start in
    # [0, 10000-01-01), used as served, a period > 0 and at least two arms.
    def switchback_schedule_servable?(experiment)
      start_at = experiment.switchback_start_at
      period_ms = experiment.switchback_period_ms
      start_at.is_a?(Integer) && start_at >= 0 && start_at < SWITCHBACK_MAX_ANCHOR_MS &&
        (start_at % SWITCHBACK_ANCHOR_ALIGNMENT_MS).zero? &&
        period_ms.is_a?(Integer) && period_ms > 0 &&
        experiment.split.is_a?(Array) && experiment.split.length >= 2
    end

    # floor((now - startAt) / periodMs), or nil before the start, for an
    # unservable schedule and on the legacy path.
    def switchback_period(entry, now)
      return nil if entry.switchback.source_paths.nil? || !switchback_schedule_servable?(entry.data)

      start_at = entry.data.switchback_start_at
      now < start_at ? nil : (now - start_at).div(entry.data.switchback_period_ms)
    end

    def switchback_seed(experiment)
      ((experiment.seed_hi || 0) << 32) | ((experiment.seed_lo || 0) & 0xffffffff)
    end

    # The Collector's switchbackServing at now. A missing, empty or unreadable
    # cluster map takes the legacy path.
    # units maps unit type names to uids and attributes is the attribute list
    # read, so a publish can resolve the cluster again from its own payload.
    def resolve_switchback_serving(entry, now, units, attributes)
      if entry.switchback.source_paths.nil?
        return Absmartly::Switchback::Serving.legacy(entry.data.unit_type, units)
      end

      Absmartly::Switchback::Serving.resolve(entry.switchback.source_types, entry.switchback.source_paths,
                                             entry.data.switchback_cluster_values, units) do |path|
        attribute = latest_attribute(path.root_key, now, attributes)
        attribute.nil? ? nil : path.resolve_attribute(attribute.value)
      end
    end

    # The attributes set so far, with the value of each cluster source a
    # lookup at or after now can select copied, so a caller that later
    # changes the object it set can't change the cluster the slot served or
    # the body its exposure is published with.
    def serving_snapshot(entry, now)
      roots = entry.switchback.source_roots
      roots.nil? ? @attributes.dup : attributes_copying(roots, now).freeze
    end

    # A String, Array or Hash is copied with dup, so a subclass and a default
    # proc are kept; a shared or cyclic part is copied once. Values are
    # replaced in place, never through []=, so a subclass that rewrites keys
    # is copied as is. Nesting deeper than a cluster path reads, and a value
    # that dup does not copy or whose copy raises, are kept as they are.
    def copy_attribute_value(value, copies = {}.compare_by_identity, depth = 0, keys: true)
      return value unless value.is_a?(String) || value.is_a?(Array) || value.is_a?(Hash)
      return value if value.frozen? && value.is_a?(String)
      # Outside installed roots, an object whose own to_json decides what it
      # writes is passed as set, so a configured serializer gets its methods
      # and state; its siblings are still copied.
      return value if !keys && own_wire_hook?(value)
      return copies[value] if copies.key?(value)
      return value if depth > Absmartly::Switchback::AttributePath::MAX_DEPTH

      # dup drops singleton methods and extended modules; a value with its own
      # to_json from either is cloned, so the copy writes what the caller's
      # object writes.
      copy = singleton_wire_hook?(value) ? value.clone(freeze: false) : value.dup
      return value if copy.equal?(value) || copy.frozen?

      copies[value] = copy
      if copy.is_a?(Array)
        copy.map! { |item| copy_attribute_value(item, copies, depth + 1, keys: keys) }
      elsif copy.is_a?(Hash)
        copy.transform_values! { |item| copy_attribute_value(item, copies, depth + 1, keys: keys) }
        # clone shares mutable keys a Hash doesn't copy itself (those of a
        # String subclass, or of an identity-compared Hash). An installed
        # root's are replaced: by their wire text, or, when its own to_json
        # decides what it writes (and may read them by their text), by keys
        # with their own text that write their wire text. Any other attribute
        # keeps the caller's, so its serializer finds them as set.
        copy_hash_keys(copy, own_text: own_wire_hook?(value)) if keys
      end
      copy
    rescue Timeout::Error
      raise
    rescue StandardError
      copies[value] = value
    end

    HASH_EACH_KEY = Hash.instance_method(:each_key)
    HASH_EACH_PAIR = Hash.instance_method(:each_pair)
    HASH_REPLACE = Hash.instance_method(:replace)
    HASH_CLEAR = Hash.instance_method(:clear)
    HASH_STORE = Hash.instance_method(:store)
    HASH_DELETE = Hash.instance_method(:delete)
    private_constant :HASH_EACH_KEY, :HASH_EACH_PAIR, :HASH_REPLACE, :HASH_CLEAR, :HASH_STORE, :HASH_DELETE

    # Gives a copied Hash keys of its own, through Hash's own methods, so a
    # subclass overriding each_key, each_pair, replace or store can't break
    # the copy. The refill table starts as a native copy of the Hash,
    # cleared, so it keeps the default, default proc and identity mode. A
    # String key the request could see change (a mutable one, a subclass, or
    # one with its own to_s) is replaced by a frozen plain String of the text
    # the serializer writes for it, so no later edit to the caller's key or
    # its comparison can change the saved fields; fields that write the same
    # name keep the last value, as a JSON reader takes them. A key with no
    # String text is left out. A frozen plain String writes itself and can't
    # change, so it is kept, and an identity lookup by it still finds it.
    def copy_hash_keys(hash, own_text: false)
      # With a block: without one, Hash#each_key's enumerator dispatches to
      # the subclass's own each_key.
      changing = false
      HASH_EACH_KEY.bind_call(hash) { |key| break changing = true if changing_string_key?(key) }
      return unless changing

      fresh = HASH_CLEAR.bind_call(HASH_REPLACE.bind_call({}, hash))
      HASH_EACH_PAIR.bind_call(hash) do |key, item|
        copied = if !changing_string_key?(key) then key
        elsif own_text then own_text_key(key)
        else wire_text_key(key)
        end
        next if copied.equal?(COPY_FAILED)

        # Deleted first, so a key the copy already holds moves to the end:
        # each name's last value stays last, as the original JSON orders it.
        HASH_DELETE.bind_call(fresh, copied)
        HASH_STORE.bind_call(fresh, copied, item)
      end
      HASH_REPLACE.bind_call(hash, fresh)
    rescue Timeout::Error
      raise
    rescue StandardError
      nil
    end

    COPY_FAILED = Object.new.freeze
    # Object's own predicates and reflection, which a key's or value's class
    # can't override.
    OBJECT_IS_A = Object.instance_method(:is_a?)
    OBJECT_FROZEN = Object.instance_method(:frozen?)
    OBJECT_CLASS = Object.instance_method(:class)
    OBJECT_METHOD = Object.instance_method(:method)
    STRING_TO_S = String.instance_method(:to_s)
    MODULE_INSTANCE_METHOD = Module.instance_method(:instance_method)
    MODULE_METHOD_DEFINED = Module.instance_method(:method_defined?)
    MODULE_PRIVATE_METHOD_DEFINED = Module.instance_method(:private_method_defined?)
    OBJECT_CLONE = Object.instance_method(:clone)
    OBJECT_FREEZE = Object.instance_method(:freeze)
    OBJECT_DEFINE_SINGLETON_METHOD = Object.instance_method(:define_singleton_method)
    OBJECT_INSTANCE_VARIABLES = Object.instance_method(:instance_variables)
    OBJECT_INSTANCE_VARIABLE_GET = Object.instance_method(:instance_variable_get)
    OBJECT_INSTANCE_VARIABLE_SET = Object.instance_method(:instance_variable_set)
    private_constant :COPY_FAILED, :OBJECT_IS_A, :OBJECT_FROZEN, :OBJECT_CLASS, :OBJECT_METHOD, :STRING_TO_S, :MODULE_INSTANCE_METHOD,
                     :MODULE_METHOD_DEFINED, :MODULE_PRIVATE_METHOD_DEFINED, :OBJECT_CLONE, :OBJECT_FREEZE,
                     :OBJECT_DEFINE_SINGLETON_METHOD, :OBJECT_INSTANCE_VARIABLES, :OBJECT_INSTANCE_VARIABLE_GET,
                     :OBJECT_INSTANCE_VARIABLE_SET

    # Whether value's own to_json (its class's or a singleton one) decides what
    # it writes, rather than String's, Array's or Hash's.
    def own_wire_hook?(value)
      owner = own_method_owner(value, :to_json)
      case value
      when String then !owner.equal?(STRING_TO_JSON_OWNER)
      when Array then !owner.equal?(ARRAY_TO_JSON_OWNER)
      when Hash then !owner.equal?(HASH_TO_JSON_OWNER)
      else false
      end
    end

    # Whether value's effective to_json chain is not the one its class
    # defines: a singleton method, or a module extended or prepended on this
    # object (even one its class also includes, which super then runs twice),
    # all of which dup drops.
    def singleton_wire_hook?(value)
      klass = OBJECT_CLASS.bind_call(value)
      # A class that doesn't define to_json (undefined it): any to_json the
      # object answers is its own.
      unless MODULE_METHOD_DEFINED.bind_call(klass, :to_json) || MODULE_PRIVATE_METHOD_DEFINED.bind_call(klass, :to_json)
        return true
      end

      own = OBJECT_METHOD.bind_call(value, :to_json)
      defined = MODULE_INSTANCE_METHOD.bind_call(klass, :to_json)
      while own && defined
        return true unless own.owner.equal?(defined.owner)

        own = own.super_method
        defined = defined.super_method
      end
      !own.nil? || !defined.nil?
    end

    def own_method_owner(object, name)
      OBJECT_METHOD.bind_call(object, name).owner
    end

    def changing_string_key?(key)
      return false unless OBJECT_IS_A.bind_call(key, String)

      !OBJECT_FROZEN.bind_call(key) || !OBJECT_CLASS.bind_call(key).equal?(String) ||
        !own_method_owner(key, :to_s).equal?(STRING_TO_S.owner)
    end

    # A copied key of a custom-JSON root: a frozen clone of the caller's key,
    # so its serializer finds, compares and filters it exactly as it did the
    # original (by the key class's own hash and eql?, which may keep keys of
    # the same text apart, or raise), with copies of its mutable String,
    # Array and Hash instance variables, and with to_s pinned to the wire
    # text the original's to_s returned, so a serializer writing key.to_s
    # writes the same field.
    def own_text_key(key)
      wire = key.to_s
      return COPY_FAILED unless OBJECT_IS_A.bind_call(wire, String)

      wire = String.new(wire).freeze
      copy = OBJECT_CLONE.bind_call(key, freeze: false)
      OBJECT_INSTANCE_VARIABLES.bind_call(copy).each do |name|
        state = OBJECT_INSTANCE_VARIABLE_GET.bind_call(copy, name)
        OBJECT_INSTANCE_VARIABLE_SET.bind_call(copy, name, copy_attribute_value(state, keys: false))
      end
      OBJECT_DEFINE_SINGLETON_METHOD.bind_call(copy, :to_s) { wire }
      OBJECT_FREEZE.bind_call(copy)
    rescue Timeout::Error
      raise
    rescue StandardError
      # A key that can't be cloned still writes its field.
      wire_text_key(key)
    end

    def wire_text_key(key)
      text = key.to_s
      OBJECT_IS_A.bind_call(text, String) ? String.new(text).freeze : COPY_FAILED
    rescue Timeout::Error
      raise
    rescue StandardError
      COPY_FAILED
    end

    # An attribute name as the published JSON writes it (UTF-8 text, so a
    # UTF-16 "city" is the Collector's "city"), trimmed. Names that have no
    # UTF-8 form never match a cluster path.
    def cluster_name(name)
      text = if name.instance_of?(String)
        name
      elsif name.is_a?(Symbol)
        SYMBOL_NAME ? name.name : name.to_s
      elsif name.is_a?(String)
        # A subclass is published as its JSON.
        published = Absmartly::Switchback.attribute_json(name, :name)
        return nil unless published.is_a?(String)

        published
      else
        name.to_s
      end
      unless text.ascii_only?
        text = if text.encoding == Encoding::BINARY
          # Published as UTF-8 text when the bytes are valid UTF-8 (as values are).
          text.dup.force_encoding(Encoding::UTF_8)
        elsif text.encoding != Encoding::UTF_8
          text.encode(Encoding::UTF_8)
        else
          text
        end
      end
      # Trimmed only when padded: trimming allocates, and a long-running
      # context classifies its whole attribute history on each new period.
      text.match?(EDGE_WHITESPACE) ? trim_name(text) : text
    rescue Timeout::Error
      raise
    rescue StandardError
      # Invalid bytes have no JSON text (matching raises ArgumentError on
      # them), and a subclass's JSON may raise, so the name matches no path
      # rather than failing the read.
      nil
    end

    # Bytes 0x00 to 0x20 are never part of a UTF-8 multibyte character, so
    # trimming them by byte index keeps the text valid.
    def trim_name(text)
      first = 0
      last = text.bytesize - 1
      first += 1 while first <= last && text.getbyte(first) <= 0x20
      last -= 1 while last >= first && text.getbyte(last) <= 0x20
      text.byteslice(first, last - first + 1)
    end

    # The attribute the Collector records with an exposure at now: among those
    # set at or before now with that (trimmed) name, the latest setAt, and on a
    # tie the one set last. System attributes are never read.
    def latest_attribute(name, now, attributes)
      selected = nil
      attributes.each do |attribute|
        next unless attribute.set_at <= now && cluster_name(attribute.name) == name
        selected = attribute if selected.nil? || attribute.set_at >= selected.set_at
      end
      selected
    end

    # Port of java-sdk's switchback branch of getAssignment. Each period has
    # its own slot; the bare-name slot serves before the anchor and for an
    # unservable schedule. Caller holds @assignment_mutex.
    def switchback_assignment(name, entry, custom, override, now)
      epoch = @switchbacks.epochs[name]
      drop_switchback_epoch(name) if !epoch.nil? && epoch.generation != entry.switchback.generation

      period = switchback_period(entry, now)
      cache_key = period.nil? ? name : "#{name}#{SWITCHBACK_KEY_SEPARATOR}#{period}"
      cached = (period.nil? ? @assignment_cache : @switchbacks.slots)[cache_key]
      cached = nil unless cached.nil? || cached.switchback
      return cached if !cached.nil? && switchback_assignment_current?(cached, entry, custom, override)

      # The serving unit and cluster key are read once per slot.
      serving = cached&.serving
      read_at = cached&.serving_read_at
      units = cached&.serving_units
      attributes = cached&.serving_attributes
      if serving.nil? || serving.status == Absmartly::Switchback::Serving::ABSENT
        # The units and the attributes set so far, as the read sees them; an
        # exposure that the final payload no longer resolves to this cluster is
        # published with these.
        units = @units.transform_keys(&:to_s).freeze
        attributes = serving_snapshot(entry, now)
        serving = resolve_switchback_serving(entry, now, units, attributes)
        read_at = now
      end

      assignment = Assignment.new
      # The slot's own frozen copy, so a caller editing a String it passed to
      # an earlier read can't rename the exposure a later read queues, and a
      # publisher can't rename it for another request of a split publish.
      assignment.name = name.frozen? ? name : name.dup.freeze
      assignment.eligible = true
      assignment.custom_assignment = custom
      assignment.switchback = true
      assignment.serving = serving
      assignment.serving_read_at = read_at
      assignment.serving_units = units
      assignment.serving_attributes = attributes
      assignment.switchback_entry = entry
      assignment.id = entry.data.id
      if override.nil?
        resolve_switchback(assignment, entry, serving, custom, period)
      else
        unit_type = serving.unit_type || switchback_fallback_unit_type(entry)
        assignment.unit_type = unit_type.is_a?(String) && !unit_type.frozen? ? unit_type.dup.freeze : unit_type
        assignment.overridden = true
        assignment.variant = override
      end

      variants = entry.data.variants
      if !variants.nil? && assignment.variant >= 0 && assignment.variant < variants.length
        assignment.variables = entry.variables[assignment.variant] || {}
      end

      assignment.switchback_key = cache_key
      Thread.handle_interrupt(DEFER_INTERRUPTS) do
        (period.nil? ? @assignment_cache : @switchbacks.slots)[cache_key] = assignment
        retain_switchback_period(name, entry, period)
      end
      assignment
    end

    # The Collector's order for an eligible cluster: rules (a split rule over
    # the serving unit), audience, full-on, then, only with a current period,
    # traffic on the serving unit's hash, custom assignment and the draw over
    # the raw cluster key. Holdouts never apply.
    def resolve_switchback(assignment, entry, serving, custom, period)
      data = entry.data
      assignment.iteration = data.iteration
      assignment.traffic_split = data.traffic_split
      assignment.full_on_variant = data.full_on_variant
      assignment.rule_key = entry.rule_key
      assignment.attrs_seq = @attrs_seq
      assignment.variant = 0

      absent = serving.status == Absmartly::Switchback::Serving::ABSENT
      unit_type = absent ? switchback_fallback_unit_type(entry) : serving.unit_type
      # Frozen copy, so a publisher editing one request's exposure unit can't
      # change another request's (they share the experiment's String).
      assignment.unit_type = unit_type.is_a?(String) && !unit_type.frozen? ? unit_type.dup.freeze : unit_type
      assignment.assigned = !absent
      if absent || serving.status == Absmartly::Switchback::Serving::INELIGIBLE
        assignment.eligible = false
        assignment.switchback_silent = true
        return
      end

      rule_attrs = entry.rule_key.empty? ? nil : matcher_attributes(rule_matcher)
      rule = rule_attrs.nil? ? nil : resolve_rule(entry, rule_attrs, false, serving.unit_type)
      assignment.rule_variant = rule&.first
      if rule
        assignment.assigned = false
        assignment.rule_override = true
        assignment.rule_missing_unit = rule.last
        assignment.variant = rule.first
        return
      end

      if !data.audience.nil? && data.audience.size > 0
        match = @audience_matcher.evaluate(data.audience, audience_attributes(rule_attrs))
        assignment.audience_mismatch = true if match && !match.result
      end
      if data.audience_strict && assignment.audience_mismatch
        assignment.assigned = false
        return
      end
      if data.full_on_variant != 0
        assignment.variant = data.full_on_variant
        assignment.full_on = true
        return
      end
      if period.nil?
        assignment.eligible = false
        assignment.switchback_silent = true
        return
      end

      assigner = variant_assigner(serving.unit_type, serving.uid)
      if assigner.assign(data.traffic_split, data.traffic_seed_hi, data.traffic_seed_lo) != 1
        assignment.eligible = false
        return
      end
      if !custom.nil?
        assignment.variant = custom
        assignment.custom = true
        return
      end
      assignment.variant = Absmartly::Switchback::Assigner.assign(serving.cluster_key, period,
                                                                  switchback_seed(data), data.split.length)
    end

    def switchback_assignment_current?(assignment, entry, custom, override)
      return assignment.overridden && assignment.variant == override unless override.nil?
      return false if assignment.overridden
      return false unless assignment.rule_override || custom == assignment.custom_assignment

      data = entry.data
      return false unless data.id == assignment.id && data.iteration == assignment.iteration &&
                          data.full_on_variant == assignment.full_on_variant &&
                          data.traffic_split == assignment.traffic_split

      # Only an eligible cluster consulted its rules and audience.
      assignment.serving.status != Absmartly::Switchback::Serving::ELIGIBLE ||
        (entry.unconditional && assignment.rule_key.equal?(NO_RULES)) ||
        audience_matches(entry, assignment, assignment.unit_type)
    end

    # The unit a switchback with no serving unit is recorded under: the first
    # linked type of a readable map, otherwise the declared unitType.
    def switchback_fallback_unit_type(entry)
      entry.switchback.source_paths.nil? ? entry.data.unit_type : entry.switchback.source_types[0]
    end

    # Drops every slot of an experiment's epoch once its definition is gone,
    # no longer a switchback, or of another generation. Caller holds
    # @assignment_mutex.
    def drop_switchback_epoch(name)
      epoch = @switchbacks.epochs[name]
      return if epoch.nil?

      epoch.periods.each { |period| @switchbacks.slots.delete("#{name}#{SWITCHBACK_KEY_SEPARATOR}#{period}") }
      @assignment_cache.delete(name)
      # Keep the epoch until every slot is gone so cancellation can be retried.
      @switchbacks.epochs.delete(name)
    end

    # At most SWITCHBACK_RETAINED_PERIODS period indices per experiment; the
    # lowest one other than the period just installed is evicted.
    def retain_switchback_period(name, entry, period)
      epoch = (@switchbacks.epochs[name] ||= SwitchbackEpoch.new(entry.switchback.generation, []))
      return if period.nil? || epoch.periods.include?(period)

      epoch.periods.push(period).sort!
      return if epoch.periods.length <= SWITCHBACK_RETAINED_PERIODS

      evicted = epoch.periods[0] == period ? epoch.periods[1] : epoch.periods[0]
      @switchbacks.slots.delete("#{name}#{SWITCHBACK_KEY_SEPARATOR}#{evicted}")
      epoch.periods.delete(evicted)
    end

    def switchback_slots
      @switchbacks&.slots || {}
    end

    # Test seam: the cached slot of a switchback at the clock's current reading.
    def switchback_resolution_for_test(name)
      @assignment_mutex.synchronize do
        entry = experiment(name)
        period = entry.nil? || !entry.switchback ? nil : switchback_period(entry, now_millis)
        period.nil? ? @assignment_cache[name] : @switchbacks.slots["#{name}#{SWITCHBACK_KEY_SEPARATOR}#{period}"]
      end
    end

    # Collector IDs are integers; integral floats and canonical decimal text
    # are accepted too. Other text is ignored, even when identical on both sides.
    def holdout_id(id)
      case id
      when Integer then id
      when Float then id.to_i if id.finite? && id == id.floor
      when String then Integer(id, 10) if id.match?(/\A(?:0|-?[1-9]\d*)\z/)
      end
    end

    def set_data_failed(exception)
      @data_failed = exception
      @ready_error = exception
      @state = @failed_state = State.new(ContextData.new, {}, {}, {})
      @failed = true
    end

    def log_event(event, data)
      unless @event_logger.nil?
        @event_logger.handle_event(event, data)
      end
    rescue StandardError
      nil
    end

    def log_error(error)
      unless @event_logger.nil?
        @event_logger.handle_event(ContextEventLogger::EVENT_TYPE::ERROR, error.message)
      end
    rescue StandardError
      nil
    end

    def init_common(clock, config, data_provider, event_handler, event_logger,
                    variable_parser, audience_matcher, application = nil, environment = nil)
      @state = State.new(nil, {}, {}, {})
      @achievements = []
      @assignment_cache = {}
      @holdout_assignments = nil
      @assignment_mutex = Mutex.new
      @failed_marked = false
      @exposing = {}.compare_by_identity
      @exposure_condvar = ConditionVariable.new
      @switchbacks = nil
      # Declared here so every context has the same shape (an ivar added on a
      # first switchback publish would slow the reads of that context).
      @superseded_attributes = nil
      @switchback_reader = nil
      @switchback_readers = {}.compare_by_identity
      @switchback_guard = Mutex.new
      @assignments = {}
      @clock = clock.is_a?(String) ? Time.iso8601(clock) : clock
      @fixed_millis = nil
      @publish_delay = config.publish_delay
      @refresh_interval = config.refresh_interval
      @event_handler = event_handler
      @event_logger = !config.event_logger.nil? ? config.event_logger : event_logger
      @data_provider = data_provider
      @variable_parser = variable_parser
      @audience_matcher = audience_matcher
      @environment = environment
      @closed = false
      @sealing = 0
      @failed = false
      @ready_error = nil
      @sealed_by = nil
      @building_threads = {}

      # System attributes (application/environment names from the client
      # config) seed the audience evaluation map. The collector already
      # attaches both server-side, so they are never added to the publish
      # payload; empty values are skipped so a missing key stays absent.
      @system_attributes = {}
      @system_attributes["application"] = application if application.is_a?(String) && !application.empty?
      @system_attributes["environment"] = environment if environment.is_a?(String) && !environment.empty?

      @units = {}
      @attributes = []
      @overrides = {}
      @cassignments = {}
      @assigners = {}
      @hashed_units = {}
      @pending_count = 0
      @exposures = []
      @attrs_seq = 0
      @ready_mutex = Mutex.new
      @ready_condvar = ConditionVariable.new
      @queue_mutex = Mutex.new
      @publish_mutex = Mutex.new
      @deferred_mutex = Mutex.new
      @close_pending = false
      @close_requests = 0

      set_units(config.units) if config.units
      set_attributes(config.attributes) if config.attributes
      set_overrides(config.overrides) if config.overrides
      set_custom_assignments(config.custom_assignments) if config.custom_assignments
    end

    def initialize_async(clock, config, data_provider, event_handler, event_logger,
                         variable_parser, audience_matcher, application: nil, environment: nil)
      init_common(clock, config, data_provider, event_handler, event_logger,
                  variable_parser, audience_matcher, application, environment)
    end

    attr_accessor :clock,
                  :publish_delay,
                  :event_handler,
                  :event_logger,
                  :data_provider,
                  :variable_parser,
                  :audience_matcher,
                  :units,
                  :failed,
                  :data_lock,
                  :index,
                  :index_variables,
                  :context_lock,
                  :hashed_units,
                  :assigners,
                  :assignment_cache,
                  :event_lock,
                  :exposures,
                  :achievements,
                  :attributes,
                  :overrides,
                  :cassignments,
                  :closed,
                  :refreshing,
                  :ready_future,
                  :refresh_future
    attr_writer :data, :pending_count
end

class Assignment
  attr_accessor :id, :iteration, :full_on_variant, :name, :unit_type,
                :traffic_split, :variant, :assigned, :overridden, :eligible,
                :full_on, :custom, :audience_mismatch, :variables, :exposed, :attrs_seq,
                :rule_override, :rule_variant, :rule_missing_unit, :rule_key,
                :suppressed, :holdouts, :matched_holdouts, :holdout_assignments, :holdout_arm_count,
                :switchback, :serving, :switchback_silent, :custom_assignment, :switchback_key,
                :serving_read_at, :switchback_entry, :serving_units, :serving_attributes

  def initialize
    @variant = 0
    @iteration = 0
    @full_on_variant = 0
    @overridden = false
    @assigned = false
    @exposed = false
    @eligible = true
    @full_on = false
    @custom = false
    @audience_mismatch = false
    @rule_override = false
    @rule_missing_unit = false
    @attrs_seq = 0
    @holdouts = nil
    @matched_holdouts = nil
    @switchback = false
    @switchback_silent = false
    @switchback_key = nil
    # Private: set by the context on an assignment built from a failed load's
    # empty snapshot. Initialized so every assignment keeps one layout.
    @failed_snapshot = false
  end
end

class ExperimentVariables
  # switchback is nil, or the SwitchbackEntry of a switchback experiment.
  attr_accessor :data, :variables, :rules, :rule_key, :unconditional, :holdouts, :switchback

  # Every field is set up front so all instances share one object shape and
  # the cached read path's attribute reads stay monomorphic.
  def initialize
    @data = nil
    @variables = nil
    @rules = nil
    @rule_key = nil
    @unconditional = nil
    @holdouts = nil
    @switchback = nil
  end
end

class ContextCustomFieldValues
  attr_accessor :type, :value
end

class IllegalStateException < StandardError
end
