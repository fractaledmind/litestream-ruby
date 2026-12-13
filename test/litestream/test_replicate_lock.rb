require "test_helper"
require "fileutils"
require "tmpdir"

class TestReplicateLock < ActiveSupport::TestCase
  # Logs when it starts and stops, and "overlap" if another copy is running.
  FAKE_LITESTREAM = <<~SH
    #!/bin/sh
    if ! mkdir "$0.running" 2>/dev/null; then echo overlap >> "$0.log"; exit 42; fi
    echo "start $$" >> "$0.log"
    trap 'echo "stop $$" >> "$0.log"; rmdir "$0.running"; exit 0' INT TERM
    while :; do sleep 0.1; done
  SH

  def setup
    @dir = Dir.mktmpdir
    @executable = File.join(@dir, "litestream")
    File.write(@executable, FAKE_LITESTREAM)
    File.chmod(0o755, @executable)
    @lock_path = File.join(@dir, ".production.sqlite3-litestream.lock")
    Litestream.config_path = File.join(@dir, "litestream.yml")
    File.write(Litestream.config_path, "dbs:\n  - path: #{@dir}/production.sqlite3\n")
  end

  def teardown
    @pids&.each do |pid|
      Process.kill(:KILL, pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
    end
    Litestream.config_path = nil
    FileUtils.rm_rf(@dir)
    # Leave a clean $? for the tests that read it after a stubbed command.
    system("true")
  end

  def replicate(**options)
    Litestream::Commands.stub :executable, @executable do
      Litestream::Commands.replicate(**options).tap { (@pids ||= []) << _1 if _1.is_a?(Integer) }
    end
  end

  def log = File.exist?("#{@executable}.log") ? File.readlines("#{@executable}.log", chomp: true) : []

  def lock_free? = File.open(@lock_path, File::RDONLY | File::CREAT) { _1.flock(File::LOCK_EX | File::LOCK_NB) } != false

  def wait_until(timeout: 5)
    deadline = Time.now + timeout
    sleep 0.05 until yield || Time.now > deadline
    yield
  end

  def stop(pid)
    Process.kill(:TERM, pid)
    Process.wait(pid)
  end

  def test_a_second_replicate_waits_until_the_first_exits
    first = replicate(async: true)
    assert wait_until { log == ["start #{first}"] }
    second = nil
    _, err = capture_subprocess_io do
      second = replicate(async: true)
      sleep 1
    end

    assert_equal ["start #{first}"], log
    assert_match "Waiting for #{@lock_path}", err
    stop(first)
    assert wait_until { log == ["start #{first}", "stop #{first}", "start #{second}"] }, log.inspect
  end

  def test_a_foreground_replicate_waits_too
    first = replicate(async: true)
    assert wait_until { log.size == 1 }
    foreground = Thread.new { capture_subprocess_io { replicate } }
    sleep 1

    assert_equal ["start #{first}"], log
    stop(first)
    assert wait_until { log.size == 3 }, log.inspect
    assert_match(/\Astart /, log.last)
  ensure
    log.grep(/\Astart /).each do |line|
      Process.kill(:TERM, line.split.last.to_i)
    rescue Errno::ESRCH
    end
    foreground&.join(5)
  end

  def test_the_lock_stays_with_litestream_when_its_parent_is_killed
    script = <<~RUBY
      require "active_support/all"
      require "litestream"
      Litestream.config_path = #{Litestream.config_path.inspect}
      Litestream::Commands.define_singleton_method(:executable) { |**| #{@executable.inspect} }
      Litestream::Commands.replicate(async: true)
      sleep
    RUBY
    parent = Process.spawn(RbConfig.ruby, "-I", File.expand_path("../../lib", __dir__), "-e", script)
    assert wait_until { log.size == 1 }
    litestream = log.first.split.last.to_i
    Process.kill(:KILL, parent)
    Process.wait(parent)

    refute lock_free?, "litestream should still hold the lock"
    Process.kill(:TERM, litestream)
    assert wait_until { lock_free? }
  end

  def test_stopping_a_waiting_replicate_starts_nothing
    holder = File.open(@lock_path, File::RDONLY | File::CREAT)
    holder.flock(File::LOCK_EX)
    waiting = nil
    capture_subprocess_io do
      waiting = replicate(async: true)
      sleep 0.5
    end
    Process.kill(:INT, waiting)
    Process.wait(waiting)
    holder.close
    sleep 0.5

    assert_empty log
    assert lock_free?
  end

  def test_lock_paths_follow_the_config
    ENV["LITESTREAM_TEST_DIR"] = @dir
    File.write(Litestream.config_path, <<~YAML)
      dbs:
        - path: $LITESTREAM_TEST_DIR/a.sqlite3
        - path: sqlite3://#{@dir}/b.sqlite3
          meta-path: #{@dir}/meta/b
        - dir: #{@dir}/tenants
          pattern: "*.sqlite3"
        - dir: #{@dir}/more
          meta-dir: #{@dir}/more-meta
    YAML

    paths = Litestream::Commands.send(:lock_paths, ["litestream", "replicate", "--config", Litestream.config_path])

    assert_equal [
      "#{@dir}/.a.sqlite3-litestream.lock",
      "#{@dir}/meta/b.lock",
      "#{@dir}/more-meta/.litestream.lock",
      "#{@dir}/tenants/.litestream.lock"
    ], paths
  ensure
    ENV.delete("LITESTREAM_TEST_DIR")
  end

  def test_lock_paths_without_env_expansion
    File.write(Litestream.config_path, "dbs:\n  - path: #{@dir}/$NAME.sqlite3\n")

    paths = Litestream::Commands.send(:lock_paths, ["litestream", "replicate", "--config", Litestream.config_path, "-no-expand-env"])

    assert_equal ["#{@dir}/.$NAME.sqlite3-litestream.lock"], paths
  end

  def test_exec_starts_without_waiting_for_the_lock
    holder = File.open(@lock_path, File::RDONLY | File::CREAT)
    holder.flock(File::LOCK_EX)
    pid = replicate(:async => true, "-exec" => "true")

    assert wait_until { log == ["start #{pid}"] }, log.inspect
  ensure
    holder&.close
  end

  def test_a_config_it_cannot_parse_raises_instead_of_replicating_unlocked
    File.write(Litestream.config_path, "dbs:\n  - path: [unclosed\n")

    error = assert_raises(Litestream::Commands::CommandFailedException) { replicate(async: true) }

    assert_match "Cannot read #{Litestream.config_path}", error.message
    assert_empty log
  end

  def test_a_database_path_it_cannot_resolve_raises_instead_of_replicating_unlocked
    ENV.delete("LITESTREAM_UNSET_PATH")
    File.write(Litestream.config_path, "dbs:\n  - path: ${LITESTREAM_UNSET_PATH}\n")

    error = assert_raises(Litestream::Commands::CommandFailedException) { replicate(async: true) }

    assert_match "Cannot find where to lock", error.message
    assert_empty log
  end

  def test_lock_paths_read_the_config_as_litestream_does
    ENV["LITESTREAM_TEST_DIR"] = @dir
    ENV.delete("LITESTREAM_UNSET_DIR")
    File.write(Litestream.config_path, <<~YAML)
      dbs:
        - path: ${LITESTREAM_UNSET_DIR:-#{@dir}}/a.sqlite3
        - path: #{@dir}/off
        - &base
          path: #{@dir}/c.sqlite3
        - <<: *base
          meta-path: ${LITESTREAM_TEST_DIR}/meta/d
    YAML
    File.write(File.join(@dir, "off"), "")

    paths = Litestream::Commands.send(:lock_paths, ["litestream", "replicate", "--config", Litestream.config_path])

    assert_equal [
      "#{@dir}/.a.sqlite3-litestream.lock",
      "#{@dir}/.c.sqlite3-litestream.lock",
      "#{@dir}/.off-litestream.lock",
      "#{@dir}/meta/d.lock"
    ], paths
  ensure
    ENV.delete("LITESTREAM_TEST_DIR")
  end

  def test_a_bare_off_is_a_filename_as_it_is_for_litestream
    Dir.chdir(@dir) do
      File.write(Litestream.config_path, "dbs:\n  - path: off\n  - path: ~someone/db.sqlite3\n")

      paths = Litestream::Commands.send(:lock_paths, ["litestream", "replicate", "--config", Litestream.config_path])

      assert_equal ["#{File.realpath(@dir)}/.off-litestream.lock", "#{File.realpath(@dir)}/~someone/.db.sqlite3-litestream.lock"].sort, paths.map { _1.sub(@dir, File.realpath(@dir)) }
    end
  end

  def test_the_last_config_flag_wins_as_it_does_for_litestream
    other = File.join(@dir, "other.yml")
    File.write(other, "dbs:\n  - path: #{@dir}/other.sqlite3\n")

    paths = Litestream::Commands.send(:lock_paths, ["litestream", "replicate", "--config", Litestream.config_path, "-config", other])

    assert_equal ["#{@dir}/.other.sqlite3-litestream.lock"], paths
  end

  def test_a_location_using_pid_raises
    File.write(Litestream.config_path, "dbs:\n  - path: #{@dir}/db-$PID.sqlite3\n")

    error = assert_raises(Litestream::Commands::CommandFailedException) { replicate(async: true) }

    assert_match "uses $PID", error.message
  end

  def test_equals_form_flags_are_read_as_litestream_reads_them
    other = File.join(@dir, "other.yml")
    File.write(other, "dbs:\n  - path: #{@dir}/other.sqlite3\n")

    paths = Litestream::Commands.send(:lock_paths, ["litestream", "replicate", "--config", Litestream.config_path, "-config=#{other}"])
    assert_equal ["#{@dir}/.other.sqlite3-litestream.lock"], paths

    holder = File.open(@lock_path, File::RDONLY | File::CREAT)
    holder.flock(File::LOCK_EX)
    pid = replicate(:async => true, "-exec=true" => nil)
    assert wait_until { log == ["start #{pid}"] }, log.inspect
  ensure
    holder&.close
  end

  def test_a_config_from_stdin_raises_instead_of_replicating_unlocked
    error = assert_raises(Litestream::Commands::CommandFailedException) { replicate(:async => true, "-config" => "-") }

    assert_match "stdin", error.message
    assert_empty log
  end

  def test_an_empty_exec_flag_still_waits_for_the_lock
    holder = File.open(@lock_path, File::RDONLY | File::CREAT)
    holder.flock(File::LOCK_EX)
    capture_subprocess_io do
      replicate(:async => true, "-exec=" => nil)
      sleep 1
    end

    assert_empty log
  ensure
    holder&.close
  end

  def test_exec_in_the_config_starts_without_waiting_for_the_lock
    File.write(Litestream.config_path, "exec: true\ndbs:\n  - path: #{@dir}/production.sqlite3\n")
    holder = File.open(@lock_path, File::RDONLY | File::CREAT)
    holder.flock(File::LOCK_EX)
    pid = replicate(async: true)

    assert wait_until { log == ["start #{pid}"] }, log.inspect
  ensure
    holder&.close
  end
end
