require "./spec_helper"

class StagingTest < Minitest::Test
  def test_the_directory_is_per_user_under_the_root
    assert_equal "/var/tmp/.ec2-user-openrsync-ssm",
      Ssm::Staging.directory("ec2-user")
    assert_equal "/srv/scratch/.deploy-openrsync-ssm",
      Ssm::Staging.directory("deploy", "/srv/scratch")
  end

  # Content-hashed: a newer controller binary uploads under a new name rather
  # than a stale copy being run.
  def test_the_bridge_name_carries_its_digest
    assert_equal "ssm-pipe-bridge-0123456789abcdef", Ssm::Staging.bridge_name("0123456789abcdef")
  end

  def test_the_check_script_is_ready_missing_or_unsafe
    script = Ssm::Staging.check_script("/var/tmp/.u-openrsync-ssm",
      "/var/tmp/.u-openrsync-ssm/ssm-pipe-bridge-abc")

    # Symlinks and foreign ownership are refused before anything is written.
    assert_includes script, "[ -L \"$D\" ]"
    assert_includes script, "stat -c %u"
    assert_includes script, "exit #{Ssm::Staging::UNSAFE}"
    assert_includes script, "exit #{Ssm::Staging::MISSING}"
    # Only the per-user directory is chmodded: the base is root-owned on a
    # stock target (`/var/tmp`), and a root-owned base is exactly where the
    # documented default lives.
    assert_includes script, "chmod 711 '/var/tmp/.u-openrsync-ssm'"
    refute_includes script, "chmod 711 '/var/tmp'"
    # A stale run's leftovers are pruned.
    assert_includes script, "-mmin +60"
  end

  # The upload builds the file beside its target and renames it, so a partial
  # upload is never runnable, and the decoded bytes arrive through a here-doc
  # whose lines fit a pty's canonical limit.
  def test_the_upload_script_writes_beside_and_renames
    path = File.join(Dir.tempdir, "openrsync-ssm-staging-#{Random::Secure.hex(4)}")
    File.write(path, "#!/bin/sh\necho hi\n")
    begin
      script = Ssm::Staging.upload_script(path, "/var/tmp/.u/run.sh", 0o700)

      assert_includes script, "base64 -d > '/var/tmp/.u/run.sh.part'"
      assert_includes script, "chmod 700 '/var/tmp/.u/run.sh.part'"
      assert_includes script, "mv -f '/var/tmp/.u/run.sh.part' '/var/tmp/.u/run.sh'"
      script.each_line { |line| assert line.bytesize < 4096 }
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  def test_taking_a_file_waits_for_it_then_reads_and_removes_it
    script = Ssm::Staging.take_file_script("/x/status")

    # The runner writes the status from its EXIT trap after a short drain
    # delay, so the reader waits for it rather than calling it missing.
    assert_includes script, "while [ ! -e '/x/status' ]"
    assert_includes script, "sleep 0.5"
    assert_includes script, "cat '/x/status' 2>/dev/null && rm -f '/x/status'"
  end
end
