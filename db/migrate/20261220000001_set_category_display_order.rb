# Fruits, Ghee, Oils, Dals & Pulses first; every other category follows in its
# existing (id) order. Admins can re-tune later via Category "Display Order".
class SetCategoryDisplayOrder < ActiveRecord::Migration[8.0]
  PRIORITY = [
    "Fruits",
    "Ghee",
    "Oils Cold Pressed",
    "Dals and Pulses"
  ].freeze

  def up
    rows = select_rows("SELECT id, name FROM categories ORDER BY id")
    lookup = ->(name) { rows.find { |_, n| n.to_s.strip.casecmp?(name) } }

    first = PRIORITY.filter_map { |name| lookup.(name) }
    ordered = first + (rows - first)

    ordered.each_with_index do |(id, _), idx|
      execute "UPDATE categories SET display_order = #{idx + 1} WHERE id = #{id.to_i}"
    end

    # Product/category API responses are cached for 10 min; drop them now.
    if defined?(MobileApiCache)
      MobileApiCache.bust_categories!
      MobileApiCache.bust_products!
    end
  end

  def down
    execute "UPDATE categories SET display_order = 0"
  end
end
