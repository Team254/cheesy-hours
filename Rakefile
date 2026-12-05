# Copyright 2013 Team 254. All Rights Reserved.
# @author pat@patfairbank.com (Patrick Fairbank)
#
# Contains maintenance and deployment configuration.

require "bundler/setup"
require "sequel"

Sequel.extension :migration

# Task for executing any pending database schema changes.
namespace :db do
  task :migrate do
    require_relative "db"
    Sequel::Migrator.run(DB, "db/migrations")
    if ENV["RACK_ENV"] == "production" || ENV["TEAM254_ENV"] == "prod"
      require "active_support"
      require_relative "attendance"
      program = CheesyHours::Config.program
      members = CheesyCommon::Auth.find_users_with_permission("HOURS_SIGN_IN", program: program)
      Attendance.sync_roster_roles!(members, program)
    end
  end
end
