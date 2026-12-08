require "./spec_helper"

class RunnerTest < Minitest::Test
  # Where *needle* sits in *haystack*, failing the test rather than returning
  # nil when it is missing.
  private def position(haystack : String, needle : String) : Int32
    index = haystack.index(needle)
    raise "#{needle.inspect} is missing from the runner script" unless index

    index
  end

  # The marker is printed as two words: the line is written while the pty still
  # echoes, so its echo must not contain the concatenated marker.
  def test_the_prepare_line_keeps_the_marker_apart
    line = Ssm::Runner.prepare_line("OPENRSYNC-SSM-", "abcdef-READY")

    assert_includes line, "stty -echo"
    assert_includes line, "PS1=''"
    assert_includes line, "stty -onlcr"
    assert_includes line, "'OPENRSYNC-SSM-' 'abcdef-READY'"
    refute_includes line, "OPENRSYNC-SSM-abcdef-READY"
  end

  def test_the_launch_line_exports_the_environment_and_execs_the_script
    line = Ssm::Runner.launch_line("/var/tmp/x/run.sh", "/var/tmp/x/bridge",
      "/var/tmp/x/status", "/var/tmp/x/stderr", "A-", "START")

    assert_includes line, "SSM_PIPE_START_A='A-'"
    assert_includes line, "SSM_PIPE_START_B='START'"
    assert_includes line, "SSM_PIPE_STATUS='/var/tmp/x/status'"
    assert_includes line, "SSM_PIPE_STDERR='/var/tmp/x/stderr'"
    assert line.ends_with?("exec /bin/bash '/var/tmp/x/run.sh'")
  end

  # The parts a session forces, in the order it forces them.
  def test_the_script_records_status_probes_raw_modes_then_starts_the_bridge
    script = Ssm::Runner.script("-av . /srv/dest", "/var/tmp/x/bridge")

    trap = position(script, "trap 'rc=$?")
    probe = position(script, "--probe")
    raw = position(script, "stty raw -echo")
    marker = position(script, "printf '\\n%s%s\\n'")
    bridge = position(script, "\"$BRIDGE\" -av . /srv/dest")
    finish = position(script, "sleep 1")

    assert trap < probe
    assert probe < raw
    assert raw < marker
    assert marker < bridge
    assert bridge < finish
  end

  # The command travels as remote shell source, so it is spliced verbatim
  # after the bridge: it was quoted by the argv builder for exactly that.
  def test_the_command_is_spliced_in_verbatim
    script = Ssm::Runner.script("--server --sender . '/srv/a dest/'", "/b")

    assert_includes script, "\"$BRIDGE\" --server --sender . '/srv/a dest/'"
  end

  # Nothing may be printed on the protocol stream: the status goes to a file,
  # and the bridge's stderr is discarded rather than merged.
  def test_the_status_never_reaches_the_stream
    script = Ssm::Runner.script("--server", "/b")

    assert_includes script, "> \"$SSM_PIPE_STATUS\""
    assert_includes script, "2>/dev/null\n"
    refute_includes script, "echo \"$rc\""
  end
end
