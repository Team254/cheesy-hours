require "minitest/autorun"
require "active_support"
require_relative "../constants"
require_relative "../attendance"

class AttendancePolicyTest < Minitest::Test
  def test_station_cutover_uses_pacific_midnight
    refute Attendance.active?(Time.utc(2026, 12, 7, 7, 59, 59))
    assert Attendance.active?(Time.utc(2026, 12, 7, 8))
  end

  def test_leadership_matches_members_roles
    %w[STUDENT_LEADER STUDENT_ADMIN].each { |role| assert Attendance.leadership_role?(role) }
    %w[STUDENT STUDENT_EDITOR SCOUTING_LEAD MENTOR].each { |role| refute Attendance.leadership_role?(role) }
    assert Attendance.mentor_role?("MENTOR")
    assert Attendance.mentor_role?("MENTOR_ADMIN")
    refute Attendance.mentor_role?("STUDENT_ADMIN")
  end

  def test_missed_checkout_preserves_confirmed_time_and_excuses_suspended_time
    first = Time.utc(2026, 12, 8, 0)
    build = Struct.new(:date, :starts_at, :ends_at, :optional).new(Date.new(2026, 12, 7), first, first + 10800, false)
    visit = Struct.new(:missed_checkout, :time_out, :seconds)
    visits = [visit.new(false, first + 3600, 3600), visit.new(true, nil, 0)]
    student = Object.new
    def student.join_date = nil
    def student.excused_sessions = []
    def student.suspended_seconds_between(first, last) = 1800
    def student.project_seconds_between(first, last, visits) = visits.sum(&:seconds)
    def student.credited_visit_seconds(visit) = visit.seconds

    day = Attendance.day(student, build, visits, [visits.first], first + 86400)
    assert_equal "Missed checkout", day[:status]
    assert_equal 3600, day[:project]
    assert_equal 5400, day[:missed]
    build.optional = true
    optional = Attendance.day(student, build, visits, [visits.first], first + 86400)
    assert_equal 3600, optional[:project]
    assert_equal 0, optional[:missed]
  end
end
