Sequel.migration do
  change do
    create_table(:student_suspensions) do
      primary_key :id
      Integer :student_id, null: false
      DateTime :starts_at, null: false
      DateTime :ends_at
      index [:student_id, :starts_at]
    end
  end
end
