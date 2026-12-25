require "random/secure"
require "base64"

module OpenRsyncCrystalSsm
  # One rsync transfer over one SSM target.
  #
  # The sequence is the one a session forces, and every step is ordered:
  #
  # 1. open a session and prepare its shell (no echo, no prompt, no CR/LF),
  # 2. stage the bridge binary and the runner script, content-hashed so a
  #    newer controller never runs a stale copy,
  # 3. launch the runner, which switches the pty to raw mode and prints a start
  #    marker, and only then write protocol bytes,
  # 4. pump the protocol through the framed pipe,
  # 5. read the exit status from the file the runner's trap wrote, over a fresh
  #    session (the pipe replaced the session's shell).
  class Transport
    # What one transfer left behind.
    record Outcome,
      status : Int32,
      stderr : String,
      dropped : Int64 = 0_i64 do
      def ok? : Bool
        status.zero?
      end
    end

    # The status ssh reports when it could not run the remote command at all,
    # which is what a transport failure looks like to rsync.
    SSH_FAILURE = 255

    # Status the runner uses for an exec-format or loader failure of the bridge.
    BRIDGE_UNEXECUTABLE = 126

    # Status the runner uses when the pty would not go raw.
    NOT_A_TERMINAL = 125

    # Idle cap status, rsync's own timeout code.
    TIMEOUT_STATUS = 124

    @settings : Settings
    @channel : Channel?
    @pipe : Pipe?
    @stderr : String
    @start_marker : String

    # How a session is opened. The default is a real SSM session; a spec hands
    # in a local pty running the same scripts, so the sequencing is tested
    # without a gateway.
    alias ChannelFactory = -> Channel

    def initialize(@settings : Settings, &@factory : ChannelFactory)
      @stderr = ""
      @start_marker = ""
    end

    def initialize(@settings : Settings)
      @factory = -> { AwsChannel.open(@settings).as(Channel) }
      @stderr = ""
      @start_marker = ""
    end

    # Opens a transfer for *command* (the remote server command line, already
    # quoted for a remote shell), yields the stream the core speaks on, then
    # finishes the session and reports what it left. This is the bridge
    # path's entry point; the smux path is `PortTransport.connect`, which
    # takes the core's `Options` because a daemon has no shell to quote for.
    def self.connect(settings : Settings, command : String, & : IO ->) : Outcome
      transport = new(settings)
      begin
        io = transport.open(command)
        yield io
        transport.finish
      ensure
        transport.close
      end
    end

    # Stages everything, launches the runner and returns the protocol stream.
    def open(command : String) : Pipe
      channel = @factory.call
      @channel = channel
      prepare(channel)

      directory = Staging.directory(target_user(channel), @settings.staging_dir)
      bridge_remote = stage_bridge(channel, directory)
      script_remote = stage_runner(channel, directory, command, bridge_remote)

      pipe = Pipe.new(channel)
      @pipe = pipe
      launch(channel, script_remote, bridge_remote, directory)
      # Whatever followed the start marker is already protocol data. A launch
      # that never got that far leaves the pipe empty and reports its status
      # from the runner's file instead.
      pipe.preload(@prefix)
      @prefix = nil
      pipe
    end

    # Waits for the pipe to end and reads the runner's status file. A session
    # that died leaves the pipe's own end as the reason.
    def finish : Outcome
      channel = @channel
      raise Error.new("the transfer was never opened") unless channel

      # A launch that never printed its marker says why on the same stream
      # rsync is about to read, so that text is the diagnostic a caller needs.
      @stderr = @launch_text unless @started || @launch_text.empty?

      # Closing the writing side is what tells the bridge its input is over.
      @pipe.try(&.close_write)
      # Drain whatever the bridge still had buffered: a pull's last bytes can
      # arrive after the runner's command has exited.
      drain(channel)
      channel.close

      status = read_status
      Outcome.new(status, @stderr)
    end

    def close : Nil
      @channel.try(&.close)
      @channel = nil
    end

    # Runs the shell preparation and waits for its marker, so nothing binary is
    # written into a still-canonical terminal.
    private def prepare(channel : Channel) : Nil
      token = Random::Secure.hex(10)
      # Two halves, so the command's own echo cannot pass for the marker.
      first = "OPENRSYNC-SSM-"
      second = "#{token}-READY"
      channel.write(Runner.prepare_line(first, second) + "\n")
      read_until(channel, first + second)
    end

    # Stages the bridge binary if it is not already there, and returns its
    # remote path.
    private def stage_bridge(channel : Channel, directory : String) : String
      local = bridge_path
      unless File.exists?(local)
        raise Error.new("the bridge binary was not found at #{local}; build it with `shards build`")
      end

      digest = Staging.digest_of(local)
      remote = File.join(directory, Staging.bridge_name(digest))
      check = run_script(channel, Staging.check_script(directory, remote))
      case check[:status]
      when 0
        # Staged by an earlier run.
      when Staging::MISSING
        result = run_script(channel, Staging.upload_script(local, remote, 0o755))
        unless result[:status].zero?
          raise Error.new("cannot stage the bridge on the target#{detail(result)}")
        end
      else
        raise Error.new("the staging directory #{directory} is not usable#{detail(check)}")
      end
      remote
    end

    # Uploads the runner script and returns its remote path.
    private def stage_runner(channel : Channel, directory : String,
                             command : String, bridge : String) : String
      suffix = Random::Secure.hex(8)
      local = File.tempname("openrsync-ssm-runner", ".sh")
      remote = File.join(directory, "openrsync-ssm-runner-#{suffix}.sh")
      begin
        File.write(local, Runner.script(command, bridge))
        result = run_script(channel, Staging.upload_script(local, remote, 0o700))
        unless result[:status].zero?
          raise Error.new("cannot stage the runner on the target#{detail(result)}")
        end
      ensure
        File.delete(local) if File.exists?(local)
      end
      remote
    end

    # Writes the launch line and waits for the runner's start marker. The
    # marker's halves are random, so an echoed command line cannot produce it.
    private def launch(channel : Channel, script : String, bridge : String,
                       directory : String) : Nil
      token = Random::Secure.hex(10)
      start_a = "OPENRSYNC-SSM-PIPE-#{token}-"
      start_b = "START"
      @start_marker = start_a + start_b
      status_path = File.join(directory, "openrsync-ssm-status-#{Random::Secure.hex(8)}.txt")
      stderr_path = File.join(directory, "openrsync-ssm-stderr-#{Random::Secure.hex(8)}.txt")
      @status_path = status_path
      @stderr_path = stderr_path

      line = Runner.launch_line(script, bridge, status_path, stderr_path, start_a, start_b)
      channel.write(line + "\n")
      wait_for_start(channel, Runner.start_marker(start_a, start_b))
    end

    @status_path : String?
    @stderr_path : String?

    # Reads until the start marker arrives, keeping whatever the shell said
    # before it as the diagnostic a failed launch needs.
    private def wait_for_start(channel : Channel, marker : Bytes) : Nil
      seen = Bytes.empty
      loop do
        bytes = channel.read?
        if bytes.nil?
          # The runner failed before its marker (a probe, an `stty` a target
          # without a terminal refuses). Its status is in the file the trap
          # wrote, so this is a failed transfer, not a transport error: keep
          # what the target said and let the caller see the status.
          @launch_text = String.new(seen).scrub
          return
        end
        seen = seen + bytes
        if index = index_of(seen, marker)
          # The shell's own chatter before the marker (an echoed command line,
          # a warning) is only worth showing if the launch fails, so it is kept
          # aside instead of being reported as the target's stderr.
          @launch_text = String.new(seen[0, index]).scrub
          @prefix = seen[(index + marker.size)..]
          @started = true
          return
        end
        if seen.size > 8192
          # A shell that keeps talking is not a launch; keep the tail only.
          seen = seen[-4096, 4096]
        end
      end
    end

    @prefix : Bytes?
    @launch_text : String = ""
    @started : Bool = false

    # What the target printed before the pipe started, for a failed launch.
    private def launch_text : String
      @launch_text
    end

    # Bytes that arrived after the start marker; the pipe reads them first.
    def take_prefix : Bytes?
      prefix = @prefix
      @prefix = nil
      prefix
    end

    # Drains the session so the bridge is not blocked on a full pty, and keeps
    # any stderr a failed runner printed.
    private def drain(channel : Channel) : Nil
      while bytes = channel.read?
        next if bytes.empty?
      end
    rescue Error
      # A session that died while draining has nothing more to say.
    end

    # The runner's status: the file its trap wrote is authoritative, because
    # not every agent delivers an ExitCode payload; the session's own code is
    # the fallback.
    private def read_status : Int32
      status_path = @status_path
      unless status_path
        return SSH_FAILURE
      end
      stderr_path = @stderr_path || status_path

      channel = open_status_channel
      return SSH_FAILURE unless channel

      begin
        prepare(channel)
        status = read_status_file(channel, status_path)
        remote_stderr = read_remote_text(channel, stderr_path)
        unless remote_stderr.empty?
          @stderr = @stderr.empty? ? remote_stderr : "#{@stderr}\n#{remote_stderr}"
        end
        status || SSH_FAILURE
      ensure
        channel.close
      end
    end

    # A fresh session for reading the runner's files. A channel that cannot be
    # opened is the reason the status is unknown, so it is reported the way a
    # dead transport is.
    private def open_status_channel : Channel?
      @factory.call
    rescue ex : Error
      @stderr = ex.message.to_s
      nil
    end

    private def read_status_file(channel : Channel, path : String) : Int32?
      result = run_script(channel, Staging.take_file_script(path))
      return unless result[:status].zero?

      text = result[:output].strip
      text.split(/[\r\n]+/).first?.try(&.to_i?)
    end

    private def read_remote_text(channel : Channel, path : String) : String
      result = run_script(channel, Staging.take_file_script(path))
      result[:status].zero? ? result[:output].strip : ""
    end

    # Runs *source* as shell code and returns what it printed and its status.
    # The status travels in the same printf that prints the end marker, so a
    # script that prints a marker of its own cannot be mistaken for the end.
    private def run_script(channel : Channel, source : String,
                           timeout : Int32 = 120) : NamedTuple(output: String, status: Int32)
      token = Random::Secure.hex(10)
      marker = "OPENRSYNC-SSM-DONE-#{token}"
      # The source runs in a subshell: a session's shell is the one the pipe
      # needs later, so an `exit` in a script must not end it.
      channel.write("(\n")
      channel.write(source)
      channel.write("\n") unless source.ends_with?('\n')
      channel.write(")\n")
      channel.write("printf '\\n%d %s\\n' \"$?\" #{Shell.quote(marker)}\n")
      output = read_until(channel, marker, timeout)
      index = output.rindex(marker)
      return {output: output, status: SSH_FAILURE} unless index

      text = output[0, index]
      status = text.rstrip.split(/[\s\r\n]+/).last?.try(&.to_i?) || SSH_FAILURE
      {output: text, status: status}
    end

    # Reads until *marker* appears, with an idle cap. A marker that never
    # arrives is the transport's hang, not the peer's answer.
    private def read_until(channel : Channel, marker : String,
                           timeout : Int32 = 120) : String
      bytes = marker.to_slice
      seen = Bytes.empty
      deadline = Time.instant + timeout.seconds
      loop do
        if Time.instant > deadline
          raise Error.new("the target stopped answering (no #{marker} within #{timeout}s)")
        end
        chunk = channel.read?
        if chunk.nil?
          raise Error.new("the session ended before the target answered")
        end
        seen = seen + chunk
        break if index_of(seen, bytes)
      end
      String.new(seen).scrub
    end

    private def index_of(haystack : Bytes, needle : Bytes) : Int32?
      return if needle.empty? || haystack.size < needle.size

      last = haystack.size - needle.size
      (0..last).each do |offset|
        return offset if haystack[offset, needle.size] == needle
      end
      nil
    end

    # The bridge binary this side uploads: the caller's path, or the one
    # `shards build` produces in this shard's own tree.
    private def bridge_path : String
      if path = @settings.bridge_path
        return path
      end
      if path = ENV["SSM_PIPE_BRIDGE"]?
        return path
      end

      # Beside this program, the way a shipped tool is laid out, or in the
      # shard's own tree for a caller running from source.
      if exe = Process.executable_path
        candidate = File.join(File.dirname(exe), "ssm-pipe-bridge")
        return candidate if File.exists?(candidate)
      end

      File.expand_path(File.join(__DIR__, "..", "..", "..", "ssm-pipe-bridge", "bin", "ssm-pipe-bridge"))
    end

    # The login user the staging tree is per-: the session's own user, which is
    # what the tree is keyed by so two accounts on one host never share it.
    #
    # The value is fenced between two sentinels because the first exchange can
    # still carry prompt or continuation characters from the shell's own
    # start-up; only what sits between them is the name.
    private def target_user(channel : Channel) : String
      result = run_script(channel, %q(printf 'OPENRSYNCUSER%sOPENRSYNCEND\n' "$(id -un 2>/dev/null || echo unknown)"))
      if match = result[:output].match(/OPENRSYNCUSER([^\r\n]*)OPENRSYNCEND/)
        name = match[1].strip
        return name.empty? ? "unknown" : name
      end

      "unknown"
    end

    private def detail(result : NamedTuple(output: String, status: Int32)) : String
      text = result[:output].strip
      text.empty? ? " (exit #{result[:status]})" : ": #{text}"
    end

    private def detail(bytes : Bytes) : String
      text = String.new(bytes).scrub.strip
      text.empty? ? "" : ": #{text}"
    end
  end
end
