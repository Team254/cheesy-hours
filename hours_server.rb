# Copyright 2013 Team 254. All Rights Reserved.
# @author pat@patfairbank.com (Patrick Fairbank)
#
# The main class of the hours web server.

require "active_support"
require "active_support/time"
require "cgi"
require_relative "hours_config"
require_relative "sms_webhook"
require_relative "attendance"
require "csv"
require "digest"
require "pathological"
require "securerandom"
require "sinatra/base"
require "json"
require "ostruct"

require "models"
require "constants"
require "queries"

module CheesyHours
  class Server < Sinatra::Base
    set :sms_webhook, SmsWebhook.new

    RESET_ACTIVITY_TABLES = {
      :lab_sessions => ["Lab sessions", :time_in, :datetime],
      :excused_sessions => ["Excusals", :date, :date],
      :meeting_excusals => ["Partial meeting excusals", :date, :date],
      :optional_builds => ["Optional builds", :date, :date],
      :scheduled_build_days => ["Scheduled builds", :date, :date],
      :build_schedule_batch_entries => ["Schedule batch entries", :date, :date],
      :events => ["Events", :date, :date]
    }.freeze
    DevUser = Struct.new(:name_display, :bcp_id) do
      def role = "MENTOR"
      def status = "CURRENT"
      def has_permission?(_permission)
        true
      end
    end
    
    rack_session_secret_var = {
      "FRC" => "CHEESY_HOURS_RACK_SESSION_SECRET",
      "FTC" => "FTC_HOURS_RACK_SESSION_SECRET"
    }.fetch(Config.program)

    rack_session_secret = ENV.fetch(rack_session_secret_var) do
      raise KeyError, "Rack session secret is required in production." if ENV["RACK_ENV"] == "production"
      SecureRandom.hex(128)
    end

    use Rack::Session::Cookie, :key => "rack.session", :expire_after => 3600, :secrets => rack_session_secret

    helpers do
      def user_time_zone
        @user_time_zone ||= ActiveSupport::TimeZone[USER_TIME_ZONE]
      end

      def parse_user_time(value)
        value = value.to_s
        raise ArgumentError, "Missing time" if value.strip.empty?
        time = user_time_zone.parse(value)
        raise ArgumentError, "Invalid time" if time.nil?
        time.utc
      end

      def halt_if_before_join_date(student, *utc_times)
        return if student.nil? || student.join_date.nil?
        return unless utc_times.compact.any? { |time| student.counted_before_join_date?(time) }
        halt(400, "That date is on or before #{student.first_name} #{student.last_name}'s join date " \
                  "(#{student.join_date}). Correct the join date in Members instead.")
      end

      def halt_if_build_date_before_join_date(student, build_date)
        return if student.nil? || student.join_date.nil? || build_date.nil?
        return if build_date > student.join_date
        halt(400, "That date is on or before #{student.first_name} #{student.last_name}'s join date " \
                  "(#{student.join_date}). Correct the join date in Members instead.")
      end

      def safe_referrer(fallback = "/")
        ref = params[:referrer].to_s.gsub("\\", "/")
        ref.start_with?("/") && !ref.start_with?("//") ? ref : fallback
      end

      def parse_build_date(value)
        Date.iso8601(value.to_s)
      rescue Date::Error
        halt(400, "Invalid date.")
      end

      def parse_build_hour(value)
        Integer(value.to_s, 10)
      rescue ArgumentError
        halt(400, "Invalid build hour.")
      end

      def build_time_on(build_date, hour)
        user_time_zone.local(build_date.year, build_date.month, build_date.day, hour).utc
      end

      def parse_reset_cutoff(value)
        Date.iso8601(value.to_s)
      rescue Date::Error
        halt(400, "Invalid reset cutoff date.")
      end

      def reset_cutoff_time(cutoff_date)
        user_time_zone.local(cutoff_date.year, cutoff_date.month, cutoff_date.day).utc
      end

      def reset_activity_datasets(cutoff_date)
        cutoff_time = reset_cutoff_time(cutoff_date)
        RESET_ACTIVITY_TABLES.each_with_object({}) do |(table, (_label, column, type)), datasets|
          cutoff = type == :datetime ? cutoff_time : cutoff_date
          datasets[table] = DB[table].where(Sequel[column] < cutoff)
        end
      end

      def reset_activity_preview(cutoff_date)
        cutoff_time = reset_cutoff_time(cutoff_date)
        datasets = reset_activity_datasets(cutoff_date)
        candidate_batch_ids = datasets[:build_schedule_batch_entries]
                              .exclude(:batch_id => nil)
                              .select_map(:batch_id)
                              .uniq
        remaining_batch_ids = DB[:build_schedule_batch_entries]
                              .where(Sequel[:date] >= cutoff_date)
                              .exclude(:batch_id => nil)
                              .select_map(:batch_id)
                              .uniq
        batch_ids_to_delete = candidate_batch_ids - remaining_batch_ids
        batch_delete_count = batch_ids_to_delete.empty? ? 0 : DB[:build_schedule_batches].where(:id => batch_ids_to_delete).count
        rows = RESET_ACTIVITY_TABLES.map do |table, (label, _column, _type)|
          delete_count = datasets[table].count
          remaining_count = DB[table].count - delete_count
          {
            :table => table,
            :label => label,
            :delete_count => delete_count,
            :remaining_count => remaining_count
          }
        end
        remaining_batch_count = DB[:build_schedule_batches].count - batch_delete_count
        rows << {
          :table => :build_schedule_batches,
          :label => "Schedule batches",
          :delete_count => batch_delete_count,
          :remaining_count => remaining_batch_count
        }
        project_seconds = LabSession.where { time_in < cutoff_time }.exclude(time_out: nil)
                                    .eager(student: [:suspensions, :meeting_excusals]).all.sum do |visit|
          visit.student ? visit.student.credited_visit_seconds(visit) : 0
        end
        crossing_sessions = DB[:lab_sessions]
                            .where(Sequel[:time_in] < cutoff_time)
                            .where(Sequel.|({ :time_out => nil, :missed_checkout => false }, Sequel[:time_out] > cutoff_time))
                            .count
        {
          :cutoff_date => cutoff_date,
          :cutoff_time => cutoff_time,
          :datasets => datasets,
          :batch_ids_to_delete => batch_ids_to_delete,
          :rows => rows,
          :project_hours => project_seconds / 3600.0,
          :crossing_sessions => crossing_sessions
        }
      end

      def reset_preview_signature(preview)
        {
          "cutoff_date" => preview[:cutoff_date].iso8601,
          "delete_counts" => preview[:rows].each_with_object({}) do |row, counts|
            counts[row[:table].to_s] = row[:delete_count]
          end,
          "delete_fingerprints" => preview[:datasets].each_with_object({}) do |(table, dataset), fingerprints|
            fingerprints[table.to_s] = Digest::SHA256.hexdigest(dataset.select_map(:id).sort.join(","))
          end.merge(
            "build_schedule_batches" => Digest::SHA256.hexdigest(preview[:batch_ids_to_delete].sort.join(","))
          ),
          "crossing_sessions" => preview[:crossing_sessions]
        }
      end

      def parse_members_join_date(members_student)
        raw = members_student.join_date
        return nil if raw.nil? || raw.to_s.strip.empty?
        Date.iso8601(raw.to_s)
      rescue Date::Error
        halt(409, "Members returned a student with an invalid join date.")
      end

      def reindex_students_program
        CheesyHours::Config.program
      rescue CheesyHours::Config::NoValueFoundError
        nil
      end

      def reindex_students_preview
        program = reindex_students_program
        members_students = CheesyCommon::Auth.find_users_with_permission("HOURS_SIGN_IN", program: program).map do |student|
          name = Array(student.name)
          {
            :id => Integer(student.bcp_id.to_s, 10),
            :first_name => name[1].to_s,
            :last_name => name[0].to_s,
            :join_date => parse_members_join_date(student), :leader => Attendance.leadership_role?(student.role)
          }
        rescue ArgumentError
          halt(409, "Members returned a student with an invalid ID.")
        end
        duplicate_ids = members_students.group_by { |student| student[:id] }
                                        .select { |_id, students| students.length > 1 }
                                        .keys
        halt(409, "Members returned duplicate student IDs: #{duplicate_ids.sort.join(', ')}.") unless duplicate_ids.empty?
        if members_students.any? { |student| student[:first_name].empty? || student[:last_name].empty? }
          halt(409, "Members returned a student with a missing first or last name.")
        end

        members_students.sort_by! { |student| student[:id] }
        database_students = Student.order(:id).all.map do |student|
          { :id => student.id, :first_name => student.first_name, :last_name => student.last_name,
            :join_date => student.join_date, :leader => student.leader }
        end
        members_by_id = members_students.each_with_object({}) { |student, rows| rows[student[:id]] = student }
        database_by_id = database_students.each_with_object({}) { |student, rows| rows[student[:id]] = student }
        added_students = (members_by_id.keys - database_by_id.keys).sort.map { |id| members_by_id[id] }
        removed_students = (database_by_id.keys - members_by_id.keys).sort.map { |id| database_by_id[id] }
        updated_students = (members_by_id.keys & database_by_id.keys).sort.each_with_object([]) do |id, updates|
          members_student = members_by_id[id]
          database_student = database_by_id[id]
          next if members_student[:first_name] == database_student[:first_name] &&
                  members_student[:last_name] == database_student[:last_name] &&
                  members_student[:join_date] == database_student[:join_date] &&
                  members_student[:leader] == database_student[:leader]

          updates << { :current => database_student, :replacement => members_student }
        end

        {
          :program => program,
          :members_students => members_students,
          :database_students => database_students,
          :added_students => added_students,
          :updated_students => updated_students,
          :removed_students => removed_students,
          :unchanged_count => members_students.length - added_students.length - updated_students.length,
          :blocked => members_students.empty?
        }
      end

      def student_roster_fingerprint(students)
        Digest::SHA256.hexdigest(JSON.generate(students.map do |student|
          [student[:id], student[:first_name], student[:last_name], student[:join_date].to_s, student[:leader]]
        end))
      end

      def reindex_students_preview_signature(preview)
        {
          "program" => preview[:program].to_s,
          "members_count" => preview[:members_students].length,
          "database_count" => preview[:database_students].length,
          "members_fingerprint" => student_roster_fingerprint(preview[:members_students]),
          "database_fingerprint" => student_roster_fingerprint(preview[:database_students])
        }
      end

      def require_event_admin
        halt(403, "Insufficient permissions.") unless @user && @user.has_permission?("ATTENDANCE_ADMIN")
      end

      def event_from_params
        event_id = Integer(params[:id].to_s, 10)
        event = Event[event_id]
        halt(404, "Event not found.") if event.nil?
        event
      rescue ArgumentError
        halt(400, "Invalid event.")
      end

      def event_attendance_counts(events, students)
        attended = Hash.new(0)
        excused = Hash.new(0)
        events.each do |event|
          check_ins = event.event_check_ins.to_h { |record| [record.student_id, record] }
          manual_excusals = event.event_excusals.map(&:student_id).to_set
          students.each do |student|
            check_in = check_ins[student.id]
            if event.excused_by_suspension?(student, check_in)
              excused[student.id] += 1
            elsif check_in
              attended[student.id] += 1
            elsif manual_excusals.include?(student.id)
              excused[student.id] += 1
            end
          end
        end
        [attended, excused]
      end

      def parse_excusal_date_range
        start_date = parse_build_date(params[:date])
        end_date = parse_build_date(params[:end_date])
        halt(400, "The end date is before the start date.") if end_date < start_date
        [start_date, end_date]
      end

      def unexcused_required_build_dates(student, start_date, end_date)
        excused_dates = ExcusedSession.where(:student_id => student.id, :date => start_date..end_date).select_map(:date).to_set
        required_build_dates = DB.fetch(BUILD_DAYS_RANGE_QUERY, start_date.to_s, end_date.to_s, 1).map { |row| row[:build_date] }
        required_build_dates.reject do |build_date|
          excused_dates.include?(build_date) || (student.join_date && build_date <= student.join_date)
        end
      end
    end
    # Enforce authentication for all non-public routes.
    before do
      Attendance.expire_open_visits if Attendance.active?
      if ENV["DISABLE_AUTH"] == "1"
        dev_bcp_id = (ENV["HOURS_BYPASS_BCP_ID"] || "900001").to_i
        @user = DevUser.new("Dev User", dev_bcp_id)
        session[:user] = @user
      elsif ENV["HOURS_BYPASS_AUTH"] == "1"
        # Local dev bypass for Team 254 SSO.
        dev_bcp_id = (ENV["HOURS_BYPASS_BCP_ID"] || "900001").to_i
        @user = CheesyCommon::User.new(
          "role" => "MENTOR", "status" => "CURRENT",
          "name_display" => "Dev User",
          "bcp_id" => dev_bcp_id,
          "permissions" => ["HOURS_SIGN_IN", "HOURS_VIEW", "HOURS_EDIT", "HOURS_DELETE", "HOURS_VIEW_REPORT", "ATTENDANCE_ADMIN", "DATABASE_ADMIN"]
        )
        session[:user] = @user
      else
        @user = CheesyCommon::Auth.get_user(request)
        if @user.nil?
          session[:user] = nil
          unless ["/", "/sms", "/signout_automatic"].include?(request.path)
            redirect "#{CheesyHours::Config.members_url}?site=#{CheesyHours::Config.site_name}&path=#{request.path}"
          end
        else
          session[:user] = @user
        end
      end
    end

    get "/logout" do
      session[:user] = nil
      redirect "#{CheesyHours::Config.members_url}/logout"
    end

    helpers do
      def may_manage_suspensions?
        Attendance.active? && @user && @user.status == "CURRENT" && Attendance.mentor_role?(@user.role)
      end

      def require_visit_access(student, lock: false)
        halt(403, "Attendance station access required.") if Attendance.active? && (!student || !may_operate?(student, lock: lock))
      end

      def may_manage_meeting_excusals?
        may_manage_suspensions? || (@user && @user.status == "CURRENT" &&
          @user.has_permission?("ATTENDANCE_ADMIN") && @user.program == Config.program)
      end

      def verify_profile_token
        token = session[:attendance_token]
        halt(403, "Refresh the page and try again.") unless token && Rack::Utils.secure_compare(token, params[:token].to_s)
      end

      def change_suspension
        halt(403, "Mentor access required.") unless may_manage_suspensions?
        verify_profile_token
        DB.transaction do
          student = Student.where(id: params[:id]).for_update.first
          halt(404, "Student not found.") unless student
          current = StudentSuspension.where(student_id: student.id, ends_at: nil).for_update.first
          yield student, current
        end
        redirect "/students/#{Integer(params[:id])}"
      end

      def may_operate?(student = nil, lock: false)
        return false unless @user && @user.status == "CURRENT"
        return true if may_manage_suspensions?
        return false unless Attendance.leadership_role?(@user.role) && @user.program == Config.program
        return false unless @user.has_permission?("HOURS_SIGN_IN")
        return false if student && (student.leader != false || @user.bcp_id.to_s == student.id.to_s)
        return Attendance.leader_signed_in?(@user.bcp_id, lock: true) if lock
        return @leader_signed_in unless @leader_signed_in.nil?
        @leader_signed_in = Attendance.leader_signed_in?(@user.bcp_id)
      end
    end

    get "/" do
      @signed_in_sessions = LabSession.open_visits
      @open_events = Event.open_on(user_time_zone.now.to_date).eager(:event_check_ins).all
      erb :index
    end

    post "/event_check_in" do
      event_id = Integer(params[:event_id].to_s, 10)
      event = Event[event_id]
      halt(400, "Invalid event.") if event.nil? || !event.open_on?(user_time_zone.now.to_date)

      submitted_code = Integer(params[:code].to_s, 10)
      halt(400, "Incorrect event code.") unless submitted_code == event.check_in_code

      student = Student[@user.bcp_id]
      halt(400, "Your Members account is not on the Hours roster.") if student.nil?
      halt(409, "Student is already checked in.") unless EventCheckIn.where(:event_id => event.id, :student_id => student.id).empty?

      EventCheckIn.create(:event_id => event.id, :student_id => student.id, :checked_in_at => Time.now.utc)
      redirect "/"
    rescue ArgumentError
      halt(400, "Event ID and code must be numbers.")
    rescue Sequel::UniqueConstraintViolation
      halt(409, "Student is already checked in.")
    end

    get "/events" do
      require_event_admin
      @events = Event.eager(:event_check_ins, :event_excusals).order(Sequel.desc(:date), Sequel.desc(:id)).all
      @student_count = Student.count
      @attendance_students = Student.eager(:suspensions).order(:last_name, :first_name).all
      today = user_time_zone.now.to_date
      reportable_events = @events.select { |event| event.date < today || (event.date == today && !event.open?) }
      @attended_event_counts_by_student_id, @excused_event_counts_by_student_id = event_attendance_counts(reportable_events, @attendance_students)
      @reportable_event_count = reportable_events.length
      erb :events
    end

    post "/events" do
      require_event_admin
      title = params[:title].to_s.strip
      halt(400, "Event title is required.") if title.empty?
      halt(400, "Event title is too long.") if title.length > 255
      event_date = parse_build_date(params[:date])
      halt(400, "Event date cannot be before today.") if event_date < user_time_zone.now.to_date
      event = Event.create(
        :title => title,
        :date => event_date,
        :check_in_code => SecureRandom.random_number(900) + 100,
        :created_by_bcp_id => @user.bcp_id,
        :created_by_name => @user.name_display
      )
      redirect "/events/#{event.id}"
    end

    get "/events/report.csv" do
      require_event_admin
      content_type "text/csv"
      rows = [["Last Name", "First Name", "Student ID", "Events Attended", "Events Excused", "Events Missed"]]
      today = user_time_zone.now.to_date
      events = Event.eager(:event_check_ins, :event_excusals).all.select { |event| event.date < today || (event.date == today && !event.open?) }
      students = Student.eager(:suspensions).order(:last_name, :first_name).all
      attended_counts, excused_counts = event_attendance_counts(events, students)
      students.each do |student|
        attended_count = attended_counts[student.id]
        excused_count = excused_counts[student.id]
        rows << [student.last_name, student.first_name, student.id, attended_count, excused_count,
                 events.length - attended_count - excused_count]
      end
      CSV.generate { |csv| rows.each { |row| csv << row } }
    end

    get "/events/:id/delete" do
      require_event_admin
      @event = event_from_params
      @referrer = request.referrer
      erb :delete_event
    end

    post "/events/:id/delete" do
      require_event_admin
      event = event_from_params
      event.delete
      redirect safe_referrer("/events")
    end

    get "/events/:id" do
      require_event_admin
      @event = event_from_params
      @students = Student.eager(:suspensions).order(:last_name, :first_name).all
      @check_ins_by_student_id = @event.event_check_ins.each_with_object({}) do |check_in, check_ins|
        check_ins[check_in.student_id] = check_in
      end
      @excused_student_ids = @event.event_excusals.map(&:student_id).to_set
      @suspension_excused_ids = @students.select { |student| @event.excused_by_suspension?(student, @check_ins_by_student_id[student.id]) }.map(&:id).to_set
      erb :event
    end

    post "/events/:id/excusals" do
      require_event_admin
      event = event_from_params
      student = Student[params[:student_id]]
      halt(400, "Invalid student.") if student.nil?
      EventExcusal.find_or_create(:event_id => event.id, :student_id => student.id)
      redirect "/events/#{event.id}"
    rescue Sequel::UniqueConstraintViolation
      redirect "/events/#{event.id}"
    end

    post "/events/:id/excusals/:student_id/delete" do
      require_event_admin
      event = event_from_params
      EventExcusal.where(:event_id => event.id, :student_id => params[:student_id]).delete
      redirect "/events/#{event.id}"
    end

    post "/events/:id/close" do
      require_event_admin
      event = event_from_params
      halt(409, "Event is already closed.") unless event.open?
      event.update(:closed_at => Time.now.utc)
      redirect "/events/#{event.id}"
    end

    get "/lookup" do
      halt 403 unless Attendance.active? && may_operate?
      value = params[:student_id].to_s.strip
      selected_id = value[/\((\d{6})\)\z/, 1]
      if selected_id || value.match?(/\A(?:\d{4}|\d{6})\z/)
        @target = Student.get_by_id((selected_id || value).to_i)
      elsif !value.empty?
        tokens = value.downcase.split
        matches = Student.all.select do |student|
          parts = [student.first_name, student.last_name].map(&:downcase)
          tokens.all? { |token| parts.any? { |part| part.start_with?(token) } }
        end
        @target = matches.first if matches.one?
      end
      @signed_in_sessions = LabSession.open_visits
      @open_events = Event.open_on(user_time_zone.now.to_date).eager(:event_check_ins).all
      @lookup_error = "Choose a matching name or enter a student ID." unless @target
      @visit = LabSession.open_visits.where(student_id: @target.id).first if @target
      erb :index
    end

    post "/signin" do
      return legacy_signin unless Attendance.active?
      halt 403 unless may_operate?
      require_lab_network
      student = Student.get_by_id(params[:student_id])
      halt 400, "Unknown student." unless student
      halt 403, "A mentor must handle leader attendance." unless may_operate?(student)
      DB.transaction do
        student = Student.where(id: student.id).for_update.first
        require_visit_access(student, lock: true)
        halt 409, "Student is already signed in." unless LabSession.open_visits.where(student_id: student.id).empty?
        halt_if_before_join_date(student, Time.now.utc)
        date = user_time_zone.now.to_date
        build = ScheduledBuildDay.first(date: date)
        halt 400, "Schedule a build with a start and end time for today before signing in." unless build&.starts_at && build.ends_at
        student.add_lab_session(time_in: Time.now.utc, signed_in_by: @user.name_display)
      end
      redirect "/"
    end

    def require_lab_network
      # Restrict sign-ins to the lab's IP address ranges.
      ip_whitelist = CheesyHours::Config.signin_ip_whitelist
      real_ip = request.env["HTTP_X_REAL_IP"].to_s
      if !ip_whitelist.empty? && (real_ip.empty? || ip_whitelist.none? { |ip| real_ip.start_with?(ip) })
        halt(400, "Invalid IP address. Must sign in from the Robotics Lab.")
      end
    end

    def legacy_signin
      halt(403, "Insufficient permissions. If you're a student, please sign in on Events.") unless @user.has_permission?("HOURS_SIGN_IN")

      @student = Student.get_by_id(params[:student_id])
      halt(400, "Invalid student.") if @student.nil?

      require_lab_network

      # Check for existing open lab sessions.
      unless LabSession.where(:student_id => @student.id, :time_out => nil).empty?
        halt(400, "An open lab session already exists for student #{@student.id}.")
      end
      halt_if_before_join_date(@student, Time.now.utc)
      @student.add_lab_session(:time_in => Time.now.utc)

      # Add an optional build to the database if necessary.
      # (If today is not mandatory and the optional build is not in the database)
      currentUserTime = user_time_zone.now
      if !REQUIRED_BUILD_DAYS.include?(currentUserTime.strftime("%A")) &&
          OptionalBuild.where(:date => currentUserTime.strftime("%Y-%m-%d")).empty? &&
          ScheduledBuildDay.where(:date => currentUserTime.strftime("%Y-%m-%d")).empty?
        OptionalBuild.create(:date => currentUserTime.strftime("%Y-%m-%d"))
      end

      redirect "/"
    end

    get "/leader_board" do
      erb :leader_board
    end

    get "/calendar" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_VIEW")
      session[:attendance_token] ||= SecureRandom.hex(32) if may_manage_meeting_excusals?
      today = user_time_zone.now.to_date
      requested_semester = params[:semester].to_s.downcase
      @semester = %w[fall spring summer].include?(requested_semester) ? requested_semester : case today.month
                                                                                            when 1..5 then "spring"
                                                                                            when 6..7 then "summer"
                                                                                            else "fall"
                                                                                            end
      requested_year = params[:year].to_i
      @semester_year = requested_year > 0 ? requested_year : today.year
      @hide_optional = ["1", "true", "on"].include?(params[:hide_optional].to_s)

      case @semester
      when "fall"
        @semester_start = Date.new(@semester_year, 8, 1)
        @semester_end = Date.new(@semester_year, 12, 31)
      when "spring"
        @semester_start = Date.new(@semester_year, 1, 1)
        @semester_end = Date.new(@semester_year, 5, 31)
      else
        @semester_start = Date.new(@semester_year, 6, 1)
        @semester_end = Date.new(@semester_year, 7, 31)
      end
      erb :calendar
    end

    get "/at_risk_students" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")

      today = user_time_zone.now.to_date
      requested_semester = params[:semester].to_s.downcase
      @semester = %w[fall spring summer].include?(requested_semester) ? requested_semester : case today.month
                                                                                            when 1..5 then "spring"
                                                                                            when 6..7 then "summer"
                                                                                            else "fall"
                                                                                            end
      requested_year = params[:year].to_i
      @semester_year = requested_year > 0 ? requested_year : today.year

      case @semester
      when "fall"
        @semester_start = Date.new(@semester_year, 8, 1)
        @semester_end = Date.new(@semester_year, 12, 31)
      when "spring"
        @semester_start = Date.new(@semester_year, 1, 1)
        @semester_end = Date.new(@semester_year, 5, 31)
      else
        @semester_start = Date.new(@semester_year, 6, 1)
        @semester_end = Date.new(@semester_year, 7, 31)
      end

      @report = Attendance::SemesterReport.new(@semester_start, @semester_end)
      @at_risk_students = @report.students.all.filter_map do |student|
        total = Attendance.totals(@report.days_for(student))
        if @report.hours?
          next if total[:missed].zero? && total[:missing_schedules].zero? && (!@report.meetings? || total[:missed_meetings].zero?)
        else
          next if total[:missed_meetings] < 3
        end
        [student, total, Attendance.allowance(student, @semester)]
      end.sort_by do |student, total, limit|
        [@report.hours? ? limit.to_i * 3600 - total[:missed] : -total[:missed_meetings], student.last_name]
      end
      erb :at_risk_students
    end

    get "/optionalize_past_offdays" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @referrer = request.referrer
      erb :optionalize_past_offdays
    end

    post "/optionalize_past_offdays" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")

      DB.fetch BUILD_DAYS_QUERY do |row|
        if !REQUIRED_BUILD_DAYS.include?(row[:build_date].strftime("%A"))
          OptionalBuild.create(:date => row[:build_date]) rescue nil
        end
      end

      redirect safe_referrer
    end

    get "/build_schedule" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")

      today = user_time_zone.now.to_date
      @upcoming_builds = ScheduledBuildDay.where(Sequel[:date] >= today).order(:date).all
      @edit_date = params[:date].to_s.empty? ? nil : parse_build_date(params[:date])
      @edit_build = @edit_date.nil? ? nil : ScheduledBuildDay.where(:date => @edit_date).first
      @edit_optional = @edit_build ? @edit_build.optional : ["1", "true"].include?(params[:optional].to_s)
      @schedule_batches = DB[:build_schedule_batches].order(Sequel.desc(:created_at)).all
      batch_ids = @schedule_batches.map { |batch| batch[:id] }
      @schedule_batch_entries = if batch_ids.empty?
                                  {}
                                else
                                  DB[:build_schedule_batch_entries].where(:batch_id => batch_ids).order(:date).all.group_by { |entry| entry[:batch_id] }
                                end
      erb :build_schedule
    end

    post "/build_schedule" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")

      start_hour = parse_build_hour(params[:start_hour])
      end_hour = parse_build_hour(params[:end_hour])
      halt(400, "Build start must be a full hour from midnight through 10 PM.") unless (0..22).include?(start_hour)
      halt(400, "Build end must be a full hour from 1 AM through 11 PM.") unless (1..23).include?(end_hour)
      halt(400, "Build end must be after build start.") unless end_hour > start_hour

      build_dates = if params[:schedule_mode] == "repeating"
                      range_start = parse_build_date(params[:range_start])
                      range_end = parse_build_date(params[:range_end])
                      halt(400, "Schedule end must not precede its start.") if range_end < range_start
                      halt(400, "Schedule range cannot exceed two years.") if (range_end - range_start).to_i > 730
                      weekdays = Array(params[:weekdays]).map { |weekday| Integer(weekday, 10) rescue -1 }.uniq
                      halt(400, "Select at least one weekday.") if weekdays.empty? || weekdays.any? { |weekday| !(0..6).include?(weekday) }
                      (range_start..range_end).select { |date| weekdays.include?(date.wday) }
                    else
                      [parse_build_date(params[:date])]
                    end
      halt(400, "No build dates matched this schedule.") if build_dates.empty?

      optional = ["1", "true"].include?(params[:optional].to_s)
      replace_existing = params[:replace_existing] == "1"
      created_count = 0
      updated_count = 0
      skipped_count = 0
      batch_id = nil

      DB.transaction do
        if params[:schedule_mode] == "repeating"
          batch_id = DB[:build_schedule_batches].insert(
            :created_at => Time.now.utc,
            :created_by_bcp_id => @user.bcp_id,
            :created_by_name => @user.name_display
          )
        end

        build_dates.each do |build_date|
          starts_at = build_time_on(build_date, start_hour)
          ends_at = build_time_on(build_date, end_hour)
          scheduled_build = ScheduledBuildDay.where(:date => build_date).first

          if scheduled_build && !replace_existing
            skipped_count += 1
            next
          end

          previous_values = if scheduled_build
                              {
                                :previously_existed => true,
                                :previous_optional => scheduled_build.optional,
                                :previous_starts_at => scheduled_build.starts_at,
                                :previous_ends_at => scheduled_build.ends_at,
                                :previous_schedule_batch_id => scheduled_build.schedule_batch_id
                              }
                            else
                              {
                                :previously_existed => false,
                                :previous_optional => nil,
                                :previous_starts_at => nil,
                                :previous_ends_at => nil,
                                :previous_schedule_batch_id => nil
                              }
                            end
          previous_optional_build = !OptionalBuild.where(:date => build_date).empty?

          if scheduled_build
            scheduled_build.update(:optional => optional, :starts_at => starts_at, :ends_at => ends_at, :schedule_batch_id => batch_id)
            updated_count += 1
          else
            ScheduledBuildDay.dataset.insert(
              :date => build_date,
              :optional => optional,
              :starts_at => starts_at,
              :ends_at => ends_at,
              :schedule_batch_id => batch_id
            )
            created_count += 1
          end

          if batch_id
            DB[:build_schedule_batch_entries].insert(
              previous_values.merge(
                :batch_id => batch_id,
                :date => build_date,
                :previous_optional_build => previous_optional_build,
                :scheduled_optional => optional,
                :scheduled_starts_at => starts_at,
                :scheduled_ends_at => ends_at
              )
            )
          end
          OptionalBuild.where(:date => build_date).delete
        end

        if batch_id && created_count + updated_count == 0
          DB[:build_schedule_batches].where(:id => batch_id).delete
          batch_id = nil
        end
      end

      redirect "/build_schedule?created=#{created_count}&updated=#{updated_count}&skipped=#{skipped_count}&batch_id=#{batch_id}"
    end

    post "/build_schedule/:date/delete" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")

      scheduled_build = ScheduledBuildDay.where(:date => parse_build_date(params[:date])).first
      halt(400, "Scheduled build not found.") if scheduled_build.nil?
      scheduled_build.delete
      redirect "/build_schedule?deleted=1"
    end

    post "/build_schedule/delete_selected" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")

      build_dates = Array(params[:dates]).map { |date| parse_build_date(date) }.uniq
      halt(400, "Select at least one build to remove.") if build_dates.empty?

      deleted_count = ScheduledBuildDay.where(:date => build_dates).delete
      redirect "/build_schedule?deleted=#{deleted_count}"
    end

    post "/build_schedule/batches/:id/undo" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")

      batch_id = Integer(params[:id], 10) rescue nil
      halt(400, "Invalid scheduling batch.") if batch_id.nil?
      batch = DB[:build_schedule_batches].where(:id => batch_id).first
      halt(400, "Scheduling batch not found.") if batch.nil?
      halt(400, "Scheduling batch has already been undone.") unless batch[:undone_at].nil?

      entries = DB[:build_schedule_batch_entries].where(:batch_id => batch_id).order(:date).all
      removed_count = 0
      restored_count = 0
      skipped_count = 0

      DB.transaction do
        entries.each do |entry|
          scheduled_build = ScheduledBuildDay.where(:date => entry[:date]).first
          if scheduled_build.nil? || scheduled_build.schedule_batch_id != batch_id
            skipped_count += 1
            next
          end

          if entry[:previously_existed]
            scheduled_build.update(
              :optional => entry[:previous_optional],
              :starts_at => entry[:previous_starts_at],
              :ends_at => entry[:previous_ends_at],
              :schedule_batch_id => entry[:previous_schedule_batch_id]
            )
            restored_count += 1
          else
            scheduled_build.delete
            removed_count += 1
          end

          if entry[:previous_optional_build] && OptionalBuild.where(:date => entry[:date]).empty?
            OptionalBuild.create(:date => entry[:date])
          end
        end
        DB[:build_schedule_batches].where(:id => batch_id).update(:undone_at => Time.now.utc)
      end

      redirect "/build_schedule?batch_removed=#{removed_count}&batch_restored=#{restored_count}&batch_skipped=#{skipped_count}"
    end

    get "/schedule_optional" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @referrer = request.referrer
      @date = params[:date]
      erb :optional_build_scheduler
    end

    post "/schedule_optional" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      halt(400, "Invalid date.") if params[:date].nil?|| params[:date] == ""

      date = params[:date]
      scheduled_build_day = ScheduledBuildDay.where(:date => date).first
      if scheduled_build_day
        scheduled_build_day.update(:optional => true, :schedule_batch_id => nil)
      else
        halt 400, "Create this timed build in Build Schedule first."
      end
      OptionalBuild.where(:date => date).delete

      redirect safe_referrer
    end

    get "/delete_optional/:date" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @referrer = request.referrer

      erb :delete_optional_build
    end

    post "/delete_optional/:date" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      date = params[:date]
      OptionalBuild.where(:date => date).delete
      scheduled_build_day = ScheduledBuildDay.where(:date => date).first
      if scheduled_build_day
        scheduled_build_day.update(:optional => false, :schedule_batch_id => nil)
      else
        halt 400, "Create this timed build in Build Schedule first."
      end

      redirect safe_referrer
    end

    get "/build_days/:date/delete" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("DATABASE_ADMIN")
      @referrer = request.referrer
      @date = params[:date]
      erb :delete_build_day
    end

    post "/build_days/:date/delete" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("DATABASE_ADMIN")
      date = params[:date]
      halt(400, "Invalid date.") if date.nil? || date == ""

      OptionalBuild.where(:date => date).delete
      ScheduledBuildDay.where(:date => date).delete
      ExcusedSession.where(:date => date).delete
      LabSession.where(Sequel.lit("#{utc_to_local_date('time_in')} = ?", date)).update(:excluded_from_total => true)

      redirect safe_referrer
    end
    get "/schedule_build_day" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @referrer = request.referrer
      @date = params[:date]
      redirect "/build_schedule?date=#{parse_build_date(@date || user_time_zone.now.to_date.to_s)}"
    end

    post "/schedule_build_day" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      halt(400, "Invalid date.") if params[:date].nil? || params[:date] == ""
      halt(400, "Invalid optional value.") if params[:optional].nil?

      optional = params[:optional] == "1" || params[:optional] == "true"
      date = params[:date]
      updated = ScheduledBuildDay.where(:date => date).update(:optional => optional, :schedule_batch_id => nil)
      halt 400, "Create this timed build in Build Schedule first." if updated == 0 && !ScheduledBuildDay.first(date: date)
      OptionalBuild.where(:date => date).delete

      redirect safe_referrer
    end

    get "/my_attendance" do
      halt(403, "You must be logged in.") if @user.nil?
      @student = Student[@user.bcp_id]
      return erb(:no_student_attendance) if @student.nil?
      
      today = user_time_zone.now.to_date
      requested_semester = params[:semester].to_s.downcase
      @semester = %w[fall spring summer].include?(requested_semester) ? requested_semester : case today.month
                                                                                            when 1..5 then "spring"
                                                                                            when 6..7 then "summer"
                                                                                            else "fall"
                                                                                            end
      requested_year = params[:year].to_i
      @semester_year = requested_year > 0 ? requested_year : today.year

      case @semester
      when "fall"
        @semester_start = Date.new(@semester_year, 8, 1)
        @semester_end = Date.new(@semester_year, 12, 31)
      when "spring"
        @semester_start = Date.new(@semester_year, 1, 1)
        @semester_end = Date.new(@semester_year, 5, 31)
      else
        @semester_start = Date.new(@semester_year, 6, 1)
        @semester_end = Date.new(@semester_year, 7, 31)
      end
      attendance_end = [@semester_end, today].min
      @attendance_events = if attendance_end < @semester_start
                             []
                           else
                             Event.where(:date => @semester_start..attendance_end).order(:date, :id).all
                           end
      attendance_event_ids = @attendance_events.map(&:id)
      @event_check_ins_by_event_id = if attendance_event_ids.empty?
                                       {}
                                     else
                                       EventCheckIn.where(:student_id => @student.id, :event_id => attendance_event_ids)
                                                   .all
                                                   .each_with_object({}) { |check_in, rows| rows[check_in.event_id] = check_in }
                                     end
      @excused_event_ids = @student.event_excusals.map(&:event_id).to_set

      erb :my_attendance
    end
    get "/students/:id" do
      @student = Student[params[:id]]
      halt(400, "Invalid student.") if @student.nil?
      session[:attendance_token] ||= SecureRandom.hex(32) if may_manage_meeting_excusals?
      today = user_time_zone.now.to_date
      @attendance_events = Event.where { date <= today }
                                .order(Sequel.desc(:date), Sequel.desc(:id))
                                .all
      @event_check_ins_by_event_id = @student.event_check_ins.each_with_object({}) do |check_in, rows|
        rows[check_in.event_id] = check_in
      end
      @excused_event_ids = @student.event_excusals.map(&:event_id).to_set
      erb :student
    end

    post "/students/:id/suspensions" do
      change_suspension do |student, current|
        StudentSuspension.create(student_id: student.id, starts_at: Time.now.utc) unless current
      end
    end

    post "/students/:id/suspensions/:period/end" do
      change_suspension do |_student, current|
        current.update(ends_at: Time.now.utc) if current && current.id.to_s == params[:period]
      end
    end

    post "/students/:id/meeting_excusals" do
      halt(403, "Mentor or attendance admin access required.") unless may_manage_meeting_excusals?
      verify_profile_token
      student = Student[params[:id]]
      halt(404, "Student not found.") unless student
      date = parse_build_date(params[:date])
      halt_if_build_date_before_join_date(student, date)
      clock = params[:start_time].to_s
      halt(400, "Enter a valid start time.") unless clock.match?(/\A(?:[01]\d|2[0-3]):[0-5]\d\z/)
      start = parse_user_time("#{date} #{clock}")
      minutes = Integer(params[:minutes].to_s, 10, exception: false)
      halt(400, "Enter a duration of 1 to 1440 minutes.") unless minutes && (1..1440).cover?(minutes)
      finish = start + minutes.minutes
      DB.transaction do
        build = ScheduledBuildDay.where(date: date).for_update.first
        halt(400, "Choose a meeting with scheduled start and end times.") unless build&.starts_at && build.ends_at
        halt(400, "Excused time must fall within the scheduled meeting.") unless start >= build.starts_at && finish <= build.ends_at
        MeetingExcusal.find_or_create(student_id: student.id, date: date, starts_at: start, ends_at: finish)
      end
      return 204 if request.xhr?
      redirect "/students/#{student.id}"
    end

    post "/students/:id/meeting_excusals/:excusal_id/delete" do
      halt(403, "Mentor or attendance admin access required.") unless may_manage_meeting_excusals?
      verify_profile_token
      deleted = MeetingExcusal.where(student_id: params[:id], id: params[:excusal_id]).delete
      halt(404, "Meeting excusal not found.") if deleted.zero?
      redirect "/students/#{Integer(params[:id])}"
    end

    get "/students/:id/mark_excused" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @student = Student[params[:id]]
      halt(400, "Invalid student.") if @student.nil?
      @referrer = request.referrer
      if !params[:date].nil?
        @date = params[:date]
        halt_if_build_date_before_join_date(@student, parse_build_date(@date))
      end
      erb :mark_excused
    end

    post "/students/:id/mark_excused" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      halt(400, "Missing date.") if params[:date].nil? || params[:date] == ""
      student = Student[params[:id]]
      halt(400, "Invalid student.") if student.nil?
      if params[:end_date].to_s.empty?
        halt_if_build_date_before_join_date(student, parse_build_date(params[:date]))
        ExcusedSession.create(:date => params[:date], :student_id => params[:id])
      else
        start_date, end_date = parse_excusal_date_range
        build_dates_to_excuse = unexcused_required_build_dates(student, start_date, end_date)
        halt(400, "There are no unexcused required build days in that range.") if build_dates_to_excuse.empty?
        DB.transaction do
          build_dates_to_excuse.each { |build_date| ExcusedSession.create(:date => build_date, :student_id => student.id) }
        end
      end
      redirect safe_referrer
    end

    post "/students/:id/excusals/delete_range" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      student = Student[params[:id]]
      halt(400, "Invalid student.") if student.nil?
      start_date, end_date = parse_excusal_date_range
      excusals_in_range = ExcusedSession.where(:student_id => student.id, :date => start_date..end_date)
      halt(400, "There are no excusals in that range.") if excusals_in_range.empty?
      excusals_in_range.delete
      redirect safe_referrer
    end

    get "/students/:id/excusals/:date/delete" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @excusal = ExcusedSession.where(:date => params[:date], :student_id => params[:id]).first
      halt(400, "Invalid excusal.") if @excusal.nil?
      @referrer = request.referrer
      erb :delete_excusal
    end

    post "/students/:id/excusals/:date/delete" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @excusal = ExcusedSession.where(:date => params[:date], :student_id => params[:id]).first
      halt(400, "Invalid excusal.") if @excusal.nil?
      @excusal.delete
      redirect safe_referrer
    end

    get "/students/:id/new_lab_session" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @student = Student[params[:id]]
      halt(400, "Invalid student.") if @student.nil?
      require_visit_access(@student)
      @referrer = request.referrer
      if !params[:date].nil?
        # allow prefilling the date based on a url parameter
        halt_if_build_date_before_join_date(@student, parse_build_date(params[:date]))
        @lab_session = OpenStruct.new(:time_in => params[:date], :time_out => params[:date])
      end
      erb :edit_lab_session
    end

    post "/students/:id/new_lab_session" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      student = Student[params[:id]]
      halt(400, "Invalid student.") if student.nil?
      DB.transaction do
        require_visit_access(student, lock: true)
        halt_if_before_join_date(student, parse_user_time(params[:time_in]))
        student.add_lab_session(:time_in => parse_user_time(params[:time_in]),
                                :time_out => params[:time_out].to_s.empty? ? nil : parse_user_time(params[:time_out]),
                                :notes => params[:notes],
                                :mentor_name => params[:time_out].to_s.empty? ? nil : @user.name_display)
      end
      redirect safe_referrer("/leader_board")
    end

    get "/lab_sessions/:id/edit" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @lab_session = LabSession[params[:id]]
      halt(400, "Invalid lab session.") if @lab_session.nil?
      require_visit_access(@lab_session.student)
      halt_if_before_join_date(@lab_session.student, @lab_session.time_in)
      @referrer = request.referrer
      erb :edit_lab_session
    end

    post "/lab_sessions/:id/edit" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @lab_session = LabSession[params[:id]]
      halt(400, "Invalid lab session.") if @lab_session.nil?
      DB.transaction do
        require_visit_access(@lab_session.student, lock: true)
        halt_if_before_join_date(@lab_session.student, @lab_session.time_in, parse_user_time(params[:time_in]))
        if !params[:time_out].to_s.empty? && @lab_session.time_out.nil?
          mentor_name = @user.name_display
        elsif params[:time_out].to_s.empty? && @lab_session.time_out
          mentor_name = nil
        else
          mentor_name = @lab_session.mentor_name
        end
        @lab_session.update(
          :time_in => parse_user_time(params[:time_in]),
          :time_out => params[:time_out].to_s.empty? ? nil : parse_user_time(params[:time_out]),
          :notes => params[:notes],
          :mentor_name => mentor_name,
          :missed_checkout => @lab_session.missed_checkout && params[:time_out].to_s.empty?,
          :excluded_from_total => params[:excluded_from_total] == "on" || (@lab_session.missed_checkout && params[:time_out].to_s.empty?)
        )
      end
      redirect safe_referrer("/leader_board")
    end

    get "/lab_sessions/:id/delete" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_DELETE")
      @lab_session = LabSession[params[:id]]
      halt(400, "Invalid lab session.") if @lab_session.nil?
      require_visit_access(@lab_session.student)
      halt_if_before_join_date(@lab_session.student, @lab_session.time_in)
      @referrer = request.referrer
      erb :delete_lab_session
    end

    post "/lab_sessions/:id/delete" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_DELETE")
      @lab_session = LabSession[params[:id]]
      halt(400, "Invalid lab session.") if @lab_session.nil?
      DB.transaction do
        require_visit_access(@lab_session.student, lock: true)
        halt_if_before_join_date(@lab_session.student, @lab_session.time_in)
        @lab_session.delete
      end
      redirect safe_referrer("/leader_board")
    end

    get "/lab_sessions/:id/sign_out" do
      halt(405, "Confirm sign-out at the attendance station.") if Attendance.active?
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_VIEW")
      lab_session = LabSession[params[:id]]
      halt(400, "Invalid lab session.") if lab_session.nil?
      halt(400, "Lab session is already signed out.") unless lab_session.time_out.nil?
      lab_session.update(:time_out => Time.now.utc, :mentor_name => @user.name_display)
      redirect "/"
    end

    post "/lab_sessions/:id/sign_out" do
      halt 405 unless Attendance.active?
      visit = LabSession[params[:id]]
      halt 404 unless visit && visit.student
      DB.transaction do
        require_visit_access(visit.student, lock: true)
        now = Time.now.utc
        changed = Attendance.checkable_visits(now).where(id: visit.id).update(time_out: now, mentor_name: @user.name_display)
        halt 409, "Session already closed." unless changed == 1
      end
      redirect "/"
    end

    get "/lab_sessions/open" do
      @signed_in_sessions = LabSession.open_visits.order(:id)
      erb :signed_in_list
    end

    get "/new_mentor" do
      halt(403, "Mentor access required.") if Attendance.active? && !may_manage_suspensions?
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      erb :new_mentor
    end

    get "/mentors" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      erb :mentors
    end

    post "/mentors" do
      halt(403, "Mentor access required.") if Attendance.active? && !may_manage_suspensions?
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      halt(400, "Missing first name.") if params[:first_name].nil? || params[:first_name].empty?
      halt(400, "Missing last name.") if params[:last_name].nil? || params[:last_name].empty?
      halt(400, "Missing phone number.") if params[:phone_number].nil? || params[:phone_number].empty?
      Mentor.create(:first_name => params[:first_name], :last_name => params[:last_name],
                    :phone_number => params[:phone_number].gsub(/[^\d]/, "")[-10..-1])
      redirect "/mentors"
    end

    get "/mentors/:id/delete" do
      halt(403, "Mentor access required.") if Attendance.active? && !may_manage_suspensions?
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @mentor = Mentor[params[:id]]
      halt(400, "Invalid mentor.") if @mentor.nil?
      erb :delete_mentor
    end

    post "/mentors/:id/delete" do
      halt(403, "Mentor access required.") if Attendance.active? && !may_manage_suspensions?
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      @mentor = Mentor[params[:id]]
      halt(400, "Invalid mentor.") if @mentor.nil?
      @mentor.delete
      redirect "/mentors"
    end

    get "/suspect_lab_sessions" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_EDIT")
      erb :suspect_lab_sessions
    end

    get "/search" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_VIEW")
      erb :search
    end

    post "/search" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_VIEW")
      @start = params[:start_date]
      @end = params[:end_date]
      begin
        # Parse each date in the user's timezone to get correct DST offset per date
        start_time = user_time_zone.parse(@start + " 00:00:00")
        end_date_str = @end == "" ? @start : @end
        end_time = user_time_zone.parse(end_date_str + " 23:59:59")
        
        # Convert to UTC and then to DateTime for comparison with lab_session columns
        start_date = start_time.utc.to_datetime
        end_date = end_time.utc.to_datetime
      rescue
        halt(400, "Invalid date.")
      end
      if start_date > end_date
        halt(400, "Start date must be before end date.")
      end
      @query = LabSession.where { time_in <= end_date }
                         .where(Sequel.|(Sequel[:time_out] >= start_date,
                           Sequel.&({missed_checkout: true}, Sequel[:time_in] >= start_date))).all
      erb :search
    end

    # Receives all SMS messages via Twilio.
    post "/sms" do
      halt(404) unless Config.program == "FRC"
      halt(403, "Invalid Twilio request.") unless settings.sms_webhook.valid?(request)
      sms_params = request.POST
      content_type "application/xml"
      sms_response(sms_messages(sms_params))
    end

    def sms_messages(sms_params)
      # Retrieve the mentor record using the sender phone number.
      phone_number = sms_params.fetch("From").gsub(/[^\d]/, "")[-10..-1]
      mentor = phone_number && Mentor.where(:phone_number => phone_number).first
      return ["Error: Don't recognize sender's phone number."] if mentor.nil?

      # First check for special control messages.
      if sms_params.fetch("Body").strip.downcase == "gtfo"
        # Sign everyone out all at once.
        now = Time.now.utc
        Attendance.checkable_visits(now).update(time_out: now, mentor_id: mentor.id)
        return ["All students signed out."]
      end

      # Next, check for multiple IDs in the message.
      ids = sms_params.fetch("Body").strip.split(" ")
      ids.map do |id|
        # Retrieve the student record using the body of the message.
        student = Student.get_by_id(id)
        if student.nil?
          "Error: No matching student."
        else
          # Find the open lab session and sign it out.
          lab_session = LabSession.open_visits.where(student_id: student.id).first
          if lab_session.nil?
            "Error: #{student.first_name} #{student.last_name} is not signed in."
          else
            now = Time.now.utc
            changed = Attendance.checkable_visits(now).where(id: lab_session.id).update(time_out: now, mentor_id: mentor.id)
            next "Student is already signed out." unless changed == 1
            lab_session.refresh
            "#{student.first_name} #{student.last_name} signed out after " +
                "#{Attendance.hours(student.credited_visit_seconds(lab_session))} hours."
          end
        end
      end
    end

    get "/reindex_students" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("DATABASE_ADMIN")

      @reindex_preview = reindex_students_preview
      @reindex_result = session.delete(:reindex_students_result)
      @reindex_token = SecureRandom.hex(32)
      session[:reindex_students_preview] = reindex_students_preview_signature(@reindex_preview).merge("token" => @reindex_token)
      erb :reindex_students
    end

    post "/reindex_students" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("DATABASE_ADMIN")
      unless params[:confirmation] == "I want to reindex students."
        halt(400, "Type \"I want to reindex students.\" to confirm.")
      end

      expected_preview = session[:reindex_students_preview]
      expected_token = expected_preview.is_a?(Hash) ? expected_preview["token"].to_s : ""
      reindex_token = params[:reindex_token].to_s
      valid_token = !reindex_token.empty? &&
                    reindex_token.bytesize == expected_token.bytesize &&
                    Rack::Utils.secure_compare(reindex_token, expected_token)
      halt(403, "Reindex preview expired. Preview the roster again before continuing.") unless valid_token

      expected_signature = expected_preview.reject { |key, _value| key == "token" }
      reindex_preview = nil
      DB.transaction do
        reindex_preview = reindex_students_preview
        halt(409, "Members returned no students. Reindexing is blocked.") if reindex_preview[:blocked]
        unless expected_signature == reindex_students_preview_signature(reindex_preview)
          halt(409, "The Members roster or database changed after this preview. Preview the roster again before continuing.")
        end

        reindex_preview[:added_students].each do |student|
          Student.create(:id => student[:id], :first_name => student[:first_name], :last_name => student[:last_name],
                         :join_date => student[:join_date], :leader => student[:leader])
        end
        reindex_preview[:updated_students].each do |student|
          replacement = student[:replacement]
          Student.where(:id => replacement[:id]).update(
            :first_name => replacement[:first_name],
            :last_name => replacement[:last_name],
            :join_date => replacement[:join_date], :leader => replacement[:leader]
          )
        end
        removed_ids = reindex_preview[:removed_students].map { |student| student[:id] }
        Student.where(:id => removed_ids).delete unless removed_ids.empty?
      end

      session.delete(:reindex_students_preview)
      session[:reindex_students_result] = {
        "added_count" => reindex_preview[:added_students].length,
        "updated_count" => reindex_preview[:updated_students].length,
        "removed_count" => reindex_preview[:removed_students].length,
        "unchanged_count" => reindex_preview[:unchanged_count]
      }
      redirect "/reindex_students"
    end

    get "/csv_report" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_VIEW_REPORT")
      content_type "text/csv"

      rows = []
      rows << ["Last Name", "First Name", "Student ID", "Project Hours", "Total # of Sign Outs"].join(",")
      Student.eager(:lab_sessions, :suspensions, :meeting_excusals).order_by(:last_name).each do |student|
        rows << [student.last_name, student.first_name, student.id, student.project_hours, student.total_sessions_attended].join(",")
      end
      rows.join("\n")
    end

    def sms_response(messages)
      escaped = messages.map { |m| CGI.escapeHTML(m) }
      <<-END
        <Response>
          <Sms>#{escaped.join("</Sms><Sms>")}</Sms>
        </Response>
      END
    end

    get "/csv_attendance_report" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("HOURS_VIEW_REPORT")
      content_type "text/csv"

      today = user_time_zone.now.to_date
      year = Integer(params.fetch("year", today.year))
      semester = params.fetch("semester", today.month >= 8 ? "fall" : (today.month <= 5 ? "spring" : "summer"))
      months = {"fall" => [8,12], "spring" => [1,5], "summer" => [6,7]}[semester]
      halt 400 unless months
      report = Attendance::SemesterReport.new(Date.new(year, months.first), Date.new(year, months.last, -1))
      CSV.generate do |csv|
        columns = ["Last Name", "First Name", "Student ID", "Project Hours"]
        columns.concat(["Missed Meetings", "Longest Consecutive Absence", "Required Meetings Credited"]) if report.meetings?
        columns.concat(["Missed Hours", "Allowance", "Required Builds Missing Schedule Times"]) if report.hours?
        csv << columns
        report.students.order(:last_name).all.each do |student|
          total = Attendance.totals(report.days_for(student))
          row = [student.last_name, student.first_name, student.id, Attendance.hours(total[:project])]
          row.concat(total.values_at(:missed_meetings, :longest_streak, :required_attended)) if report.meetings?
          row.concat([Attendance.hours(total[:missed]), Attendance.allowance(student, semester), total[:missing_schedules]]) if report.hours?
          csv << row
        end
      end
    end

    get "/reset_hours" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("DATABASE_ADMIN")

      cutoff_value = params[:cutoff_date].to_s
      @cutoff_date = cutoff_value.empty? ? user_time_zone.now.to_date : parse_reset_cutoff(cutoff_value)
      @preview = reset_activity_preview(@cutoff_date)
      @reset_result = session.delete(:reset_hours_result)
      @reset_token = SecureRandom.hex(32)
      session[:reset_hours_preview] = reset_preview_signature(@preview).merge("token" => @reset_token)
      erb :reset_hours
    end

    post "/reset_hours" do
      halt(403, "Insufficient permissions.") unless @user.has_permission?("DATABASE_ADMIN")
      halt(400, "Type \"I want to reset hours.\" to confirm.") unless params[:confirmation] == "I want to reset hours."

      cutoff_date = parse_reset_cutoff(params[:cutoff_date])
      expected_preview = session[:reset_hours_preview]
      expected_token = expected_preview.is_a?(Hash) ? expected_preview["token"].to_s : ""
      reset_token = params[:reset_token].to_s
      valid_token = !reset_token.empty? &&
                    reset_token.bytesize == expected_token.bytesize &&
                    Rack::Utils.secure_compare(reset_token, expected_token)
      halt(403, "Reset preview expired. Preview the reset again before continuing.") unless valid_token

      expected_signature = expected_preview.reject { |key, _value| key == "token" }
      deleted_counts = {}
      reset_preview = nil
      DB.transaction do
        reset_preview = reset_activity_preview(cutoff_date)
        unless expected_signature == reset_preview_signature(reset_preview)
          halt(409, "The database changed after this preview. Preview the reset again before continuing.")
        end
        unless reset_preview[:crossing_sessions] == 0
          halt(409, "Resolve open or cross-cutoff lab sessions before resetting hours.")
        end

        reset_preview[:datasets].each do |table, dataset|
          previewed_ids = dataset.select_map(:id)
          if previewed_ids.empty?
            deleted_counts[table.to_s] = 0
          else
            deleted_counts[table.to_s] = DB[table].where(:id => previewed_ids).delete
          end
        end
        batch_ids_to_delete = reset_preview[:batch_ids_to_delete]
        deleted_counts["build_schedule_batches"] = if batch_ids_to_delete.empty?
                                                       0
                                                     else
                                                       DB[:build_schedule_batches].where(:id => batch_ids_to_delete).delete
                                                     end
      end

      session.delete(:reset_hours_preview)
      session[:reset_hours_result] = {
        "cutoff_date" => cutoff_date.iso8601,
        "deleted_counts" => deleted_counts
      }
      redirect "/reset_hours?cutoff_date=#{cutoff_date.iso8601}"
    end

    get "/signout_automatic" do
      unless request.env["HTTP_X_REAL_IP"].nil?
        halt(400, "Invalid IP address; this route must be triggered internally.")
      end

      now = Time.now.utc
      if Attendance.active?(now)
        Attendance.expire_open_visits(now)
      end
      legacy = LabSession.open_visits.where { time_in < Attendance::CUTOVER }
      unless legacy.empty?
        signout_time = now + Config.automatic_signout_offset_hours * 3600
        legacy.update(time_out: signout_time, mentor_name: "Automatic - Didn't Sign Out")
      end
      status 204
    end
  end
end
