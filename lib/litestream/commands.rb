require "json"
require "open3"
require "rbconfig"
require "yaml"
require_relative "upstream"

module Litestream
  module Commands
    DEFAULT_DIR = File.expand_path(File.join(__dir__, "..", "..", "exe"))
    GEM_NAME = "litestream"

    # raised when the host platform is not supported by upstream litestream's binary releases
    UnsupportedPlatformException = Class.new(StandardError)

    # raised when the litestream executable could not be found where we expected it to be
    ExecutableNotFoundException = Class.new(StandardError)

    # raised when LITESTREAM_INSTALL_DIR does not exist
    DirectoryNotFoundException = Class.new(StandardError)

    # raised when a litestream command requires a database argument but it isn't provided
    DatabaseRequiredException = Class.new(StandardError)

    # raised when a litestream command fails
    CommandFailedException = Class.new(StandardError)

    # raised when a litestream command times out
    CommandTimeoutException = Class.new(CommandFailedException)

    module Output
      class << self
        def format(data)
          return "" if data.nil? || data.empty?

          headers = data.first.keys.map(&:to_s)
          widths = headers.map.with_index { |h, i|
            [h.length, data.map { |r| r[data.first.keys[i]].to_s.length }.max].max
          }

          format_str = widths.map { |w| "%-#{w}s" }.join("  ")
          ([headers] + data.map(&:values)).map { |row|
            sprintf(format_str, *row.map(&:to_s))
          }.join("\n")
        end
      end
    end

    class << self
      def platform
        [:cpu, :os].map { |m| Gem::Platform.local.send(m) }.join("-")
      end

      def executable(exe_path: DEFAULT_DIR)
        litestream_install_dir = ENV["LITESTREAM_INSTALL_DIR"]
        if litestream_install_dir
          if File.directory?(litestream_install_dir)
            unless @litestream_install_dir_noted
              warn "NOTE: using LITESTREAM_INSTALL_DIR to find litestream executable: #{litestream_install_dir}"
              @litestream_install_dir_noted = true
            end
            exe_path = litestream_install_dir
            exe_file = File.expand_path(File.join(litestream_install_dir, "litestream"))
          else
            raise DirectoryNotFoundException, <<~MESSAGE
              LITESTREAM_INSTALL_DIR is set to #{litestream_install_dir}, but that directory does not exist.
            MESSAGE
          end
        else
          if Litestream::Upstream::NATIVE_PLATFORMS.keys.none? { |p| Gem::Platform.match_gem?(Gem::Platform.new(p), GEM_NAME) }
            raise UnsupportedPlatformException, <<~MESSAGE
              litestream-ruby does not support the #{platform} platform
              Please install litestream following instructions at https://litestream.io/install
            MESSAGE
          end

          exe_file = Dir.glob(File.expand_path(File.join(exe_path, "*", "litestream"))).find do |f|
            Gem::Platform.match_gem?(Gem::Platform.new(File.basename(File.dirname(f))), GEM_NAME)
          end
        end

        if exe_file.nil? || !File.exist?(exe_file)
          raise ExecutableNotFoundException, <<~MESSAGE
            Cannot find the litestream executable for #{platform} in #{exe_path}

            If you're using bundler, please make sure you're on the latest bundler version:

                gem install bundler
                bundle update --bundler

            Then make sure your lock file includes this platform by running:

                bundle lock --add-platform #{platform}
                bundle install

            See `bundle lock --help` output for details.

            If you're still seeing this message after taking those steps, try running
            `bundle config` and ensure `force_ruby_platform` isn't set to `true`. See
            https://github.com/fractaledmind/litestream-ruby#check-bundle_force_ruby_platform
            for more details.
          MESSAGE
        end

        exe_file
      end

      # Replicate runs either as a child process or in the foreground, depending on the context.
      # The Puma plugin starts it as a child and gets its pid back; the rake task runs it in the
      # foreground and streams its output.
      def replicate(async: false, **argv)
        cmd = prepare("replicate", argv)
        begin
          run_replicate(cmd, async: async)
        rescue CommandFailedException
          raise
        rescue => error
          raise CommandFailedException, "Failed to execute `#{cmd.join(" ")}`: #{error.message}"
        end
      end

      def restore(database, **argv)
        raise DatabaseRequiredException, "database argument is required for restore command, e.g. litestream:restore -- --database=path/to/database.sqlite" if database.nil?

        execute("restore", argv, database, tabled_output: false)
      end

      def databases(**argv)
        execute("databases", argv)
      end

      def ltx(database, **argv)
        raise DatabaseRequiredException, "database argument is required for ltx command, e.g. litestream:ltx -- --database=path/to/database.sqlite" if database.nil?

        execute("ltx", argv, database)
      end

      # Litestream 0.5 filters `status` by the absolute database path, while
      # `ltx` and `restore` match the path as written in the config file, so a
      # relative path is expanded here to keep the documented
      # `--database=storage/production.sqlite3` form working.
      def status(database = nil, **argv)
        execute("status", argv, database && File.expand_path(database))
      end

      def generations(*)
        raise CommandFailedException, "`generations` was removed in Litestream 0.5; use `ltx` (see README, Upgrading from 0.3)"
      end

      def snapshots(*)
        raise CommandFailedException, "`snapshots` was removed in Litestream 0.5; use `ltx` (see README, Upgrading from 0.3)"
      end

      def wal(*)
        raise CommandFailedException, "`wal` was removed in Litestream 0.5; use `ltx` (see README, Upgrading from 0.3)"
      end

      private

      def execute(command, argv = {}, database = nil, tabled_output: true)
        argv = argv.stringify_keys
        timeout = argv.delete("timeout")
        output = if argv.delete("json")
          argv["-json"] = nil
          :json
        elsif tabled_output
          :table
        else
          :raw
        end

        cmd = prepare(command, argv, database)
        run(cmd, output: output, timeout: timeout)
      end

      def prepare(command, argv = {}, database = nil)
        ENV["LITESTREAM_REPLICA_BUCKET"] ||= Litestream.replica_bucket
        ENV["LITESTREAM_REPLICA_REGION"] ||= Litestream.replica_region
        ENV["LITESTREAM_REPLICA_ENDPOINT"] ||= Litestream.replica_endpoint
        ENV["LITESTREAM_ACCESS_KEY_ID"] ||= Litestream.replica_key_id
        ENV["LITESTREAM_SECRET_ACCESS_KEY"] ||= Litestream.replica_access_key

        args = {
          "--config" => Litestream.config_path.to_s
        }.merge(argv.stringify_keys).to_a.flatten.compact.map(&:to_s)
        cmd = [executable, command, *args, database].compact.map(&:to_s)
        puts cmd.inspect if ENV["DEBUG"]

        cmd
      end

      # Runs the command without a shell and returns its parsed stdout. A non-zero
      # exit raises with stderr. With a timeout, the command runs in its own
      # process group and is killed (TERM, then KILL) when the deadline passes.
      def run(cmd, output:, timeout: nil)
        stdin, stdout, stderr, wait_thread = Open3.popen3(*cmd, pgroup: true)
        stdin.close
        stdout_reader = Thread.new { stdout.read }
        stderr_reader = Thread.new { stderr.read }

        # The readers finish when the last process holding the pipes exits, so
        # waiting on them covers descendants the direct child may have left behind.
        unless wait_thread.join(timeout) && stdout_reader.join(timeout) && stderr_reader.join(timeout)
          kill_process_group("TERM", wait_thread.pid)
          wait_thread.join(1)
          kill_process_group("KILL", wait_thread.pid)
          wait_thread.join
          [stdout_reader, stderr_reader].each(&:join)
          raise CommandTimeoutException, "Failed to execute `#{cmd[1]}`: timed out after #{timeout} seconds"
        end

        status = wait_thread.value
        unless status.success?
          raise CommandFailedException, "Failed to execute `#{cmd[1]}` (exit status #{status.exitstatus}): #{stderr_reader.value.strip[0, 500]}"
        end

        case output
        when :json then parse_json(cmd, stdout_reader.value)
        when :table then parse_table(stdout_reader.value)
        else stdout_reader.value
        end
      ensure
        [stdout_reader, stderr_reader].each { |reader| reader&.join }
        [stdin, stdout, stderr].each { |io| io&.close unless io&.closed? }
      end

      # macOS answers EPERM rather than ESRCH when every process left in the
      # group has exited but not yet been reaped.
      def kill_process_group(signal, pid)
        Process.kill(signal, -pid)
      rescue Errno::ESRCH, Errno::EPERM
      end

      # Two opt-in restore skips (-if-db-not-exists when the output exists,
      # -if-replica-exists with no backups) exit 0 and print one logfmt line on
      # stdout instead of JSON. They come back as {"skipped" => true, "message" => ...}.
      def parse_json(cmd, stdout)
        stdout = stdout.strip
        return if stdout.empty?
        return JSON.parse(stdout) if stdout.start_with?("{", "[")

        skipped = stdout.match(/\Atime=\S+ level=\S+ msg=(?:"([^"]*)"|(\S+))/)
        return {"skipped" => true, "message" => skipped[1] || skipped[2]} if skipped

        raise CommandFailedException, "Unexpected output from `#{cmd[1]}`: #{stdout.lines.first.to_s.strip[0, 200]}"
      end

      # Litestream pads columns with at least two spaces, and some headers and
      # values hold a single one ("local txid", "231 kB", "no database").
      def parse_table(stdout)
        keys, *rows = stdout.strip.split("\n").map { _1.strip.split(/\s{2,}/) }
        return [] unless keys

        rows.map { keys.zip(_1).to_h }
      end

      # Async replication returns the pid of the litestream process itself so a
      # supervisor can signal and wait on it. Process.spawn is fork-and-exec in
      # one call, so the pid it returns is the one that becomes litestream. The
      # previous `exec(*cmd) if fork.nil?` also execs in a child but returns
      # into the parent too, and the Puma plugin wrapped that in a fork of its
      # own, so it recorded a pid that exited immediately while the daemon was
      # reparented to init and outlived Puma.
      #
      # Litestream 0.5.17 takes no lock on the database it replicates, so two
      # replicators can run on one database during a deploy overlap and upload
      # a corrupt LTX file (#84). A small script waits for a lock for each
      # database and then execs litestream, which holds the locks until it exits.
      # With -exec, Litestream runs the app, so waiting would hold the new app
      # back until the old container stops and fail the deploy's health check.
      def run_replicate(cmd, async:)
        if flag(cmd, "exec").to_s.strip.empty?
          # Spawning the script always succeeds, so check here what spawning
          # litestream itself would have raised.
          raise Errno::ENOENT, cmd.first unless File.exist?(cmd.first)
          raise Errno::EACCES, cmd.first unless File.file?(cmd.first) && File.executable?(cmd.first)

          locks = lock_paths(cmd)
          cmd = [RbConfig.ruby, File.join(__dir__, "lock_and_exec.rb"), *locks, "--", *cmd] if locks.any?
        end
        if async
          Process.spawn(*cmd)
        else
          # When running in-process, we capture output continuously and write to stdout.
          IO.popen(cmd, err: [:child, :out]) do |io|
            io.each_line { |line| puts line }
          end
          status = $?
          # `replicate` runs until it is signalled, so a signal is how it is
          # meant to end. A non-zero exit is litestream failing to start or
          # dying on its own, which is invisible today: the task exits 0 and a
          # supervisor sees a clean stop rather than a crash to restart.
          if status && !status.success? && !status.signaled?
            raise CommandFailedException, "Failed to execute `replicate` (exit status #{status.exitstatus})"
          end
        end
      end

      # Litestream 0.5.17's `databases` reports a `dir:` entry as the working
      # directory, so the config file is read here, the way Litestream reads
      # it. Each lock sits where Litestream keeps that database's state:
      # `.<db>-litestream.lock` beside the database (or its meta-path), or
      # `.litestream.lock` in a `dir:`.
      def lock_paths(cmd)
        config_path = flag(cmd, "config").to_s
        config_path = ENV["LITESTREAM_CONFIG"].to_s if config_path.empty?
        config_path = "/etc/litestream.yml" if config_path.empty?
        if config_path == "-"
          raise CommandFailedException, "Cannot lock the databases of a config read from stdin before replicating: pass a config file"
        end
        config_path = expand(config_path)

        # Without a config Litestream won't start, so there is nothing to lock.
        return [] unless File.exist?(config_path)

        yaml = begin
          File.read(config_path)
        rescue SystemCallError => e
          raise CommandFailedException, "Cannot read #{config_path} to lock its databases before replicating: #{e.message}"
        end
        yaml = expand_env(yaml) unless [true, "true", "1", "t", "T", "TRUE", "True"].include?(flag(cmd, "no-expand-env"))
        config = begin
          raw_scalars(Psych.parse(yaml))
        rescue Psych::Exception => e
          raise CommandFailedException, "Cannot read #{config_path} to lock its databases before replicating: #{e.message}"
        end
        # Litestream also takes `exec:` from the config, and runs the app then.
        return [] if config.is_a?(Hash) && present?(config["exec"])

        dbs = config.is_a?(Hash) ? config.fetch("dbs", []) : nil
        unless dbs.is_a?(Array)
          raise CommandFailedException, "Cannot read #{config_path} to lock its databases before replicating: expected a `dbs:` list"
        end

        dbs.map do |db|
          lock_path(db) or raise CommandFailedException,
            "Cannot find where to lock #{db.inspect} from #{config_path} before replicating: give each database a `path:` or `dir:`"
        end.uniq.sort
      end

      def lock_path(db)
        return unless db.is_a?(Hash)

        location = db.values_at("dir", "meta-dir", "meta-path", "path").compact.join
        if location.include?(PID_PLACEHOLDER)
          raise CommandFailedException, "Cannot lock #{db.inspect} before replicating: its location uses $PID, which differs for every process"
        end

        if present?(db["dir"])
          File.join(expand(db["meta-dir"] || db["meta-path"] || db["dir"]), ".litestream.lock")
        elsif present?(db["meta-path"])
          "#{expand(db["meta-path"])}.lock"
        elsif present?(db["path"])
          path = expand(db["path"])
          File.join(File.dirname(path), ".#{File.basename(path)}-litestream.lock")
        end
      end

      # The last value Go's flag parser would see for -name, --name or
      # -name=value: true for a bare flag that takes no value.
      def flag(cmd, name)
        value = nil
        cmd.each_with_index do |arg, i|
          if (match = arg.match(/\A--?#{Regexp.escape(name)}(?:=(.*))?\z/m))
            value = match[1] || (%w[exec config].include?(name) ? cmd[i + 1] : true)
          end
        end
        value
      end

      # Litestream expands the config with Go's os.Expand, taking a default
      # from ${VAR:-default} and its own pid for $PID.
      PID_PLACEHOLDER = "LITESTREAM_RUBY_PID_PLACEHOLDER"

      def expand_env(text)
        text.gsub(/\$(?:\{([*\#$@!?\-0-9])\}|\{([^}]*)\}|\{|([*\#$@!?\-0-9])|(\w*))/) do
          key = $1 || $2 || $3 || $4
          if $~[0] == "${" || $2 == "" then ""
          elsif $4 == "" then "$"
          else
            name, default = key.split(":-", 2)
            if name.empty? then ENV[key].to_s
            elsif name == "PID" then PID_PLACEHOLDER
            else
              value = ENV[name].to_s
              (default && value.empty?) ? default : value
            end
          end
        end
      end

      # Litestream reads `path: off` as the file "off" and `path: ~` as no
      # path, so scalars are kept as written rather than typed the Ruby way.
      def raw_scalars(node, anchors = {})
        result = case node
        when Psych::Nodes::Document then raw_scalars(node.root, anchors)
        when Psych::Nodes::Alias then anchors.fetch(node.anchor)
        when Psych::Nodes::Sequence then node.children.map { raw_scalars(_1, anchors) }
        when Psych::Nodes::Mapping
          node.children.each_slice(2).each_with_object({}) do |(key, value), hash|
            key = raw_scalars(key, anchors)
            value = raw_scalars(value, anchors)
            if key == "<<"
              Array(value.is_a?(Hash) ? [value] : value).each { |merged| hash.merge!(merged) { |_, mine, _| mine } }
            else
              hash[key] = value
            end
          end
        when Psych::Nodes::Scalar
          (node.plain && %w[~ null Null NULL].include?(node.value)) ? nil : node.value
        end
        anchors[node.anchor] = result if node.respond_to?(:anchor) && node.anchor
        result
      end

      # An unset environment variable expands to "", which would otherwise put
      # the lock beside the working directory.
      def present?(path) = !path.to_s.delete_prefix("sqlite3://").delete_prefix("sqlite://").strip.empty?

      # Litestream expands only a leading "~" or "~/", never "~user".
      def expand(path)
        path = path.to_s.delete_prefix("sqlite3://").delete_prefix("sqlite://")
        path = Dir.home + path.delete_prefix("~") if path == "~" || path.start_with?("~/")
        File.absolute_path(path)
      end
    end
  end
end
