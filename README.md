cheesy-hours
============

Cheesy Hours is a project hour tracking app for the Bellarmine Robotics Lab. Team 254 uses it to track which students
are currently in the lab, and how long in total they have spent there over the course of an FRC season.

Starting December 7, 2026 at midnight Pacific, mentors can sign any student in or out. Student Leaders and Student
Admins can sign regular students in or out at the lab station while they are signed into the lab themselves.
Schedule a start and end time for each build. An
unclosed visit earns no hours at the end of its Pacific calendar day. Earlier confirmed visits retain their hours.
The FRC site also supports checkout by registered mentors via SMS.

For Fall 2026, the semester reports show both meeting credit and missed hours. From Spring 2027 onward they show
missed hours. Optional builds contribute project hours. Missed hours come from required build time outside a
student's confirmed visits, starting ten minutes after the scheduled build begins. If a student's final checkout
falls within the last ten minutes of the build, missed hours stop at checkout. Project hours reflect the actual
visit time. On a student's profile, mentors and attendance admins can excuse a specific interval by
entering the scheduled build date, start time, and duration in minutes. That interval earns zero project or
missed hours. Mentors can also start and lift a suspension on the profile.

When logged in, students and mentors can view the leaderboard of students ranked by their total hours spent in the lab.

## Local development with Docker

Install and start Docker Desktop, then run this command from the repository directory:

```bash
docker compose up --build --detach
```

The first start builds the application, starts MySQL, and runs the database migrations automatically. When both
containers are healthy, open [http://localhost:9006](http://localhost:9006).

This Compose configuration is only for local development. It disables authentication, grants the local development
user every application permission, and uses `254254254` as the test database passwords. The application port is bound
only to the local computer. Do not use this configuration for a public or production deployment.

Check whether the containers are ready:

```bash
docker compose ps
```

View application logs if startup fails:

```bash
docker compose logs --follow app
```

Stop the application without deleting its database:

```bash
docker compose down
```

Running `docker compose down --volumes` also deletes the local database and should only be used when a completely fresh
database is wanted.

## Production rollout

Push the release to `master`, then run `./deploy --frc` and `./deploy --ftc`. Each deployment prepares its own
database and restarts its own service. Preparation reads current program roles from Members and updates the
leadership flags on existing roster records. Future roster reindexes also refresh roles. The app uses Pacific
time for the station cutover and missed-checkout cutoff. The existing internal automatic-signout job handles
older visits under the previous policy.

## Adapting for your team's use
### Prerequisites
In order to run this web application, you will need the following:
1. A web server with Ruby and MySQL installed. We use Ruby 4.0.6 and MySQL 8.4.11. 
1. A Twilio account configured with a phone number for SMS. This will cost you about $1 per month plus $0.01 per message
sent or received.

You will need to pre-create a database (with any name) and a user who has full read/write access to it (or use the root
user).

### Code changes
The current Cheesy Hours code makes many assumptions that are specific to Team 254, which may require authoring
significant new code to get working for your team.

#### Authentication
Team 254 has a custom Single Sign-On (SSO) solution for authenticating users and maintaining the source of truth for the
team roster. This will need to be replaced if protecting access to the web app is required -- see the `before do` block
in [hours_server.rb](hours_server.rb).

#### Authorization
Cheesy Hours enforces that users must have certain permissions in order to perform certain actions (such as signing
out students). This system will likely need to be completely replaced, though hard-coding a list of users and
permissions would be a straightforward way of doing so. Such places in the code are identified by the usage of
`@user.has_permission?()`.

#### Student data syncing
Additionally, Cheesy Hours pulls the student roster from the SSO system to populate the `students` table -- see the `get 
"/reindex_students" do` block in [hours_server.rb](hours_server.rb). One way to work around this would be to manually 
load the student data into the `users` table.

#### Student ID handling
Bellarmine student IDs consist of six numeric digits, but only the last four are needed to uniquely identify students.
As such, there is a shortcut such that either the full ID or just the last four digits can be included in the SMS
message. If this functionality clashes with your ID scheme, edit [students.rb](models/students.rb) to disable it.

### Configuration changes
#### config.json
The environment-specific configurations (i.e. development vs. production) and program-specific configurations (FRC
vs. FTC) are stored in [config.json](config.json). `TEAM254_ENV` selects the environment profile, while
`HOURS_PROGRAM` selects either the `frc` or `ftc` program profile. `HOURS_PROGRAM` defaults to `FRC` when omitted.

For production, keep `TEAM254_ENV=prod` for both services and set `HOURS_PROGRAM=FRC` or `HOURS_PROGRAM=FTC` in each
service's environment. You will likely need to update these fields:

1. `db_host`: the address to the MySql database
1. `db_user`: the username of the database user
1. `db_password`: the password of the database user (this can be in plaintext instead of the `Encrypted:` notation)
1. `db_database`: the name of the database that was created for Cheesy Hours
1. `port`: the application port for the selected program
1. `program`: the program passed to the roster API
1. `site_name`: the site identifier passed to the authentication service
1. `signin_ip_whitelist`: a list of IP addresses to restrict signins to, to prevent students from signing in when away
from the lab to pad their hours (or leaving this blank will disable this functionality)

#### Nginx
Optionally, you can configure Nginx as a reverse proxy in front of the Ruby app, by following
[this guide](https://www.digitalocean.com/community/tutorials/how-to-deploy-a-rails-app-with-unicorn-and-nginx-on-ubuntu-14-04#install-and-configure-nginx).
Team 254 does this because we have multiple Ruby apps on our server, and have Nginx listening on port 80 and routing
requests on each subdomain to their respective Ruby apps listening on non-public ports.

Alternately, you can configure Cheesy Hours to listen on port 80, or access it with a URL containing whichever other
port it is running on (e.g. `http://hours.team254.com:9006`.

#### Twilio
After creating a Twilio account, create a phone number. Leave the "Voice" configuration blank, and configure the
"Messaging" section as follows, replacing `http://hours.team254.com` with the address of your web app but leaving the
`/sms` suffix:

![Twilio messaging configuration screenshot](https://i.imgur.com/s5N4vG1.png)

### Usage
#### Post-startup configuration
Once the application is up and running, import the list of students into the `students` table, and use the "Manage
Mentors" link to whitelist the phone numbers of the mentors who are allowed to sign students out. Give the phone
number of the Twilio account to those mentors and instruct them on usage.

#### Tips
* Multiple space-separated IDs can be included in the same message to sign out multiple students at the same time.
* A message consisting of "GTFO" will sign out all the students who are signed in.
