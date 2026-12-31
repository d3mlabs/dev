# typed: false
# frozen_string_literal: true

# A stand-in for `dev plan build-driver`, run as a child process by the
# tests of what starts, watches and stops one (dev#1161). It is given a
# scenario directory, then the argv dev gives a driver — `plan
# build-driver <ref> --record <id> …` — and replays the scenario's
# record under that id, under the builds root on its environment, the
# way the real driver writes its own:
#
#   scenario/record/driver.json    the facts, the pid replaced by this process's
#   scenario/record/stream.ndjson  the events, appended one per `pause` seconds;
#                                  a last `tally` line is held for the end
#   scenario/record/<n>.json       a pass's run record, copied whole at the
#                                  start: what the board derives the node from
#   scenario/stopped.ndjson        the tally appended on SIGINT instead, when
#                                  present; absent, SIGINT ends the process as
#                                  it ends any
#   scenario/hold                  when present, after the events: wait for
#                                  SIGINT, or for `scenario/release`, before the tally
#   scenario/status                the exit status, 0 when absent
#   scenario/pause                 seconds between events, 0.05 when absent; a
#                                  hold is looked at every hundredth regardless
#
# One line per event goes to stdout as the log and one line to stderr
# first, so a watcher's tail of `driver.log` has both to compare. It
# leaves `argv`, `env` (its DEV_PLAN_* variables) and `pgid` in the
# scenario for the test to read back. Standard library only: it runs
# under whichever Ruby the test names.
require "fileutils"
require "json"
require "pathname"

$stdout.sync = true
$stderr.sync = true

scenario = Pathname(ARGV.fetch(0))
argv = ARGV.drop(1)
id = argv.fetch(argv.index("--record") + 1)
dir = Pathname(ENV.fetch("DEV_PLAN_BUILDS_DIR")) / id
pause = scenario.join("pause").file? ? Float(scenario.join("pause").read) : 0.05
stopped = scenario.join("stopped.ndjson")
interrupted = false

scenario.join("argv").write("#{argv.join(" ")}\n")
scenario.join("env").write(ENV.select { |key, _value| key.start_with?("DEV_PLAN_") }.sort.map { |key, value| "#{key}=#{value}\n" }.join)
scenario.join("pgid").write("#{Process.getpgrp}\n")
Signal.trap("INT") { interrupted = true } if stopped.file?

FileUtils.mkdir_p(dir)
facts = JSON.parse(scenario.join("record", "driver.json").read).merge("pid" => Process.pid)
# Whole by a rename, as `BuildRecord.create` lands it: a watcher never reads a half.
(dir / "driver.json.tmp").write("#{JSON.pretty_generate(facts)}\n")
File.rename(dir / "driver.json.tmp", dir / "driver.json")
scenario.join("record").glob("*.json").each do |run|
  FileUtils.cp(run, dir / run.basename) unless run.basename.to_s == "driver.json"
end
stream = dir / "stream.ndjson"
FileUtils.touch(stream)
append = ->(line) { File.open(stream, File::WRONLY | File::APPEND) { |file| file.write(line) } }

lines = scenario.join("record", "stream.ndjson").readlines
tally = lines.last && JSON.parse(lines.last).fetch("event") == "tally" ? lines.pop : nil
warn "driver #{Process.pid}: building #{facts.fetch("ref")}"
lines.each do |line|
  break if interrupted

  event = JSON.parse(line)
  append.call(line)
  puts event.values_at("event", "ref", "state").compact.join(" ")
  sleep(pause)
end
sleep(0.01) until interrupted || scenario.join("release").file? if scenario.join("hold").file?
if interrupted
  append.call(stopped.read)
  puts "stopped"
  exit 0
end
if tally
  append.call(tally)
  puts "tally"
end
exit(scenario.join("status").file? ? Integer(scenario.join("status").read) : 0)
