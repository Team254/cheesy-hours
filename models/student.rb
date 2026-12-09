# Copyright 2013 Team 254. All Rights Reserved.
# @author pat@patfairbank.com (Patrick Fairbank)
#
# Represents a student on the team.

class Student < Sequel::Model
  unrestrict_primary_key
  one_to_many :lab_sessions
  one_to_many :suspensions, class: :StudentSuspension, order: :starts_at
  one_to_many :excused_sessions
  one_to_many :meeting_excusals, eager: :scheduled_build_day, order: :starts_at
  one_to_many :event_check_ins
  one_to_many :event_excusals
  many_to_many :events, join_table: :event_check_ins

  def self.get_by_id(id)
    # Try first by assuming id is the full 6-digit ID.
    student = Student[id]
    unless student
      # Try again assuming id is just the last 4 digits.
      student = Student.where(Sequel.function(:mod, :id, 10000) => id).first
    end
    return student
  end

  def counted_before_join_date?(utc_time)
    return false if join_date.nil? || utc_time.nil?
    utc_time.in_time_zone(USER_TIME_ZONE).to_date <= join_date
  end

  def countable_lab_sessions
    lab_sessions.reject do |session|
      session.time_out.nil? || session.excluded_from_total || counted_before_join_date?(session.time_in)
    end
  end

  def suspended_at?(time)
    suspensions.any? { |period| period.covers?(time) }
  end

  def suspended_seconds_between(first, last)
    suspensions.sum { |period| period.seconds_between(first, last) }
  end

  def credited_visit_seconds(visit)
    return 0 if !visit.time_out || visit.time_out <= visit.time_in || visit.excluded_from_total || counted_before_join_date?(visit.time_in)
    visit.time_out - visit.time_in - excused_seconds_between(visit.time_in, visit.time_out)
  end

  def excused_seconds_between(first, last)
    return suspended_seconds_between(first, last) if meeting_excusals.empty?
    intervals = suspensions.map { |period| [period.starts_at, period.ends_at || last] }
    intervals.concat(meeting_excusals.filter_map(&:interval))
    merged_overlaps(first, last, intervals).sum { |start, finish| finish - start }
  end

  def project_hours
    lab_sessions.sum { |visit| credited_visit_seconds(visit) } / 3600.0
  end

  def week_hours(week)
    lab_sessions.reject { |session| session.time_out.nil? || counted_before_join_date?(session.time_in) }.select do |session|
      session.time_in >= week[:start] && session.time_in < week[:end]
    end.inject(0) do |sum, session|
      sum + credited_visit_seconds(session) / 3600.0
    end
  end

  def total_sessions_attended
    countable_lab_sessions.count do |visit|
      visit.time_out == visit.time_in ? !suspended_at?(visit.time_in) : credited_visit_seconds(visit).positive?
    end
  end

  def project_seconds_between(starts_at, ends_at, visits = countable_lab_sessions)
    intervals = visits.map { |visit| [visit.time_in, visit.time_out] }
    merged_overlaps(starts_at, ends_at, intervals).sum do |first, last|
      last - first - excused_seconds_between(first, last)
    end
  end

  def attended_timed_build?(starts_at, ends_at, current_time = Time.now.utc)
    current_time >= ends_at && project_seconds_between(starts_at, ends_at) * 3 >= (ends_at - starts_at) * 2
  end

  private

  def merged_overlaps(first, last, intervals)
    overlaps = intervals.filter_map do |start, finish|
      start = [start, first].max
      finish = [finish, last].min
      [start, finish] if start < finish
    end
    overlaps.sort_by(&:first).each_with_object([]) do |interval, merged|
      if merged.empty? || interval.first > merged.last.last
        merged << interval
      else
        merged.last[1] = [merged.last.last, interval.last].max
      end
    end
  end
end
