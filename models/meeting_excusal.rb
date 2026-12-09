class MeetingExcusal < Sequel::Model
  many_to_one :scheduled_build_day, key: :date, primary_key: :date

  def interval
    build = scheduled_build_day
    return unless build&.starts_at && build.ends_at
    [[starts_at, build.starts_at].max, [ends_at, build.ends_at].min]
  end
end
