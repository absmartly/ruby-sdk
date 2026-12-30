# frozen_string_literal: true

require_relative "context_event_serializer"

class DefaultContextEventSerializer < ContextEventSerializer
  def serialize(event)
    req = fields(event)
    return nil if req.empty?

    req.to_json
  end

  TARGET_BYTES = 9 * 1024 * 1024
  MAX_BYTES = 10 * 1024 * 1024

  def each_batch(event, clock = nil)
    exposures = event.exposures || []
    goals = event.goals || []
    total = exposures.size + goals.size
    limit = [1, 9000 / [1, event.units.size].max].max
    batch_limit = limit
    metadata = event.dup
    metadata.exposures = metadata.goals = nil
    header = fields(metadata)
    published_at = header.delete(:publishedAt)
    prefix = header.to_json.chop

    encoded = []
    start = 0
    while start < total
      wire = prefix.dup
      if published_at
        metadata.published_at = [published_at, clock.call].max if clock
        wire << ',"publishedAt":' << metadata.published_at.to_s
      end
      base = wire.bytesize + 1
      return yield(event, true) if base >= MAX_BYTES

      finish = start
      bytes = base
      while finish < total && finish - start < batch_limit
        is_exposure = finish < exposures.size
        encoded[finish - start] ||= encode_at_request_depth(is_exposure ? exposure(exposures[finish]) : goal(goals[finish - exposures.size]))
        separator = finish == start || finish == exposures.size ? (is_exposure ? ',"exposures":[]' : ',"goals":[]') : ","
        size = bytes + separator.bytesize + encoded[finish - start].bytesize
        size -= 1 if finish == start && base == 2
        break if finish > start && size > TARGET_BYTES

        bytes = size
        finish += 1
      end
      batch = metadata.dup
      batch.exposures = exposures[start...finish] if start < exposures.size
      batch.goals = goals[[start - exposures.size, 0].max...(finish - exposures.size)] if finish > exposures.size
      wire << "," if base > 2
      if batch.goals
        wire << '"goals":[' << encoded[Array(batch.exposures).size, batch.goals.size].join(",") << "]"
        wire << "," if batch.exposures
      end
      wire << '"exposures":[' << encoded.first(batch.exposures.size).join(",") << "]" if batch.exposures
      wire << "}"
      case yield(batch, false, wire)
      when :split
        batch_limit = (finish - start + 1) / 2
        next
      when :reset
        batch_limit = limit
      when :grow
        batch_limit = [limit, batch_limit * 2].min
      end
      encoded.shift(finish - start)
      start = finish
    end
  end

  private
    def encode_at_request_depth(item)
      [[item]].to_json[2...-2]
    end

    def fields(event)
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

      req
    end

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
