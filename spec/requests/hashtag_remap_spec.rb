# frozen_string_literal: true

RSpec.describe "Remapping hashtags after a rename" do
  fab!(:admin)
  fab!(:member) { Fabricate(:user, trust_level: TrustLevel[1], refresh_auto_groups: true) }
  fab!(:public_category, :category)
  fab!(:restricted_group, :group)
  fab!(:restricted_category) do
    Fabricate(:private_category, group: restricted_group, name: "Project X", slug: "project-x")
  end

  before { SiteSetting.tagging_enabled = true }

  it "does not leak a renamed private category slug into a public post" do
    public_post =
      create_post(
        user: member,
        category: public_category,
        raw: "Guessing #project-x and #project-x::category.",
      )

    restricted_category.update!(slug: "q4-layoffs-secret")
    Jobs::RemapHashtag.new.execute(
      remaps: [{ type: "category", id: restricted_category.id, old_ref: "project-x" }],
    )

    expect(public_post.reload.raw).to eq("Guessing #project-x and #project-x::category.")
  end

  it "rewrites a renamed private category inside a topic belonging to that restricted category" do
    private_post =
      create_post(user: admin, category: restricted_category, raw: "Tracking #project-x here.")

    restricted_category.update!(slug: "q4-layoffs-secret")
    Jobs::RemapHashtag.new.execute(
      remaps: [{ type: "category", id: restricted_category.id, old_ref: "project-x" }],
    )

    expect(private_post.reload.raw).to eq("Tracking #q4-layoffs-secret here.")
    expect(private_post.cooked).to include(%{data-id="#{restricted_category.id}"})
  end

  it "does not rewrite unrelated unresolved suffixed references" do
    hidden_tag = Fabricate(:tag, name: "internal-code")
    Fabricate(:tag_group, permissions: { "staff" => 1 }, tags: [hidden_tag])
    public_post =
      create_post(user: member, category: public_category, raw: "Mentions #internal-code::tag.")

    hidden_tag.update!(name: "renamed-secret")
    Jobs::RemapHashtag.new.execute(
      remaps: [{ type: "tag", id: hidden_tag.id, old_ref: "internal-code" }],
    )

    expect(public_post.reload.raw).to eq("Mentions #internal-code::tag.")
  end

  it "disambiguates bare tag renames using destination audience rather than system user visibility" do
    tag = Fabricate(:tag, name: "roadmap")
    public_post =
      create_post(user: member, category: public_category, raw: "See #roadmap for updates.")

    Fabricate(:private_category, group: restricted_group, name: "Launch", slug: "launch")
    tag.update!(name: "launch")
    Jobs::RemapHashtag.new.execute(remaps: [{ type: "tag", id: tag.id, old_ref: "roadmap" }])

    expect(public_post.reload.raw).to eq("See #launch for updates.")
  end

  it "enqueues tag renames between distinct Unicode case-folded names like fussball and fußball" do
    tag = Fabricate(:tag, name: "fussball")
    post = create_post(user: member, category: public_category, raw: "Watch #fussball.")

    expect_enqueued_with(
      job: :remap_hashtag,
      args: {
        remaps: [{ type: "tag", id: tag.id, old_ref: "fussball" }],
      },
    ) { tag.update!(name: "fußball") }

    Jobs::RemapHashtag.new.execute(remaps: [{ type: "tag", id: tag.id, old_ref: "fussball" }])
    expect(post.reload.raw).to eq("Watch #fußball.")
  end

  it "does not rewrite originally unresolved child tokens during a parent category rename batch" do
    parent = Fabricate(:category, slug: "parent-open", name: "Parent Open")
    private_child =
      Fabricate(
        :private_category,
        group: restricted_group,
        parent_category: parent,
        slug: "secret-child",
        name: "Secret Child",
      )
    public_post =
      create_post(
        user: member,
        category: public_category,
        raw: "Check #parent-open and #parent-open:secret-child.",
      )

    parent.update!(slug: "parent-renamed")
    Jobs::RemapHashtag.new.execute(
      remaps: [
        { type: "category", id: parent.id, old_ref: "parent-open" },
        { type: "category", id: private_child.id, old_ref: "parent-open:secret-child" },
      ],
    )

    expect(public_post.reload.raw).to eq("Check #parent-renamed and #parent-open:secret-child.")
  end
end
