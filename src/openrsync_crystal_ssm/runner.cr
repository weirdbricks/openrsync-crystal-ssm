module OpenRsyncCrystalSsm
  # The shell source this side writes into a session.
  #
  # Three steps, in order: prepare the shell so a binary protocol can follow at
  # all, stage the bridge binary and the runner script, then launch the runner
  # and hand the session over to it.
  module Runner
    extend self

    # Environment names the launch line exports. The runner script reads them
    # from its own environment, so nothing has to be spliced into the script's
    # source and nothing secret reaches a command line.
    START_A     = "SSM_PIPE_START_A"
    START_B     = "SSM_PIPE_START_B"
    STATUS_PATH = "SSM_PIPE_STATUS"
    STDERR_PATH = "SSM_PIPE_STDERR"

    # Bash, because the runner uses `trap ... EXIT` and here-documents the way
    # bash reads them; a session's default shell is usually bash but not always.
    SHELL = "/bin/bash"

    # Prepares an interactive shell: no prompt, no echo, no CR/LF translation,
    # then a marker the caller waits for. Nothing binary may be written before
    # that marker arrives, because until then the pty is still canonical and
    # would truncate at MAX_CANON and split at every LF.
    #
    # The marker travels as two words: this line is written while the pty still
    # echoes, so the echo of the command must not contain the concatenated
    # marker the caller waits for.
    #
    # The shell's history file belongs in this list for the same reason the
    # prompt does: this shell is interactive, so every later line - the staging
    # check, the base64 here-documents, the launch - is a line typed at it, and
    # with stock defaults bash keeps those in `~/.bash_history`, where a couple
    # of transfers push the target user's own commands out for good.
    # `HISTFILE=/dev/null` rather than `set +o history`: the session shell is
    # not always bash, and an option a shell does not know would print an error
    # into the pty before the marker, while a variable assignment is valid in
    # every shell (bash then writes its history to the null device on exit). It
    # goes first, because it has to be in effect before any staging line is
    # typed.
    def prepare_line(first : String, second : String) : String
      String.build do |io|
        io << "HISTFILE=/dev/null; "
        io << "stty -echo 2>/dev/null; unset PROMPT_COMMAND; PS1=''; PS2=''; export TERM=dumb; "
        io << "stty -onlcr 2>/dev/null; "
        io << "printf '%s%s\\n' " << Shell.quote(first) << ' ' << Shell.quote(second)
      end
    end

    # The launch line: the environment the runner reads, then the script.
    def launch_line(script : String, bridge : String, status_path : String,
                    stderr_path : String, start_a : String, start_b : String) : String
      String.build do |io|
        io << START_A << '=' << Shell.quote(start_a) << ' '
        io << START_B << '=' << Shell.quote(start_b) << ' '
        io << STATUS_PATH << '=' << Shell.quote(status_path) << ' '
        io << STDERR_PATH << '=' << Shell.quote(stderr_path) << ' '
        io << "exec " << SHELL << ' ' << Shell.quote(script)
      end
    end

    # The runner script. *command* is the remote command as a remote shell
    # would receive it, already quoted by whoever built it (the core's server
    # argv builder does), and *bridge* is the staged binary's path.
    def script(command : String, bridge : String) : String
      quoted_bridge = Shell.quote(bridge)
      String.build do |io|
        # The agent does not deliver an ExitCode payload for every session, so
        # the status is recorded in a file the caller reads afterwards; it can
        # never be printed, because everything on this stream is protocol data
        # from the marker on. The trap's own failures are silenced for the same
        # reason.
        io << %q(trap 'rc=$?; (umask 077; printf "%d\n" "$rc" > "$SSM_PIPE_STATUS") 2>/dev/null' EXIT) << '\n'
        io << "rm -f \"$0\"\n"
        io << "BRIDGE=" << quoted_bridge << '\n'
        # The probe catches an exec-format or loader failure (a foreign-arch or
        # corrupt build) while text can still reach the caller.
        io << "if ! OUT=$(\"$BRIDGE\" --probe 2>&1); then "
        io << "echo \"ssm-pipe-bridge: cannot execute $BRIDGE: $OUT\" >&2; exit 126; fi\n"
        # Raw mode is what makes a binary protocol possible at all. If it
        # cannot be enabled, fail before the marker: the client must never
        # start writing binary into a canonical terminal.
        io << "stty raw -echo 2>/dev/null || exit 125\n"
        io << "printf '\\n%s%s\\n' \"$SSM_PIPE_START_A\" \"$SSM_PIPE_START_B\"\n"
        # Not exec'd: the shell has to survive to run the EXIT trap. The launch
        # line execs this script, so the session closes when it finishes.
        io << "\"$BRIDGE\" " << command << " 2>/dev/null\n"
        # Give the agent a moment to drain the pty after the command exits, or
        # a pull can lose its tail, then exit with the command's status so the
        # trap records it.
        io << "rc=$?; sleep 1; exit $rc\n"
      end
    end

    # The marker the runner prints right before the bridge starts. Its two
    # halves travel separately, so an echoed launch line can never contain the
    # concatenated marker and be mistaken for it.
    def start_marker(a : String, b : String) : Bytes
      "\n#{a}#{b}\n".to_slice
    end
  end
end
