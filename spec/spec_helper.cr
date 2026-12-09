require "minitest/autorun"
require "../src/openrsync_crystal_ssm"
require "krikri-aws-ssm/testing"

alias Ssm = OpenRsyncCrystalSsm

# The target-side binary the transport specs upload: the sibling shard's
# build.
#
# A plain clone of this shard has that checkout beside it. A git worktree does
# not, so the caller can name the binary in `OPENRSYNC_SSM_BRIDGE` - the
# variable the live half already reads - and the search also tries the
# directory the worktree's checkout lives in.
module Bridge
  extend self

  # Environment name for the caller's own build.
  ENV_PATH = "OPENRSYNC_SSM_BRIDGE"

  # Where a build sits relative to a checkout of this shard.
  SIBLING = File.join("ssm-pipe-bridge", "bin", "ssm-pipe-bridge")

  # The checkout this suite belongs to.
  CHECKOUT = File.expand_path(File.join(__DIR__, "..", ".."))

  # Every place the binary can be, nearest first: the caller's own pick, the
  # sibling of this checkout, then the sibling of the checkout a worktree of
  # this shard belongs to.
  def candidates : Array(String)
    [
      ENV[ENV_PATH]?,
      File.join(CHECKOUT, SIBLING),
      File.expand_path(File.join(CHECKOUT, "..", SIBLING)),
    ].compact
  end

  # The first candidate that exists, or nil.
  def find : String?
    candidates.find { |path| File.exists?(path) }
  end

  # The binary, or a failure that names every path that was tried.
  def path : String
    find || raise "build the bridge first: (cd ../ssm-pipe-bridge && shards build), " \
                  "or name one in #{ENV_PATH}; tried #{candidates.join(", ")}"
  end
end

# A session replaced by a local pty running the same shell a real target runs:
# preparing it, uploading through it, launching the runner and pumping framed
# bytes all happen for real, only without a gateway in between.
class LocalChannel < Ssm::Channel
  getter master : IO::FileDescriptor

  def initialize(@pty : KrikriAwsSsm::Testing::Pty, @process : Process)
    @master = pty.master
    @buffer = Bytes.new(64 * 1024)
  end

  # The shell's HOME, when the caller needs to read what the shell writes
  # there. An interactive bash keeps its history in `$HOME/.bash_history`, so a
  # spec that measures the history has to own the HOME - and the caller's own
  # HISTFILE is dropped, or a CI host that points it somewhere else would hide
  # the very thing being measured.
  def self.open(home : String? = nil) : LocalChannel
    pty = KrikriAwsSsm::Testing::Pty.new
    env = Hash(String, String?).new
    if home
      env["HOME"] = home
      env["HISTFILE"] = nil
    end
    process = Process.new("/bin/bash",
      input: pty.slave, output: pty.slave, error: pty.slave, env: env)
    pty.close_slave
    new(pty, process)
  end

  def write(text : String) : Nil
    @master.write(text.to_slice)
    @master.flush
  end

  def read? : Bytes?
    count = @master.read(@buffer)
    return if count.zero?

    @buffer[0, count].dup
  rescue IO::Error
    nil
  end

  def closed? : Bool
    @master.closed?
  end

  # Ends the shell the way a user does, so its own exit path runs: an
  # interactive bash writes its history file there, which is what `close`
  # cannot observe because a signalled shell writes nothing.
  def exit_shell(timeout : Time::Span = 10.seconds) : Nil
    write("exit\n")
    deadline = Time.instant + timeout
    until @process.terminated?
      break if Time.instant > deadline
      sleep 10.milliseconds
    end
    @process.wait rescue nil
  end

  # An interactive shell ignores SIGTERM, so ending this stand-in session
  # needs the signal that cannot be ignored.
  def close : Nil
    @process.signal(Signal::KILL) rescue nil
    @process.wait rescue nil
    @pty.close unless @pty.master.closed?
  end
end
