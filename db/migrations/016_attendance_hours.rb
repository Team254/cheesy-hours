Sequel.migration do
  change do
    alter_table(:students) { add_column :leader, TrueClass }
    alter_table(:lab_sessions) do
      add_column :signed_in_by, String
      add_column :missed_checkout, TrueClass, default: false, null: false
      add_index [:time_out, :missed_checkout, :time_in], name: :open_lab_visits
    end
  end
end
