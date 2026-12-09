require "minitest/autorun"
require "active_support"
require "sequel"
require_relative "../constants"
require_relative "../attendance"

# Exercise the production models with in-memory association fixtures.
Sequel.mock(columns: %i[id join_date date starts_at ends_at])
require_relative "../models/student"
require_relative "../models/student_suspension"
require_relative "../models/meeting_excusal"

class AttendancePolicyTest < Minitest::Test
  Build = Struct.new(:date, :starts_at, :ends_at, :optional)
  Visit = Struct.new(:time_in, :time_out, :missed_checkout, :excluded_from_total)

  def setup
    @first = Time.utc(2026, 12, 8, 0)
    @build = Build.new(Date.new(2026, 12, 7), @first, @first + 3.hours, false)
    @student = Student.load(id: 1, join_date: nil)
    @student.associations.merge!(lab_sessions: [], suspensions: [], excused_sessions: [], meeting_excusals: [])
  end

  def visit(start_minute, end_minute)
    @student.lab_sessions << Visit.new(@first + start_minute.minutes, @first + end_minute.minutes, false, false)
  end

  def excuse(start_minute, end_minute)
    period = MeetingExcusal.load(starts_at: @first + start_minute.minutes, ends_at: @first + end_minute.minutes)
    period.associations[:scheduled_build_day] = @build
    @student.meeting_excusals << period
  end

  def day
    Attendance.day(@student, @build, @student.lab_sessions, @student.countable_lab_sessions, @first + 1.day)
  end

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
    visit(0, 60)
    @student.lab_sessions << Visit.new(@first + 2.hours, nil, true, true)
    @student.suspensions << StudentSuspension.load(starts_at: @first + 90.minutes, ends_at: @first + 120.minutes)
    assert_equal "Missed checkout", day[:status]
    assert_equal 3600, day[:project]
    assert_equal 5400, day[:missed]
    @build.optional = true
    assert_equal 3600, day[:project]
    assert_equal 0, day[:missed]
  end

  def test_sign_out_buffer_includes_exactly_ten_minutes_early
    assert_equal 170.minutes, day[:missed]
    visit(5, 170)
    assert_equal 165.minutes, day[:project]
    assert_equal 0, day[:missed]
    assert_equal "Present", day[:status]
    @student.lab_sessions.last.time_out -= 1.second
    assert_equal 10.minutes + 1.second, day[:missed]
  end

  def test_final_checkout_waives_only_the_trailing_absence
    visit(20, 171)
    visit(175, 177)
    excuse(176, 178)
    assert_equal 14.minutes, day[:missed]
    assert_equal 152.minutes, day[:project]
    assert_equal "Partial", day[:status]
    visit(179, 185)
    assert_equal 15.minutes, day[:missed]
  end

  def test_unrelated_and_excluded_visits_do_not_grant_a_sign_out_buffer
    visit(0, 120)
    visit(150, 175)
    @student.lab_sessions.last.excluded_from_total = true
    visit(185, 190)
    assert_equal 60.minutes, day[:missed]
  end

  def test_overlapping_buffers_do_not_create_project_hours
    @build.ends_at = @first + 15.minutes
    visit(1, 8)
    assert_equal 0, day[:missed]
    assert_equal 7.minutes, day[:project]
  end

  def test_short_build
    @build.ends_at = @first + 6.minutes
    assert_equal 0, day[:missed]
    assert_equal 0, day[:project]
    assert_equal "Absent", day[:status]
  end

  def test_excused_time_overlapping_visits_buffer_and_suspension
    visit(-10, 50)
    visit(100, 190)
    excuse(0, 20)
    excuse(40, 70)
    excuse(60, 80)
    @student.suspensions << StudentSuspension.load(starts_at: @first + 70.minutes, ends_at: @first + 90.minutes)
    assert_equal 70.minutes, day[:excused_seconds]
    assert_equal 10.minutes, day[:missed]
    assert_equal 120.minutes, day[:project]
    assert_equal 2, @student.project_hours
    @build.optional = true
    assert_equal 0, day[:missed]
    assert_equal 120.minutes, day[:project]
  end

  def test_rescheduled_build_limits_a_meeting_excusal
    excuse(30, 120)
    @build.ends_at = @first + 60.minutes
    visit(0, 120)
    assert_equal 30.minutes, day[:excused_seconds]
    assert_equal 90.minutes, day[:project]
    assert_equal 0, day[:missed]
  end

  def test_excusing_entire_interval_pauses_both_balances
    visit(0, 180)
    excuse(0, 180)
    assert_equal "Excused", day[:status]
    assert_equal 0, day[:project]
    assert_equal 0, day[:missed]
  end
end
