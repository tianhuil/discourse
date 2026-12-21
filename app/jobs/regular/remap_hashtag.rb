# frozen_string_literal: true

module Jobs
  class RemapHashtag < ::Jobs::Base
    sidekiq_options queue: "low"
    cluster_concurrency 1

    def execute(args)
      claims_by_record = {}
      remaps = Array(args[:remaps]).map(&:symbolize_keys)
      pending_ref_counts = Hash.new(0)

      remaps.each { |remap| remap_keys(remap).each { |key| pending_ref_counts[key] += 1 } }

      remaps.each do |remap|
        remap_keys(remap).each do |key|
          if pending_ref_counts[key] <= 1
            pending_ref_counts.delete(key)
          else
            pending_ref_counts[key] -= 1
          end
        end

        counts =
          HashtagRemapper.remap!(
            type: remap[:type],
            id: remap[:id],
            old_ref: remap[:old_ref],
            claims_by_record:,
            retain_claims_for: pending_ref_counts,
          )
        next if counts.blank?

        Rails.logger.warn("Remapped #{remap[:type]} hashtag ##{remap[:old_ref]}: #{counts.to_json}")
      rescue => error
        Discourse.warn_exception(
          error,
          message: "Failed to remap #{remap[:type]} hashtag ##{remap[:old_ref]}",
        )
      end
    end

    private

    def remap_keys(remap)
      old_ref = remap[:old_ref].to_s
      return [] if old_ref.blank?

      bare = old_ref.valid_encoding? ? old_ref.downcase(:fold) : old_ref
      type = remap[:type].to_s
      return [bare] if type.blank?

      suffixed = "#{old_ref}::#{type}"
      [bare, suffixed.valid_encoding? ? suffixed.downcase(:fold) : suffixed]
    end
  end
end
