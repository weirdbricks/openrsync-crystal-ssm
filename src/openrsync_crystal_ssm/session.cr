module OpenRsyncCrystalSsm
  # The session seam: everything the transport needs from an SSM session, and
  # nothing about AWS.
  #
  # A session is an interactive shell: writing means writing shell source, and
  # reading means taking whatever the shell (or the program it runs) printed.
  # The specs stand a local pty behind the same interface, so the sequencing
  # this transport implements is tested without a gateway.
  abstract class Channel
    # Shell source for the target. The caller adds the newline.
    abstract def write(text : String) : Nil

    # The next bytes the session produced, or nil once it closed and drained.
    abstract def read? : Bytes?

    # Whether the session is still alive.
    abstract def closed? : Bool

    # Ends the session. Safe to call twice.
    abstract def close : Nil
  end

  # A session through the SSM data channel, framed and encrypted by
  # `krikri-aws-ssm`. This side never sees the wire: it writes shell source and
  # reads the merged stdout.
  class AwsChannel < Channel
    # Stderr the session carried, kept apart from the protocol stream. A
    # session merges both, so the split is by *when*: whatever arrives after
    # the start marker is protocol data, and this collects what a probe or a
    # failed launch printed before it.
    getter stderr : String

    @session : KrikriAwsSsm::Session
    @closed : Bool

    def initialize(@session : KrikriAwsSsm::Session)
      @stderr = ""
      @closed = false
    end

    # Opens one session for *settings*. The credentials come from the standard
    # AWS chain the client implements, the same way the CLI did.
    def self.open(settings : Settings) : AwsChannel
      new(KrikriAwsSsm::Session.open(settings.session_settings))
    rescue ex : Exception
      raise Error.new("cannot open an SSM session to #{settings.target}: #{ex.message}")
    end

    def write(text : String) : Nil
      @session.write(text)
    rescue ex : Exception
      raise Error.new("SSM session to the target died while writing: #{ex.message}")
    end

    def read? : Bytes?
      while output = @session.read?
        next unless output.stream.stdout?
        return output.bytes
      end
      nil
    rescue ex : Exception
      raise Error.new("SSM session to the target died while reading: #{ex.message}")
    end

    def closed? : Bool
      @closed || @session.closed?
    end

    # The session's own exit status, when the agent delivered one. Not every
    # agent does, which is why the runner records its status in a file too.
    def exit_code : Int32?
      @session.exit_code
    end

    def close : Nil
      return if @closed

      @closed = true
      @session.terminate
    rescue
      # Closing a session that already died is not an error.
    end
  end
end
