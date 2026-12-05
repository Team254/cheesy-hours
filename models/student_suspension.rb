class StudentSuspension < Sequel::Model
  many_to_one :student

  def covers?(time)
    starts_at <= time && (ends_at.nil? || time < ends_at)
  end

  def seconds_between(first, last)
    finish = ends_at ? [ends_at, last].min : last
    [finish - [starts_at, first].max, 0].max
  end
end
