require "active_support/time"

module Attendance
  SIGN_IN_BUFFER = 10.minutes
  SIGN_OUT_BUFFER = 10.minutes
  CUTOVER = Time.find_zone!("America/Los_Angeles").local(2026, 12, 7).utc.freeze
  LEADERSHIP_ROLES = %w[STUDENT_LEADER STUDENT_ADMIN].freeze
  MENTOR_ROLES = %w[MENTOR MENTOR_ADMIN].freeze

  def self.active?(now = Time.now.utc)
    now >= CUTOVER
  end

  def self.leadership_role?(role)
    LEADERSHIP_ROLES.include?(role)
  end

  def self.mentor_role?(role)
    MENTOR_ROLES.include?(role)
  end

  def self.sync_roster_roles!(members, program)
    raise "Members roster unavailable for #{program}" if members.nil? || members.empty?
    roles = {}
    members.each do |member|
      id = Integer(member.bcp_id.to_s, 10)
      raise "Invalid Members roster for #{program}" if id <= 0 || roles.key?(id) || member.program != program || member.role.to_s.empty?
      roles[id] = leadership_role?(member.role)
    end
    DB.transaction do
      roles.group_by { |_id, leader| leader }.each do |leader, rows|
        DB[:students].where(id: rows.map(&:first)).update(leader: leader)
      end
      DB[:students].exclude(id: roles.keys).update(leader: nil)
    end
  end

  class SemesterReport
    attr_reader :builds

    def initialize(first, last)
      @first = first
      @last = last
      dates = [first.to_s, last.to_s, 0]
      @builds = DB.fetch(BUILD_DAYS_RANGE_QUERY, *dates).map do |row|
        ScheduledBuildDay.new(date: row[:build_date], optional: row[:optional],
                              starts_at: row[:starts_at], ends_at: row[:ends_at])
      end
      if meetings?
        # Use the original calendar query for the historical meeting-credit decision.
        @meetings = DB.fetch(CALENDAR_BUILD_INFO_RANGE_QUERY, *dates).all.to_h do |row|
          [[row[:student_id], row[:build_date]], meeting_credit(row)]
        end
      end
    end

    def meetings?
      @first < Date.new(2027, 1, 1)
    end

    def hours?
      @first >= Date.new(2026, 8, 1)
    end

    def students
      first = @first.in_time_zone(USER_TIME_ZONE).utc
      finish = (@last + 1).in_time_zone(USER_TIME_ZONE).utc
      visits = proc do |ds|
        ds.where { time_in < finish }.where(Sequel.|(Sequel[:time_in] >= first, Sequel[:time_out] > first))
      end
      Student.eager(:suspensions, :excused_sessions, :meeting_excusals, lab_sessions: visits)
    end

    def days_for(student)
      arrivals = Hash.new { |table, date| table[date] = [] }
      overlaps = Hash.new { |table, date| table[date] = [] }
      student.lab_sessions.each do |visit|
        date = visit.time_in.in_time_zone(USER_TIME_ZONE).to_date
        arrivals[date.iso8601] << visit
        next unless visit.time_out && !visit.excluded_from_total && !student.counted_before_join_date?(visit.time_in)
        last = [visit.time_out.in_time_zone(USER_TIME_ZONE).to_date, @last].min
        ([date, @first].max..last).each { |d| overlaps[d.iso8601] << visit }
      end
      @builds.map do |build|
        date = build.date.iso8601
        day = Attendance.day(student, build, arrivals[date], overlaps[date])
        if meetings?
          day[:meeting] = if day[:suspension_overlap] && !day[:before_join]
                            "Excused"
                          else
                            @meetings.fetch([student.id, build.date])
                          end
        end
        day[:optional] = build.optional
        day
      end
    end

    private

    def meeting_credit(row)
      return "N/A" if row[:not_yet_joined] == 1
      return "Pending" if row[:finalized] == 0
      return "Credited" if row[:attended] == 1
      return "Optional" if row[:required] == 0
      return "Excused" if row[:excused] == 1
      "Missed"
    end
  end

  module_function

  def leader_signed_in?(student_id, now: Time.now.utc, lock: false)
    midnight = now.in_time_zone(USER_TIME_ZONE).beginning_of_day.utc
    visits = LabSession.open_visits.where(student_id: student_id, time_in: midnight..now)
    visits = visits.for_update if lock
    !visits.get(:id).nil?
  end

  def checkable_visits(now)
    return LabSession.open_visits unless active?(now)
    midnight = now.in_time_zone(USER_TIME_ZONE).beginning_of_day.utc
    LabSession.open_visits.where(Sequel.|(Sequel[:time_in] < CUTOVER, Sequel[:time_in] >= midnight))
  end

  def expire_open_visits(now = Time.now.utc)
    midnight = now.in_time_zone(USER_TIME_ZONE).beginning_of_day.utc
    return unless midnight > CUTOVER
    LabSession.open_visits.where(time_in: CUTOVER...midnight).update(missed_checkout: true, excluded_from_total: true)
  end

  def allowance(student, semester)
    return if student.leader.nil? || !%w[fall spring].include?(semester)
    base = student.leader ? 10 : 15
    base + (semester == "spring" && CheesyHours::Config.program == "FRC" ? 5 : 0)
  end

  def hours(seconds)
    (seconds / 3600.0).round(2)
  end

  def color(status)
    {"Present" => "#278438", "Partial" => "#bd6700", "Optional" => "#8d6200",
     "Missed checkout" => "#596575", "Absent" => "#c00000", "Excused" => "#927000"}.fetch(status, "#647189")
  end

  def missed_hours_end(first, last, closed_visits)
    last_checkout = closed_visits.filter_map do |visit|
      visit.time_out if visit.time_in < last && visit.time_out > [first, visit.time_in].max
    end.max
    return last_checkout if last_checkout && (last - SIGN_OUT_BUFFER...last).cover?(last_checkout)
    last
  end

  def day(student, build, visits, closed_visits, now = Time.now.utc)
    missed_checkout = visits.any?(&:missed_checkout)
    open = visits.any? { |visit| visit.time_out.nil? && !visit.missed_checkout }
    before_join = student.join_date && build.date <= student.join_date
    excused = student.excused_sessions.any? { |excusal| excusal.date == build.date }
    timed = build.starts_at && build.ends_at
    first = timed ? build.starts_at : build.date.in_time_zone(USER_TIME_ZONE)
    last = timed ? build.ends_at : first.tomorrow
    suspended = student.suspended_seconds_between(first, last)
    excused_seconds = timed ? student.excused_seconds_between(first, last) : suspended
    fully_excused = excused_seconds.positive? && (!timed || excused_seconds >= last - first)
    pending = open || (timed ? build.ends_at > now : build.date > now.in_time_zone(USER_TIME_ZONE).to_date)
    pending = false if fully_excused
    scheduled = timed ? (last - first - excused_seconds).to_i : 0
    credit = timed ? student.project_seconds_between(build.starts_at, build.ends_at, closed_visits) : 0
    project = visits.sum { |visit| student.credited_visit_seconds(visit) }
    missed = 0
    if timed && !excused && !fully_excused && !before_join && !pending && !build.optional
      counted_from = [first + SIGN_IN_BUFFER, last].min
      counted_until = [missed_hours_end(first, last, closed_visits), counted_from].max
      required = counted_until - counted_from - student.excused_seconds_between(counted_from, counted_until)
      missed = [required - student.project_seconds_between(counted_from, counted_until, closed_visits), 0].max
    end
    status = if before_join then "N/A"
             elsif fully_excused then "Excused"
             elsif missed_checkout then "Missed checkout"
             elsif open then "Signed in"
             elsif pending then (!timed || now < build.starts_at ? "Scheduled" : "In progress")
             elsif excused && !build.optional then "Excused"
             elsif build.optional then "Optional"
             elsif !timed then "Time needed"
             elsif credit.zero? then "Absent"
             elsif missed.zero? then "Present"
             else "Partial"
             end
    {date: build.date, visits: visits, scheduled: scheduled, credit: credit, project: project,
     missed: missed, status: status, pending: pending, excused: excused, before_join: before_join,
     suspension_overlap: suspended.positive?, fully_excused: fully_excused,
     excused_seconds: timed ? excused_seconds : nil,
     missing_schedule: !timed && !excused && !fully_excused && !before_join && !build.optional && !pending}
  end

  def totals(days)
    total = {missed: days.sum { |d| d[:missed] }, project: days.sum { |d| d[:project] },
             missing_schedules: days.count { |d| d[:missing_schedule] }}
    meetings = days.reject { |day| day[:optional] || %w[N/A Pending].include?(day[:meeting]) }
    missed_runs = meetings.chunk { |day| day[:meeting] == "Missed" }.select(&:first).map { |_, run| run.size }
    total.merge(missed_meetings: missed_runs.sum, longest_streak: missed_runs.max || 0,
                attended: days.count { |day| day[:meeting] == "Credited" },
                required_attended: meetings.count { |day| day[:meeting] == "Credited" })
  end
end
