require "./spec_helper"

# The remote command line a library caller gets: the core decides which words
# there are, this shard quotes them for the target's shell, and the two knobs
# that are session matters rather than file ones are forwarded as rsync spells
# them.
class CommandTest < Minitest::Test
  # What `rsync -a` asks for: every attribute flag plus recursion.
  private def archive : OpenRsyncCrystalCore::Options
    OpenRsyncCrystalCore::Options.new(
      recursive: true, preserve_links: true, preserve_perms: true,
      preserve_times: true, preserve_gids: true, preserve_uids: true,
      devices: true, specials: true)
  end

  # The line is the core's argv, word for word, with each word quoted: nothing
  # here may decide which words exist.
  def test_the_line_is_the_core_argv_quoted_for_the_target_shell
    options = archive
    line = Ssm::Command.build(options, :sender, sink: "/srv/dest/")
    core = OpenRsyncCrystalCore::ServerArgs.build(options, :sender, sink: "/srv/dest/")

    assert_equal core.map { |word| Ssm::Shell.quote(word) }.join(' '), line.command
    assert line.command.starts_with?(Ssm::Shell.quote("rsync") + " " + Ssm::Shell.quote("--server"))
  end

  # The target is a login shell, so a word with a space in it has to arrive
  # as the one word it is. The core leaves the paths bare when it builds for a
  # local fork; quoting them is what this shard adds.
  def test_a_path_with_a_space_or_a_quote_is_one_quoted_word
    line = Ssm::Command.build(archive, :receiver, sources: ["/srv/a dir/it's here/"])

    assert_includes line.command, Ssm::Shell.quote("/srv/a dir/it's here/")
    refute_includes line.command, "/srv/a dir/it's here/ "
  end

  # A push asks the peer to receive and a pull asks it to send: the one word
  # that tells them apart.
  def test_a_pull_asks_for_the_sender_and_a_push_does_not
    pull = Ssm::Command.build(archive, :receiver, sources: ["/srv/src/"])
    push = Ssm::Command.build(archive, :sender, sink: "/srv/dest/")

    assert_includes pull.command, Ssm::Shell.quote("--sender")
    refute_includes push.command, Ssm::Shell.quote("--sender")
    assert_includes pull.command, Ssm::Shell.quote("/srv/src/")
    assert_includes push.command, Ssm::Shell.quote("/srv/dest/")
  end

  # `i` is the letter that asks for a chunked file list, and the answer has to
  # reach the session too: `Line#inc_recurse?` is what the caller gives
  # `Session.new(inc_recurse_requested:)`.
  def test_incremental_recursion_is_asked_for_when_the_options_allow_it
    line = Ssm::Command.build(archive, :sender, sink: "/d/", protocol: 31)

    assert line.inc_recurse?
    assert_includes line.command, "-e.ifxCv"
  end

  # rsync's own disarm list, which is asymmetric: a delete timing that needs the
  # whole list in hand takes the letter from a *receiving* side (a pull) and
  # leaves a sending side's alone, because only that side's own generator needs
  # the list before its first byte.
  def test_a_delete_timing_that_needs_the_whole_list_disarms_a_pull_only
    before = archive.copy_with(del: OpenRsyncCrystalCore::DeleteMode::Before)
    pulled = Ssm::Command.build(before, :receiver, sources: ["/s/"], protocol: 31)

    refute pulled.inc_recurse?
    refute_includes pulled.command, "-e.ifxCv"

    pushed = Ssm::Command.build(before, :sender, sink: "/d/", protocol: 31)
    assert pushed.inc_recurse?
    assert_includes pushed.command, "-e.ifxCv"
  end

  # Below protocol 30 there is no capability string to put the letter in, and
  # a caller's own answer wins over the options either way.
  def test_the_letter_needs_protocol_30_and_can_be_withheld_by_the_caller
    low = Ssm::Command.build(archive, :sender, sink: "/d/", protocol: 27)
    withheld = Ssm::Command.build(archive, :sender, sink: "/d/", protocol: 31, inc_recurse: false)

    refute low.inc_recurse?
    refute withheld.inc_recurse?
    refute_includes withheld.command, "-e.ifxCv"
  end

  # `--secluded-args`: the line stops at `-s` and everything past it travels
  # over the connection, so the caller has to have both halves.
  def test_secluded_args_cuts_the_line_and_names_the_words_that_moved
    line = Ssm::Command.build(archive, :sender, sink: "/srv/dest/", protect_args: true)

    assert line.secluded_args?
    assert_equal ["rsync", ".", "/srv/dest/"], line.arguments
    assert line.command.ends_with?(Ssm::Shell.quote("-s"))
    refute_includes line.command, Ssm::Shell.quote("/srv/dest/")
    refute_includes line.command, Ssm::Shell.quote(".")
  end

  # A line without `-s` has nobody to send the words to, and a peer left
  # waiting for a list that never comes is a hung transfer.
  def test_a_plain_line_carries_no_secluded_arguments
    line = Ssm::Command.build(archive, :sender, sink: "/srv/dest/")

    assert_equal [] of String, line.arguments
    refute line.secluded_args?
  end

  # A named checksum is a word the core writes from the options, and naming
  # one drops the `v` letter that would otherwise ask for the name lists.
  def test_a_named_checksum_travels_as_words_and_drops_the_v_letter
    named = archive.copy_with(checksum_choice: OpenRsyncCrystalCore::Checksum::Algorithm::XXH64)
    line = Ssm::Command.build(named, :sender, sink: "/d/", protocol: 31)

    assert_includes line.command, Ssm::Shell.quote("--checksum-choice")
    assert_includes line.command, Ssm::Shell.quote("xxh64")
    assert_includes line.command, "-e.ifxC"
    refute_includes line.command, "-e.ifxCv"
  end
end
