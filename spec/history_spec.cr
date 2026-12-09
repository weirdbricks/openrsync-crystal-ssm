require "./spec_helper"
require "file_utils"

# A session's lines are lines typed at an interactive shell, and an interactive
# bash keeps them: with stock defaults (500 entries, unset `HISTFILE` means
# `$HOME/.bash_history`) a couple of transfers push the target user's own
# commands out of the file, silently and for good. The base64 here-documents
# this shard stages make that fast - the issue measured 491 of 500 entries and
# 1.4 MB on a stock Debian-family target after a handful of runs.
#
# The shell here is the same local pty the transport specs drive, with a HOME of
# its own so the history file is this test's to read, and the lines are the ones
# `Transport` writes: prepare, the staging check, the runner upload, and the
# status read over the fresh session that follows. Nothing is recorded, and the
# uploads still landed, so the session really ran them.
class HistoryTest < Minitest::Test
  # Reads until *marker* arrives, the way the transport waits for its own
  # markers: one line has to finish before the next one is written, or the
  # measurement is of a shell still running the previous line.
  private def read_until(channel : LocalChannel, marker : String,
                         timeout : Time::Span = 30.seconds) : String
    seen = Bytes.empty
    deadline = Time.instant + timeout
    loop do
      raise "the shell never answered #{marker}" if Time.instant > deadline

      chunk = channel.read?
      raise "the session ended before it answered #{marker}" unless chunk

      seen += chunk
      text = String.new(seen).scrub
      return text if text.includes?(marker)
    end
  end

  # The preparation line, written first and answered by its marker.
  private def prepare(channel : LocalChannel) : Nil
    first = "OPENRSYNC-SSM-"
    second = "#{Random::Secure.hex(10)}-READY"
    channel.write(Ssm::Runner.prepare_line(first, second) + "\n")
    read_until(channel, first + second)
  end

  # One script, written the way `Transport#run_script` writes it: the source in
  # a subshell, because a session's shell is the one the pipe replaces later,
  # then a status printf whose marker cannot be confused with the script's own
  # output. *status* is what the script is expected to exit with.
  private def feed(channel : LocalChannel, source : String, status : Int32 = 0) : Nil
    marker = "OPENRSYNC-SSM-DONE-#{Random::Secure.hex(10)}"
    channel.write("(\n")
    channel.write(source)
    channel.write("\n") unless source.ends_with?('\n')
    channel.write(")\n")
    channel.write("printf '\\n%d %s\\n' \"$?\" #{Ssm::Shell.quote(marker)}\n")
    output = read_until(channel, marker)

    assert_includes output, "#{status} #{marker}"
  end

  # A session whose shell owns its HOME, and a scratch tree for what it stages.
  private def with_session_home(&)
    root = File.join(Dir.tempdir, "openrsync-ssm-history-#{Random::Secure.hex(6)}")
    home = File.join(root, "home")
    Dir.mkdir_p(home)
    channel = LocalChannel.open(home)
    begin
      yield channel, home, root
    ensure
      channel.close
      FileUtils.rm_rf(root)
    end
  end

  # The shell's own history, read after it exited.
  private def history_lines(home : String) : Array(String)
    path = File.join(home, ".bash_history")
    File.exists?(path) ? File.read_lines(path) : [] of String
  end

  private def assert_history_empty(home : String) : Nil
    lines = history_lines(home)

    assert_empty lines, "the session recorded #{lines.size} line(s) in ~/.bash_history, " \
                        "starting with #{lines.first?.inspect}"
  end

  # Preparing the shell, checking the staging tree and uploading the runner:
  # every line a transfer writes before the launch, and the multi-kilobyte
  # here-document that does the damage.
  def test_a_session_setup_leaves_the_targets_history_empty
    with_session_home do |channel, home, root|
      stage = File.join(root, "stage", ".openrsync-ssm-history")
      payload = File.join(root, "openrsync-ssm-runner-source.sh")
      File.write(payload, Ssm::Runner.script("--server . /srv/dest", "/var/tmp/bridge"))
      remote = File.join(stage, "openrsync-ssm-runner-history.sh")
      bridge = File.join(stage, "ssm-pipe-bridge-history")

      prepare(channel)
      # Nothing is staged yet, so the check answers `MISSING` and the upload
      # follows it, exactly as a first transfer does.
      feed(channel, Ssm::Staging.check_script(stage, bridge), Ssm::Staging::MISSING)
      feed(channel, Ssm::Staging.upload_script(payload, remote, 0o700))

      # The lines ran: the history file is the only thing that is empty.
      assert_equal File.read(payload), File.read(remote)

      channel.exit_shell
      assert_history_empty(home)
    end
  end

  # The status read opens a second session and prepares it the same way, so it
  # leaks the same lines unless the preparation covers it.
  def test_reading_the_runners_status_leaves_the_targets_history_empty
    with_session_home do |channel, home, root|
      status = File.join(root, "openrsync-ssm-status.txt")
      File.write(status, "0\n")

      prepare(channel)
      feed(channel, Ssm::Staging.take_file_script(status))
      refute File.exists?(status), "the status file was read and removed"

      channel.exit_shell
      assert_history_empty(home)
    end
  end
end
