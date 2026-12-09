require "./spec_helper"
require "file_utils"

# The remote command line, end to end.
#
# Two writers produce one: a library caller through `Command`, which asks the
# core for the words, and rsync itself, which builds its own line and hands it
# to this shard as its `--rsh`. Both end up spliced after the bridge by the
# runner, split by the target's login shell and carried over the framing, so
# both have to reach the target's argv unchanged.
#
# The second half is measured against the stock binary rather than assumed: a
# logging stand-in for `ssh` records the words rsync really writes, and those
# words are then driven through the transport.
class RemoteLineTest < Minitest::Test
  # The stock binary, when there is one. A machine without rsync skips the
  # measured half instead of failing it.
  RSYNC = Process.find_executable("rsync")

  # A scratch directory of the test's own, so nothing is left behind.
  private def with_root(&)
    root = File.join(Dir.tempdir, "openrsync-ssm-line-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    begin
      yield root
    ensure
      FileUtils.rm_rf(root)
    end
  end

  # A session that stages into the same scratch directory.
  private def with_session(&)
    with_root do |root|
      settings = Ssm::Settings.new("i-test", staging_dir: File.join(root, "stage"),
        bridge_path: Bridge.path)
      yield settings, root
    end
  end

  # A program that prints its own argv - the program word first - one word per
  # line: what the target ran, readable back through the transport.
  private def word_printer(root : String) : String
    path = File.join(root, "print-argv")
    File.write(path, "#!/bin/sh\nprintf '%s\\n' \"$0\"\nfor word in \"$@\"; do printf '%s\\n' \"$word\"; done\n")
    File.chmod(path, 0o755)
    path
  end

  # A source tree for rsync to push, and the argument that names it.
  private def source_tree(root : String) : String
    source = File.join(root, "src")
    Dir.mkdir_p(source)
    File.write(File.join(source, "a.txt"), "hi\n")
    "#{source}/"
  end

  # Runs *command* over a stand-in session and returns the words the target
  # ran it with.
  private def argv_of(settings : Ssm::Settings, command : String) : Array(String)
    transport = Ssm::Transport.new(settings) { LocalChannel.open }
    io = transport.open(command)
    out = IO::Memory.new
    buffer = Bytes.new(64 * 1024)
    while (count = io.read(buffer)) > 0
      out.write(buffer[0, count])
    end
    outcome = transport.finish
    transport.close

    assert_equal 0, outcome.status, outcome.stderr
    out.to_s.lines
  end

  # What stock rsync puts on a remote command line for *args*: it is run with a
  # logging stand-in for ssh, which records the words it was handed and fails
  # the connection. Returns the host word and the words after it.
  private def measure_rsync(root : String, args : Array(String)) : {String, Array(String)}
    binary = RSYNC
    return {"", [] of String} unless binary

    log = File.join(root, "argv-#{Random::Secure.hex(4)}.log")
    stand_in = File.join(root, "rsh-#{Random::Secure.hex(4)}.sh")
    File.write(stand_in,
      "#!/bin/sh\nfor word in \"$@\"; do printf '%s\\n' \"$word\"; done >> #{Ssm::Shell.quote(log)}\n")
    File.chmod(stand_in, 0o755)
    Process.run(binary, ["-e", stand_in] + args,
      output: Process::Redirect::Close, error: Process::Redirect::Close)

    words = File.exists?(log) ? File.read_lines(log) : [] of String
    host = words.first? || ""
    {host, words[1..]? || [] of String}
  end

  # The caller's line, with the core's `rsync` program word replaced by the one
  # program this test's target really runs.
  private def with_program(command : String, printer : String) : String
    command.sub(Ssm::Shell.quote("rsync"), Ssm::Shell.quote(printer))
  end

  # A line built from the core, carrying a source path with a space and a quote
  # in it: the target's shell sees the words the core wrote, not a split of
  # them.
  def test_a_core_built_line_reaches_the_target_word_for_word
    with_session do |settings, root|
      printer = word_printer(root)
      sources = [File.join(root, "src dir/it's here/")]
      options = OpenRsyncCrystalCore::Options.new(recursive: true, preserve_perms: true)
      line = Ssm::Command.build(options, :receiver, sources: sources, protocol: 31)
      # The same words again from the core, with the pairing `Command` reports
      # rather than the builder's own default.
      expected = OpenRsyncCrystalCore::ServerArgs.build(options, :receiver,
        sources: sources, protocol: 31, inc_recurse: line.inc_recurse?)
      expected[0] = printer

      assert_equal expected, argv_of(settings, with_program(line.command, printer))
    end
  end

  # rsync's own line, spliced the way `Transport` splices it: nothing between
  # its bytes and the target's argv may change them.
  def test_a_stock_rsync_line_reaches_the_target_word_for_word
    skip "stock rsync is not on PATH" unless RSYNC
    with_session do |settings, root|
      printer = word_printer(root)
      source = source_tree(root)
      host, words = measure_rsync(root, ["-a", source, "fakehost:/srv/dest/"])
      skip "stock rsync wrote no remote command line" if words.empty?

      assert_equal "fakehost", host
      assert_equal "rsync", words.first
      command = Ssm::Shell.quote(printer) + " " + words[1..].join(' ')
      assert_equal [printer] + words[1..], argv_of(settings, command)
    end
  end

  # The two shapes a session has to carry, measured on the stock binary.
  #
  # `--secluded-args` is the interesting one for a byte-stream transport: the
  # command line stops at `-s` and the full stop and paths travel over the
  # connection instead, which is the protocol this shard forwards rather than a
  # word any target shell sees. `--append-verify` is here because rsync spells
  # it by writing `--append` twice, which is the sort of repetition a splicer
  # must not "tidy up".
  def test_the_shapes_stock_rsync_writes_for_a_session_to_carry
    skip "stock rsync is not on PATH" unless RSYNC
    with_root do |root|
      source = source_tree(root)
      _, plain = measure_rsync(root, ["-a", source, "fakehost:/srv/dest dir/"])
      _, secluded = measure_rsync(root, ["-a", "-s", source, "fakehost:/srv/dest/"])
      _, appending = measure_rsync(root, ["-a", "--append-verify", source, "fakehost:/srv/dest/"])
      skip "stock rsync wrote no remote command line" if plain.empty? || secluded.empty? || appending.empty?

      # The full stop and the paths are what `-s` moves onto the connection,
      # and a spaced path is one escaped word rather than two.
      assert_includes plain, "."
      assert_includes plain, "/srv/dest\\ dir/"
      refute_includes secluded, "."
      refute secluded.any?(&.includes?("/srv/"))
      assert secluded.any?(&.starts_with?("-s"))

      assert_equal 2, appending.count("--append")
    end
  end
end
