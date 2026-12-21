# frozen_string_literal: true

class HashtagRemapper
  DEFAULT_CONTEXT = "topic-composer"

  def self.stores
    [
      PostStore,
      PostLocalizationStore,
      UserProfileStore,
      GroupStore,
      TagDescriptionStore,
      TagLocalizationStore,
      SiteSettingLocalizationStore,
      CategoryLocalizationStore,
    ] | DiscoursePluginRegistry.hashtag_content_stores.to_a
  end

  def self.same_ref?(a, b, type: nil)
    return false if a.blank? || b.blank? || !a.valid_encoding? || !b.valid_encoding?

    if type == "channel"
      a == b
    elsif type == "category" && SiteSetting.slug_generation_method != "encoded"
      a.casecmp?(b)
    else
      a.downcase == b.downcase
    end
  end

  def self.enqueue(remaps)
    usable =
      remaps.reject do |remap|
        current = HashtagAutocompleteService.ref_for(remap[:type], remap[:id])
        current.present? && same_ref?(remap[:old_ref], current, type: remap[:type])
      end
    return if usable.blank?

    DB.after_commit { Jobs.enqueue(:remap_hashtag, remaps: usable) }
  end

  def self.remap!(type:, id:, old_ref:, claims_by_record: nil, retain_claims_for: nil)
    return if type.blank? || id.blank? || !HashtagRewriter.usable_ref?(old_ref)

    new_ref = HashtagAutocompleteService.ref_for(type, id)
    return if new_ref.blank? || same_ref?(old_ref, new_ref, type:)
    return if !HashtagRewriter.usable_ref?(new_ref)

    new(type:, record_id: id, old_ref:, new_ref:, claims_by_record:, retain_claims_for:).remap!
  end

  def initialize(
    type:,
    record_id:,
    old_ref:,
    new_ref:,
    claims_by_record: nil,
    retain_claims_for: nil
  )
    @type = type
    @record_id = record_id.to_s
    @old_ref = old_ref
    @new_ref = new_ref
    @new_suffixed = "#{new_ref}::#{type}"
    @claims_by_record = claims_by_record
    @retain_claims_for = retain_claims_for
    @bare_new_refs = {}
    @resolves_when_cooking = {}
  end

  def remap!
    self
      .class
      .stores
      .to_h { |store| [store.key, remap_store(store)] }
      .reject { |_, counts| counts.empty? }
  end

  private

  attr_reader :type,
              :record_id,
              :old_ref,
              :new_ref,
              :new_suffixed,
              :claims_by_record,
              :retain_claims_for

  def remap_store(store)
    return {} if !store.cooked?

    counts = Hash.new(0)

    store
      .candidates(old_ref)
      .find_each do |record|
        counts[:scanned] += 1
        counts[:rewritten] += 1 if rewrite_record(store, record)
      rescue => error
        counts[:failed] += 1
        Discourse.warn_exception(
          error,
          message:
            "Failed to remap #{type} hashtag ##{old_ref} to ##{new_ref} in #{store.key} #{record.id}",
        )
      end

    counts
  end

  def rewrite_record(store, record)
    raw = store.raw(record)
    return false if raw.blank?

    cook_options = store.cook_options(record)
    cooking_scope = cooking_scope_for(cook_options)
    return false if !resolves_when_cooking?(cooking_scope)

    claims = claims_for(store, record, raw)
    rewrite_bare = ref_belongs_to_record?(claims, old_ref)
    rewrite_suffixed = suffixed_ref_belongs_to_record?(claims, rewrite_bare:)
    return false if !rewrite_bare && !rewrite_suffixed

    new_raw =
      HashtagRewriter
        .new(raw, cook_options)
        .rewrite do |ref|
          next new_suffixed if rewrite_suffixed && same_suffixed_ref?(ref)
          next bare_new_ref(store, cooking_scope) if rewrite_bare && same_ref?(ref, old_ref)
        end

    return false if new_raw == raw
    return false if store.raw(record.reload) != raw

    store.write!(record, new_raw)
    retain_claims(store, record.id, new_raw, claims)
    true
  end

  def cooking_scope_for(cook_options)
    cook_options[:hashtag_audience].presence || HashtagAudience.for_cook_options(cook_options) ||
      cook_options[:hashtag_user_ids].presence || cook_options[:user_id]
  end

  def resolves_when_cooking?(cooking_scope)
    @resolves_when_cooking.fetch(cooking_scope) do
      found = PrettyText::Helpers.hashtag_lookup(new_ref, cooking_scope, [type])
      @resolves_when_cooking[cooking_scope] = found.present? && points_at_record?(found)
    end
  end

  def claims_for(store, record, raw)
    if claims_by_record
      cached = claims_by_record[[store, record.id]]
      return cached[:claims] if cached && cached[:raw_digest] == Digest::SHA256.hexdigest(raw)
    end

    extract_claims(store.cooked(record))
  end

  def retain_claims(store, id, new_raw, claims)
    return if !claims_by_record

    key = [store, id]
    if retain_claims_for.blank?
      claims_by_record.delete(key)
      return
    end

    filtered_cooked =
      claims[:cooked].select do |anchor|
        anchor[:ref] && retain_claims_for.include?(claim_key(anchor[:ref]))
      end
    filtered_raw_refs =
      claims[:raw_refs].select { |ref| retain_claims_for.include?(claim_key(ref)) }.to_set

    if filtered_cooked.empty? && filtered_raw_refs.empty?
      claims_by_record.delete(key)
    else
      claims_by_record[key] = {
        raw_digest: Digest::SHA256.hexdigest(new_raw),
        claims: {
          cooked: filtered_cooked,
          raw_refs: filtered_raw_refs,
        },
      }
    end
  end

  def extract_claims(html)
    return { cooked: [], raw_refs: Set.new } if html.blank?

    doc = Nokogiri::HTML5.fragment(html)
    cooked =
      doc
        .css("a.hashtag-cooked")
        .map do |anchor|
          {
            type: anchor["data-type"],
            id: anchor["data-id"],
            ref: anchor["data-ref"] || anchor["data-slug"],
          }
        end
    raw_refs =
      doc.css("span.hashtag-raw").filter_map { |span| span.text.delete_prefix("#").presence }.to_set

    { cooked:, raw_refs: }
  end

  def ref_belongs_to_record?(claims, ref)
    return false if claims[:raw_refs].any? { |raw_ref| same_ref?(raw_ref, ref) }

    owned = claims[:cooked].select { |anchor| same_ref?(anchor[:ref], ref) }
    owned.any? && owned.all? { |anchor| points_at_record?(anchor) }
  end

  def suffixed_ref_belongs_to_record?(claims, rewrite_bare:)
    return false if claims[:raw_refs].any? { |raw_ref| same_suffixed_ref?(raw_ref) }

    exact_suffixed = claims[:cooked].select { |anchor| same_suffixed_ref?(anchor[:ref]) }
    return exact_suffixed.all? { |anchor| points_at_record?(anchor) } if exact_suffixed.any?

    return true if rewrite_bare

    legacy_typed =
      claims[:cooked].select { |anchor| anchor[:type] == type && same_ref?(anchor[:ref], old_ref) }
    legacy_typed.any? && legacy_typed.all? { |anchor| points_at_record?(anchor) }
  end

  def same_ref?(a, b)
    self.class.same_ref?(a, b, type:)
  end

  def same_suffixed_ref?(ref)
    return false if ref.blank? || !ref.end_with?("::#{type}")

    same_ref?(ref.delete_suffix("::#{type}"), old_ref)
  end

  def claim_key(ref)
    ref.valid_encoding? ? ref.downcase(:fold) : ref
  end

  def bare_new_ref(store, cooking_scope)
    context = store.hashtag_context || DEFAULT_CONTEXT
    key = [context, cooking_scope]

    @bare_new_refs.fetch(key) do
      found =
        PrettyText::Helpers.hashtag_lookup(
          new_ref,
          cooking_scope,
          HashtagAutocompleteService.ordered_types_for_context(context),
        )

      @bare_new_refs[key] = found && points_at_record?(found) ? new_ref : new_suffixed
    end
  end

  def points_at_record?(anchor)
    anchor[:type] == type && anchor[:id].to_s == record_id
  end
end
