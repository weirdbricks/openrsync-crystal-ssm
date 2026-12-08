require "digest/sha256"
require "base64"

module OpenRsyncCrystalSsm
  # Where the bridge and the runner live on the target, and how they get there.
  #
  # The directory is per-user under a directory that survives a /tmp remount,
  # because that is where hardened targets keep scratch space and where /tmp is
  # often volatile. Everything is checked for symlinks and foreign ownership
  # before a byte is written: a pre-existing path a local user planted must not
  # become the binary this session runs.
  module Staging
    extend self

    # Byte count per base64 line, and the decoded bytes each line carries. A
    # pty's canonical input line limit is 4096 bytes, and the upload is a
    # here-document inside a shell, so lines stay well below it.
    BASE64_LINE = 3000

    # Exit status meaning "the staging path is not ours to use".
    UNSAFE = 75

    # Exit status meaning "the bridge is not staged yet, upload it".
    MISSING = 1

    # The staging directory for one user. `root` is the caller's override.
    def directory(target_user : String, root : String? = nil) : String
      base = root.nil? || root.empty? ? Settings::DEFAULT_STAGING_DIR : root
      File.join(base, ".#{target_user}-openrsync-ssm")
    end

    # The staged bridge's name: content-hashed, so a newer controller binary
    # uploads under a new name instead of a stale copy being run.
    def bridge_name(digest : String) : String
      "ssm-pipe-bridge-#{digest}"
    end

    # The first 16 hex characters of a build's digest, which is what names it.
    def digest_of(path : String) : String
      Digest::SHA256.hexdigest(File.read(path))[0, 16]
    end

    # Random suffix for the per-run script, status and stderr files.
    def run_suffix : String
      Random::Secure.hex(8)
    end

    # The script that reports whether the staging tree is usable and the bridge
    # staged: exit 0 ready, 1 missing, `UNSAFE` planted or foreign. `test -x`
    # alone would follow a planted symlink, so every component is checked.
    def check_script(directory : String, bridge : String) : String
      base = File.dirname(directory)
      q_base = Shell.quote(base)
      q_dir = Shell.quote(directory)
      q_bridge = Shell.quote(bridge)
      foreign = Shell.quote("staging path is foreign-owned or a symlink on this host")
      changed = Shell.quote("staging path changed owner mid-setup")
      unsafe_file = Shell.quote("staged bridge is a symlink, not a regular file, or foreign-owned")
      String.build do |io|
        # The base is only checked for a symlink: `/var/tmp` is root-owned on
        # every stock target, and the per-user directory built under it is what
        # must be ours. A base that had been replaced by a link could redirect
        # the tree, so the link check stays.
        io << "for D in " << q_base << ' ' << q_dir << "; do "
        io << "if [ -L \"$D\" ]; then "
        io << "echo " << foreign << " >&2; exit #{UNSAFE}; fi; done; "
        io << "if [ -e " << q_dir << " ] && [ \"$(stat -c %u " << q_dir << ")\" != \"$(id -u)\" ]; then "
        io << "echo " << foreign << " >&2; exit #{UNSAFE}; fi; "
        io << "mkdir -p " << q_dir << " || exit #{UNSAFE}; "
        io << "if [ -L " << q_dir << " ] || [ \"$(stat -c %u " << q_dir << ")\" != \"$(id -u)\" ]; then "
        io << "echo " << changed << " >&2; exit #{UNSAFE}; fi; "
        io << "chmod 711 " << q_dir << "; "
        # A run that died before its cleanup leaves files behind; an hour is
        # long enough that no live run is holding one.
        io << "for F in " << q_dir << "/ssm-pipe-bridge-* " << q_dir << "/openrsync-ssm-*; do "
        io << "[ \"$F\" = " << q_bridge << " ] && continue; "
        io << "[ -n \"$(find \"$F\" -maxdepth 0 -mmin +60 2>/dev/null)\" ] && rm -f \"$F\"; done; "
        io << "if [ -e " << q_bridge << " ]; then "
        io << "if [ -L " << q_bridge << " ] || [ ! -f " << q_bridge << " ] || [ \"$(stat -c %u " << q_bridge << ")\" != \"$(id -u)\" ]; then "
        io << "echo " << unsafe_file << " >&2; exit #{UNSAFE}; fi; "
        io << "exit 0; fi; exit #{MISSING}"
      end
    end

    # The shell source that writes *local_path*'s bytes to *remote_path* with
    # *mode*, base64-encoded line by line. The decoded file is built beside its
    # target and renamed into place, so a partial upload is never runnable.
    def upload_script(local_path : String, remote_path : String, mode : Int32) : String
      encoded = Base64.strict_encode(File.read(local_path))
      temp = "#{remote_path}.part"
      q_remote = Shell.quote(remote_path)
      q_temp = Shell.quote(temp)
      String.build do |io|
        io << "umask 077; base64 -d > " << q_temp << " <<'OPENRSYNC_SSM_EOF'\n"
        position = 0
        while position < encoded.size
          io << encoded[position, BASE64_LINE] << '\n'
          position += BASE64_LINE
        end
        io << "OPENRSYNC_SSM_EOF\n"
        io << "chmod " << mode.to_s(8) << ' ' << q_temp << " && mv -f " << q_temp << ' ' << q_remote << '\n'
      end
    end

    # The source that reads and removes the runner's status file.
    def take_file_script(path : String) : String
      quoted = Shell.quote(path)
      # The runner exits, and its EXIT trap writes the status, only after it has
      # given the agent a moment to drain the pty, so a reader that gets here
      # first must wait for the file instead of calling it missing: rsync's
      # server leaves that window open on every transfer. Ten half-seconds is
      # longer than the runner's own delay.
      #
      # Remove only after a successful read: a transport failure may still have
      # consumed the file, and the next attempt should find it rather than
      # nothing at all.
      String.build do |io|
        io << "i=0; while [ ! -e " << quoted << " ] && [ $i -lt 10 ]; do sleep 0.5; i=$((i+1)); done; "
        io << "cat " << quoted << " 2>/dev/null && rm -f " << quoted
      end
    end
  end
end
