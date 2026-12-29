require 'tmpdir'

module ExecCost
  SAMPLES = 10
  # Apple M1 Max, 2026-11-03: 366ms exec versus 522ms forced fresh,
  # ten interleaved calls each; host scheduling also costs time outside SSH.
  # Under TCG (FLTH_ACCELERATOR=tcg) the guest's half of every call, sshd's
  # session and the shell it starts, runs on an emulated CPU: an aarch64 guest
  # on an Apple Silicon host, 2026-11-26, took 701.6ms exec versus 1321.7ms
  # forced fresh. The reuse ratio below is what proves the connection is shared.
  #
  # LINUX IS 500MS, as macOS is (#368, 2026-12-10). The 250ms it used to
  # hold was measured on an idle runner; the merge queue's gate runner runs
  # several jobs at once, and the same call measured 276.2ms there while a
  # forced fresh SSH took 857.4ms -- a reuse ratio of 0.32 against 0.8, so the
  # connection was shared and the path was not slower. A budget below a loaded
  # runner's scheduling cost fails the queue for the machine's load, not for
  # the exec path.
  #
  # TCG IS 5000MS (owner decision 2026-12-29). Hosted arm64 TCG smoke runs
  # measured 1032.1ms and 3521.6ms per reused call (github actions run
  # 52401834782 on macos-15 and ubuntu-24.04-arm; forced fresh SSH was
  # 3167.3ms and 9105.7ms, reuse ratios 0.326 and 0.387). The 5000ms budget
  # leaves 42% headroom over the 3521.6ms maximum while the 0.8 reuse ratio
  # below still proves the connection is shared and the native 500ms budget
  # is unchanged.
  TCG_BUDGET_MS = 5000
  REUSE_RATIO = 0.8

  def self.budget_ms(platform = RUBY_PLATFORM, accelerator = ENV.fetch('FLTH_ACCELERATOR', ''))
    return TCG_BUDGET_MS if accelerator == 'tcg'

    platform.include?('darwin') ? 500 : 500
  end

  def self.reused?(normal_ms, fresh_ms)
    normal_ms < fresh_ms * REUSE_RATIO
  end

  def self.measure(vm, environment)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    unless system(environment, vm, 'exec', 'true', in: File::NULL, out: File::NULL)
      abort 'exec cost: vm.sh exec true failed; timing is not a successful call'
    end
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
  end

  def self.run(vm, scratch)
    real_ssh = ENV.fetch('PATH').split(File::PATH_SEPARATOR).map { |path| File.join(path, 'ssh') }
                  .find { |path| File.file?(path) && File.executable?(path) }
    abort 'exec cost: ssh is required' unless real_ssh

    measure(vm, {})
    Dir.mktmpdir('exec-ssh-', scratch) do |directory|
      wrapper = File.join(directory, 'ssh')
      File.write(wrapper, <<~'SH')
        #!/bin/sh
        if [ "${FLTH_SMOKE_FRESH_SSH:-0}" = 1 ]; then
            case " $* " in *' -N '*) exit 0 ;; esac
            exec "$FLTH_SMOKE_REAL_SSH" -o ControlPath=none -o ControlMaster=no "$@"
        fi
        exec "$FLTH_SMOKE_REAL_SSH" "$@"
      SH
      File.chmod(0o755, wrapper)
      environment = {
        'PATH' => "#{directory}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}",
        'FLTH_SMOKE_REAL_SSH' => real_ssh,
        'FLTH_SMOKE_FRESH_SSH' => '0'
      }
      normal = []
      fresh = []
      SAMPLES.times do |sample|
        modes = sample.even? ? ['0', '1'] : ['1', '0']
        modes.each do |mode|
          elapsed = measure(vm, environment.merge('FLTH_SMOKE_FRESH_SSH' => mode))
          (mode == '0' ? normal : fresh) << elapsed
        end
      end
      normal_ms = normal.sum / SAMPLES
      fresh_ms = fresh.sum / SAMPLES
      puts format('  (exec: %.1fms per call; forced fresh SSH: %.1fms; %d calls each, interleaved)',
                  normal_ms, fresh_ms, SAMPLES)
      $stdout.flush
      budget = budget_ms
      within_budget = normal_ms < budget
      reused = reused?(normal_ms, fresh_ms)
      warn "exec cost: exceeds the #{budget}ms per-call budget" unless within_budget
      unless reused
        warn 'exec cost: not at least 20% faster than measured calls without SSH reuse'
      end
      within_budget && reused
    end
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: exec-cost.rb <vm.sh> <scratch directory>' unless ARGV.length == 2
  exit(ExecCost.run(*ARGV) ? 0 : 1)
end
