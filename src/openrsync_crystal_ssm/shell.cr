module OpenRsyncCrystalSsm
  # Quoting for the target's shell. A session is an interactive shell, so every
  # word this side writes is shell source, not argv: one unquoted word would let
  # a path (or a peer-supplied name) run something.
  module Shell
    extend self

    # One word, single-quoted POSIX style. An embedded single quote is closed,
    # escaped and reopened, which is the only way to put one inside a
    # single-quoted word.
    def quote(word : String) : String
      "'#{word.gsub("'", "'\\''")}'"
    end
  end
end
