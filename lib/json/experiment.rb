# frozen_string_literal: true

require_relative "../string"
require_relative "../type_utils"
require_relative "experiment_application"
require_relative "experiment_variant"
require_relative "custom_field_value"

class Experiment
  attr_accessor :id, :name, :unit_type, :iteration, :seed_hi, :seed_lo, :split,
                :traffic_seed_hi, :traffic_seed_lo, :traffic_split, :full_on_variant,
                :applications, :variants, :audience_strict, :audience, :custom_field_values,
                :assignment_rules, :holdout_ids, :holdout_type,
                :randomization_type, :switchback_clusters, :switchback_cluster_values,
                :switchback_start_at, :switchback_period_ms, :switchback_carryover_duration_ms,
                :switchback_burn_in_duration_ms, :switchback_burn_out_duration_ms,
                :switchback_design_type, :switchback_estimand

  ALLOWED_KEYS = %i[
    id name unitType unit_type iteration seedHi seed_hi seedLo seed_lo split
    trafficSeedHi traffic_seed_hi trafficSeedLo traffic_seed_lo trafficSplit traffic_split
    fullOnVariant full_on_variant applications variants audienceStrict audience_strict
    audience customFieldValues custom_field_values assignmentRules assignment_rules
    holdoutIds holdout_ids holdoutType holdout_type
    randomizationType randomization_type switchbackClusters switchback_clusters
    switchbackClusterValues switchback_cluster_values switchbackStartAt switchback_start_at
    switchbackPeriodMs switchback_period_ms switchbackCarryoverDurationMs switchback_carryover_duration_ms
    switchbackBurnInDurationMs switchback_burn_in_duration_ms switchbackBurnOutDurationMs
    switchback_burn_out_duration_ms switchbackDesignType switchback_design_type
    switchbackEstimand switchback_estimand
  ].freeze

  def initialize(args = {})
    args.each do |name, value|
      key_sym = name.to_sym
      key_str = Absmartly::TypeUtils.underscore(name.to_s)

      next unless ALLOWED_KEYS.include?(key_sym) || ALLOWED_KEYS.include?(key_str.to_sym)

      if key_str == "applications"
        @applications = assign_to_klass(ExperimentApplication, value)
      elsif key_str == "variants"
        @variants = assign_to_klass(ExperimentVariant, value)
      elsif key_str == "custom_field_values"
        if value != nil
          @custom_field_values = assign_to_klass(CustomFieldValue, value)
        end
      else
        self.instance_variable_set("@#{key_str}", value)
      end
    end
    @audience_strict ||= false
    self
  end

  NESTED_FIELDS = {
    ExperimentApplication => %w[name],
    ExperimentVariant => %w[name config],
    CustomFieldValue => %w[name value type]
  }.freeze

  def assign_to_klass(klass, arr)
    arr.map do |item|
      next if item.nil?
      next item if item.is_a?(klass)

      klass.new(*NESTED_FIELDS.fetch(klass).map { |field| item.key?(field.to_sym) ? item[field.to_sym] : item[field] })
    end.compact
  end

  def ==(o)
    return true if self.object_id == o.object_id
    return false if o.nil? || self.class != o.class

    that = o
    @id == that.id && @iteration == that.iteration && @seed_hi == that.seed_hi && @seed_lo == that.seed_lo &&
      @traffic_seed_hi == that.traffic_seed_hi && @traffic_seed_lo == that.traffic_seed_lo &&
      @full_on_variant == that.full_on_variant && @name == that.name &&
      @unit_type == that.unit_type && @split == that.split &&
      @traffic_split == that.traffic_split && @applications == that.applications &&
      @variants == that.variants && @audience_strict == that.audience_strict &&
      @audience == that.audience && @custom_field_values == that.custom_field_values &&
      @assignment_rules == that.assignment_rules &&
      holdout_ids == that.holdout_ids && holdout_type == that.holdout_type &&
      switchback_fields == that.switchback_fields
  end

  # The switchback fields, compared in order: switchbackClusters order is
  # semantic, so two maps with the same entries in another order differ.
  def switchback_fields
    [randomization_type, Experiment.ordered_clusters(switchback_clusters), switchback_cluster_values,
     switchback_start_at, switchback_period_ms, switchback_carryover_duration_ms,
     switchback_burn_in_duration_ms, switchback_burn_out_duration_ms, switchback_design_type,
     switchback_estimand]
  end

  # A cluster map as its ordered [type, path] pairs, with Symbol and String
  # unit type names alike.
  def self.ordered_clusters(clusters)
    clusters.is_a?(Hash) ? clusters.map { |type, path| [type.to_s, path] } : clusters
  end

  def hash_code
    {
      id: @id,
      name: @name,
      unit_type: @unit_type,
      iteration: @iteration,
      seed_hi: @seed_hi,
      seed_lo: @seed_lo,
      traffic_seed_hi: @traffic_seed_hi,
      traffic_seed_lo: @traffic_seed_lo,
      full_on_variant: @full_on_variant,
      audience_strict: @audience_strict,
      audience: @audience,
      custom_field_values: @custom_field_values,
      assignment_rules: @assignment_rules
    }
  end

  def to_s
    "ContextExperiment{" +
      "id= #{@id}"+
      ", name='#{@name}'" +
      ", unitType='#{@unit_type}'" +
      ", iteration=#{@iteration}" +
      ", seedHi=#{@seed_hi}" +
      ", seedLo=#{@seed_lo}" +
      ", split=#{@split.join}" +
      ", trafficSeedHi=#{@traffic_seed_hi}" +
      ", trafficSeedLo=#{@traffic_seed_lo}" +
      ", trafficSplit=#{@traffic_split.join}" +
      ", fullOnVariant=#{@full_on_variant}" +
      ", applications=#{@applications.join}" +
      ", variants=#{@variants.join}" +
      ", audienceStrict=#{@audience_strict}" +
      ", audience='#{@audience}'" +
      ", custom_field_values='#{@custom_field_values}'" +
      ", assignment_rules='#{@assignment_rules}'" +
      "}"
  end
end
