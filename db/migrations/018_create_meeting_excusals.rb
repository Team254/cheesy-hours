Sequel.migration do
  change do
    create_table(:meeting_excusals) do
      primary_key :id
      Integer :student_id, null: false
      foreign_key :date, :scheduled_build_days, type: Date, key: :date, null: false, on_delete: :cascade
      DateTime :starts_at, null: false
      DateTime :ends_at, null: false
      unique [:student_id, :date, :starts_at, :ends_at]
    end
    alter_table(:lab_sessions) do
      add_index [:student_id, :time_out, :missed_checkout, :time_in], name: :student_open_visits
    end
  end
end
