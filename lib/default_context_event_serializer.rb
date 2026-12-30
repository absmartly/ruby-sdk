# frozen_string_literal: true

require_relative "context_event_serializer"

class DefaultContextEventSerializer < ContextEventSerializer
  def serialize(event)
    units = event.units.nil? ? [] : event.units.map do |unit|
      {
        type: unit.type,
        uid: unit.uid,
      }
    end
    req = {}
    unless units.empty?
      req = {
        publishedAt: event.published_at,
        units: units,
        hashed: event.hashed
      }
    end

    req[:goals] = event.goals.map { |x| goal(x) } unless event.goals.nil?
    req[:exposures] = event.exposures.filter_map { |x| exposure(x) unless x.id.nil? } unless event.exposures.nil?

    req[:attributes] = event.attributes.map do |x|
      {
        name: x.name,
        value: x.value,
        setAt: x.set_at,
      }
    end unless event.attributes.nil?

    return nil if req.empty?

    req.to_json
  end

  TARGET_BYTES = 9 * 1024 * 1024
  MAX_BYTES = 10 * 1024 * 1024

  def each_batch(event)
    exposures = event.exposures || []
    goals = event.goals || []
    total = exposures.size + goals.size
    limit = [1, 9000 / [1, event.units.size].max].max
    batch_limit = limit
    metadata = event.dup
    metadata.exposures = metadata.goals = nil
    base = (serialize(metadata) || "{}").bytesize
    return yield(event, true) if base >= MAX_BYTES

    start = 0
    while start < total
      finish = start
      bytes = base
      while finish < total && finish - start < batch_limit
        is_exposure = finish < exposures.size
        item = is_exposure ? exposure(exposures[finish]) : goal(goals[finish - exposures.size])
        prefix = finish == start || finish == exposures.size ? (is_exposure ? ',"exposures":[]' : ',"goals":[]') : ","
        bytes += prefix.bytesize + item.to_json.bytesize
        break if finish > start && bytes > TARGET_BYTES

        finish += 1
      end
      batch = metadata.dup
      batch.exposures = exposures[start...finish] if start < exposures.size
      batch.goals = goals[[start - exposures.size, 0].max...(finish - exposures.size)] if finish > exposures.size
      case yield(batch)
      when :split
        batch_limit = (finish - start + 1) / 2
        next
      when :reset
        batch_limit = limit
      when :grow
        batch_limit = [limit, batch_limit * 2].min
      end
      start = finish
    end
  end

  private
    def goal(x)
      {
        name: x.name,
        achievedAt: x.achieved_at,
        properties: x.properties,
      }
    end

    def exposure(x)
      {
        id: x.id,
        name: x.name,
        unit: x.unit,
        exposedAt: x.exposed_at.to_i,
        variant: x.variant,
        assigned: x.assigned,
        eligible: x.eligible,
        overridden: x.overridden,
        fullOn: x.full_on,
        custom: x.custom,
        audienceMismatch: x.audience_mismatch,
        ruleOverride: x.rule_override
      }
    end
end
