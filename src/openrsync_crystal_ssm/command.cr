require "openrsync-crystal-core/openrsync_crystal_core"

module OpenRsyncCrystalSsm
  # The remote command line, built by the core and quoted for the target's
  # shell.
  #
  # An SSM target runs a login shell, so the words the peer's `rsync --server`
  # is started with travel as shell source: `Runner` splices the line after the
  # bridge and that shell splits it again. Which words there are is the core's
  # `ServerArgs` builder (openrsync `fargs_cmdline()`); this module adds only
  # the quoting, so a path with a space, a quote or a `$` reaches the peer as
  # the one word it is.
  #
  # It is the library's way to a command line. A caller that drives this
  # transport as rsync's `--rsh` never comes through here: rsync builds its own
  # remote command and hands it over already quoted, and `Transport.connect`
  # splices it verbatim.
  #
  # Two of the core's parameters are session matters rather than file ones, and
  # both are spelled exactly as stock rsync 3.5.0 spells them (measured through
  # a logging stand-in for ssh):
  #
  # - `inc_recurse` is the `i` letter in the `-e` capability string, which is
  #   what asks the peer for a chunked file list.
  # - `protect_args` stops the command line at `-s`; everything past it - the
  #   full stop and the paths - travels over the connection instead, which is
  #   what `Line#arguments` is for.
  #
  # A named checksum is not a word here: it lives on `Options#checksum_choice`
  # and the core writes `--checksum-choice=NAME` (and drops the `v` letter that
  # would otherwise ask for the name lists) from that field.
  module Command
    extend self

    # The protocol a caller gets when it names none: the core's own default,
    # which is the version whose command line this builder can promise.
    DEFAULT_PROTOCOL = OpenRsyncCrystalCore::Session::DEFAULT_PROTOCOL

    # One command line: the words as the target's shell receives them, the
    # words a `--secluded-args` run sends over the connection instead, and the
    # answer to the one question the peer's command line and this side's
    # session have to agree on.
    record Line,
      # The remote command, each word quoted for the target's shell: pass it to
      # `Transport.connect`.
      command : String,

      # The words to hand `Handshake.client(arguments:)`, with rsync's own
      # `rsync` placeholder in front. Empty unless `protect_args` asked for
      # them, and nothing else may carry them: the peer waits for a list that
      # never comes otherwise.
      arguments : Array(String),

      # Whether the `i` letter went out. `Session` has to be built with the
      # same answer (`inc_recurse_requested:`), because a peer that announces
      # `CF_INC_RECURSE` unasked is a layout this side would misread.
      inc_recurse : Bool do
      # Whether this line asked for a chunked file list.
      def inc_recurse? : Bool
        @inc_recurse
      end

      # Whether the tail of the command line travels over the connection, which
      # is what a non-empty `arguments` means.
      def secluded_args? : Bool
        !@arguments.empty?
      end
    end

    # Builds the remote command line for *mode*, which is *this* side's role:
    # `:sender` for a push (the remote end receives) and `:receiver` for a pull
    # (the remote end sends).
    #
    # *inc_recurse* is left to the options when it is nil, which is what rsync
    # does: `Options#inc_recurse?` is its own `set_allow_inc_recurse()`, and it
    # is what disarms the letter for a delete timing or a file-list shape that
    # cannot take a list arriving mid-transfer. A caller that overrides it is
    # on its own, and must give the session the same answer either way
    # (`Line#inc_recurse?` reports what was used).
    def build(options : OpenRsyncCrystalCore::Options, mode : Symbol, *,
              sources : Array(String) = [] of String,
              sink : String? = nil,
              verbose : Int32 = 0,
              protocol : Int32 = DEFAULT_PROTOCOL,
              inc_recurse : Bool? = nil,
              protect_args : Bool = false) : Line
      # The core's rule is the reference's own asymmetry, so it is asked with
      # the direction this line runs in: a receiving side loses the letter for a
      # delete timing that cannot take a list arriving mid-transfer, a sending
      # side does not.
      chunked = inc_recurse.nil? ? OpenRsyncCrystalCore::ServerArgs.asks_for_inc_recurse?(
        options, protocol, OpenRsyncCrystalCore::TransferRole.for(mode)) : inc_recurse
      argv = OpenRsyncCrystalCore::ServerArgs.build(options, mode,
        sources: sources, sink: sink, verbose: verbose, protocol: protocol,
        inc_recurse: chunked, protect_args: protect_args)
      # The two calls belong together: `-s` is on the line above and the words
      # it displaced are these, so a caller that takes one takes both.
      arguments = if protect_args
                    OpenRsyncCrystalCore::ServerArgs.protected_arguments(options, mode,
                      sources: sources, sink: sink)
                  else
                    [] of String
                  end
      Line.new(quote(argv), arguments, chunked)
    end

    # The words quoted one by one and joined, the way the target's shell splits
    # them again. `Shell.quote` is stricter than the core's own remote-word
    # quoting - it single-quotes every word rather than only what needs it -
    # which reads the same to a shell and is one rule to keep in mind instead
    # of two.
    def quote(argv : Array(String)) : String
      argv.map { |word| Shell.quote(word) }.join(' ')
    end
  end
end
