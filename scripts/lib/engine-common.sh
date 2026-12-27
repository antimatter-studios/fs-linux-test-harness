# shellcheck shell=bash
#
# lib/engine-common.sh — the engine contract work shared by lib/engine-qemu.sh:
# SSH to the guest, the QEMU monitor and its QMP hot-plug of a run's tree, the
# console log, the guest's liveness and its report, and the locks and limits.



# The guest's serial console, logged here on every boot (#61).
engine_console_log() { printf '%s/console.log\n' "$FLTH_MACHINE_DIR"; }

# A failed boot in this engine is never an SSH authentication timeout.
engine_ssh_boot_timeout() { return 1; }

# The SSH forward port is chosen at every boot (#49). QEMU cannot forward
# a port another socket holds, and the configured one ([vm] ssh_port,
# default 50122) sits inside Linux's ephemeral range, so any outgoing
# connection on the host may be holding it. A boot takes the configured
# port when it can bind it and any free port the kernel hands out when it
# cannot, so a retry routes around a busy port instead of failing on it
# again. Perl, because bash cannot bind a socket and perl is in every
# macOS and Debian base install.
engine_ssh_port() {
    perl -MIO::Socket::INET -e '
        for my $p ($ARGV[0], 0) {
            my $s = IO::Socket::INET->new(LocalAddr => "0.0.0.0", LocalPort => $p,
                                          Proto => "tcp", Listen => 1) or next;
            print $s->sockport, "\n";
            exit 0;
        }
        exit 1;' "$1"
}

# A Unix socket path is limited to about 104 bytes with its terminator.
ENGINE_SOCKET_MAX=103

# A RUN PROFILE'S BOOT FILES (#225), kept beside the machine.
engine_kernel_dir() { printf '%s/boot\n' "$FLTH_MACHINE_DIR"; }

# A kept kernel belongs to the disk that holds its modules.
engine_forget_kernel() {
    local dir
    dir="$(engine_kernel_dir)"
    rm -f "$dir/guest-release" "$dir/release" "$dir/vmlinuz" "$dir/initrd.img" "$dir/vmlinuz.new" "$dir/initrd.img.new" "$dir/cmdline" "$dir/cmdline.new"
    rmdir "$dir" 2>/dev/null || true
}



# A machine's disk is made over one image for good, so a machine made over another layer
# than the one wanted now (or over none) is destroyed and made again.


engine_confirm_poweroff() {
    local deadline=$((SECONDS + 120)) identity
    identity="$(engine_identity)"
    while engine_alive "$identity"; do
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "vm: disk scratch preparation guest did not power off in 120 seconds" >&2
            return 1
        fi
        sleep 1 || return
    done
    if ! grep -Fq 'reboot: Power down' "$(engine_console_log)"; then
        echo "vm: disk scratch preparation guest has no clean power-off in its console log" >&2
        return 1
    fi
}


# A fresh key and NoCloud seed. Made aside, so a failure keeps the last ones.
engine_seed() {
    local seed="$FLTH_MACHINE_DIR/nocloud-seed"
    rm -rf "$seed.new" && mkdir -m 700 "$seed.new" || return 1
    if ssh-keygen -q -t ed25519 -N '' -C flth-boot -f "$seed.new/ssh-key" &&
        chmod 600 "$seed.new/ssh-key" &&
        python3 -I "$FLTH_HARNESS/scripts/nocloud-seed.py" "$seed.new" "$FLTH_VM_NAME"; then
        rm -rf "$seed" && mv "$seed.new" "$seed"
        return
    fi
    rm -rf "$seed.new"
    return 1
}

# KILL to this machine's QEMU, found as engine_alive finds it, and up to five
# seconds for it to go. A machine with no QEMU is left as it is.
engine_kill_qemu() {
    local identity pid tries=0
    identity="$(engine_identity)"
    pid="$(ps -eo pid=,args= 2>/dev/null | awk -v want="$identity/" '
        { n = split($2, parts, "/") }
        parts[n] ~ /^qemu-system-/ && index($0, want) > 0 { print $1; exit }')"
    [ -n "$pid" ] || return 0
    kill -KILL "$pid" 2>/dev/null || return 0
    while kill -0 "$pid" 2>/dev/null && [ "$tries" -lt 50 ]; do
        command -p sleep 0.1
        tries=$((tries + 1))
    done
}

# ONE CONNECTION, REUSED BY EVERY CALL. A fresh ssh handshake to the
# guest costs about 0.7s; over a multiplexed connection the same command
# costs about 0.03s, and a test process that asks the guest a few hundred
# questions is the difference between a minute of handshakes and two
# seconds of them. So the first call opens a master that persists, and
# every later call rides it.
#
# The socket lives under FLTH_STATE_DIR rather than in the machine directory:
# a Unix socket path is limited to about 104 bytes, and a machine
# directory under a deep checkout can exceed that on its own. Hashed, so
# the length is fixed whatever the project is called.
ENGINE_SSH_PERSIST="${FLTH_SSH_PERSIST:-3600}"

# A GUEST THAT GOES AWAY MUST FAIL THE CALL, NOT HOLD IT. A VM that is
# halted — by its own poweroff deadline, by a `destroy`, by the machine
# running out of memory — leaves every command it was running with a
# connection nothing will ever answer on. Without these, ssh waits for
# ever: a test suite that ran for forty-eight minutes on two calls whose
# VM had powered off half an hour earlier is how this was found. With
# them the call fails in about two minutes and says the VM is gone.
#
# The two FLTH_TEST_ variables are for the harness's own smoke run, which
# loses a guest on purpose and need not wait two minutes to see it. They are
# not part of the contract, and nothing but that one step sets them. They are
# read at each call, so a caller can set them for one command.
ENGINE_SSH_ALIVE=()

engine_ssh_alive() {
    ENGINE_SSH_ALIVE=(-o "ServerAliveInterval=${FLTH_TEST_SSH_ALIVE_INTERVAL:-15}"
        -o "ServerAliveCountMax=${FLTH_TEST_SSH_ALIVE_COUNT:-8}")
}

# The master sends the keepalives, so a keepalive other than the default gets a
# master of its own: the shared one keeps the keepalive it was opened with.
engine_ssh_control() {
    local key="$FLTH_MACHINE_DIR" alive="${FLTH_TEST_SSH_ALIVE_INTERVAL:-15}/${FLTH_TEST_SSH_ALIVE_COUNT:-8}"
    [ "$alive" = 15/8 ] || key="$key alive=$alive"
    # shellcheck disable=SC2153  # FLTH_STATE_DIR, set in lib/common.sh
    printf '%s/ssh/%s\n' "$FLTH_STATE_DIR" "$(flth_hash8 "$key")"
}

# Open the shared connection, if it is not open already.
#
# THE MASTER IS OPENED ON PURPOSE (-M -N -f), not as a side effect of the
# first command (ControlMaster=auto). A master that grew out of a command
# inherits that command's stdout and stderr and keeps them open for as
# long as it persists — so a caller capturing the output of a one-second
# call waits an hour for end-of-file. Opened this way it holds nothing of
# the caller's: stdin is /dev/null and both streams go nowhere.
#
# A socket file that exists is trusted rather than probed (`ssh -O check`
# is another process, on a path that has to cost milliseconds). When the
# VM stops, whatever stops it calls engine_ssh_close; a master whose VM
# died anyway leaves a socket ssh cannot connect to, and ssh then makes
# an ordinary connection — slower, never wrong.
engine_ssh_open() {
    local cfg="$1" control="$2"
    [ -S "$control" ] && return 0
    mkdir -p "$(dirname "$control")"
    engine_ssh_alive
    ssh -F "$cfg" -o ControlMaster=yes -o "ControlPath=$control" \
        -o "ControlPersist=$ENGINE_SSH_PERSIST" "${ENGINE_SSH_ALIVE[@]}" -N -f default \
        </dev/null >/dev/null 2>&1 || true
}

# Close the master, if one is up. Called before a boot and after a stop:
# a socket pointing at a VM that no longer exists is one ssh has to
# discover the slow way.
engine_ssh_close() {
    local control
    control="$(engine_ssh_control)"
    [ -S "$control" ] || return 0
    ssh -o "ControlPath=$control" -O exit default >/dev/null 2>&1 || true
    rm -f "$control"
}

# Plain ssh with the machine's settings.
#
# The script travels on stdin and is passed in rather than piped from the
# caller so it can be sent again.
#
# SENT AGAIN ONLY WHEN THE CONNECTION WAS NOT THE SAME ONE. ssh exits 255
# for its own failures, but a script may exit 255 too, and re-running a
# script that already ran is not a retry. So a 255 refreshes the settings
# and retries only when they changed (a VM rebooted onto another port).
engine_run() { engine_run_through engine_ssh "$1"; }

engine_run_held() { engine_run_through engine_ssh_held "$1"; }

engine_run_through() {
    local send="$1" script="$2" cfg before rc=0
    cfg="$(engine_ssh_config)" || return 1
    "$send" "$cfg" "$script" || rc=$?
    if [ "$rc" -eq 255 ]; then
        before="$(cat "$cfg")"
        engine_ssh_config --refresh >/dev/null || return "$rc"
        if [ "$(cat "$cfg")" != "$before" ]; then
            rc=0
            engine_ssh_close
            "$send" "$cfg" "$script" || rc=$?
        fi
    fi
    return "$rc"
}

# FLTH_GUEST=1 IS PART OF THE CONTRACT. A program the harness runs in the
# guest can be the very program that, on a host, would ask the harness to
# run it in the guest — a test suite whose helpers shell out to `vm.sh`,
# say. Inside, there is no VM to ask and none needed: it IS the test
# environment. One exported variable is how it can tell, and it is set
# for every command the harness runs there.
engine_ssh() {
    local cfg="$1" script="$2" control
    control="$(engine_ssh_control)"
    engine_ssh_open "$cfg" "$control"
    engine_ssh_alive
    printf 'export FLTH_GUEST=1\n%s\n' "$script" |
        ssh -F "$cfg" -o "ControlPath=$control" "${ENGINE_SSH_ALIVE[@]}" default -T 'sudo bash -s'
}

# The channel's stdin is the guest's one sign that the host side has gone. With no
# terminal sshd sends the guest no signal when a channel closes: it closes the
# pipes. A client that ends, and a caller that ends leaving the client alive, both
# end in end-of-file there.
engine_ssh_held() {
    local cfg="$1" script="$2" control
    control="$(engine_ssh_control)"
    engine_ssh_open "$cfg" "$control"
    engine_ssh_alive
    flth_run_holding_stdin "$(printf 'export FLTH_GUEST=1\n%s' "$script")" \
        ssh -F "$cfg" -o "ControlPath=$control" "${ENGINE_SSH_ALIVE[@]}" default -T 'sudo bash -s'
}

# The share is a live mount in both directions (virtiofs on macOS, 9p on
# Linux), so copying in is a host-side copy.
engine_copy() {
    cp "$1" "$FLTH_SHARE_HOST/"
    printf '%s/%s\n' "$FLTH_SHARE_GUEST" "$(basename "$1")"
}

# A running QEMU names its disk image on its command line, and the image
# lives under the machine's identity directory — so one `ps` answers
# "is this machine up" with no cooperation from anything.
#
# Matched on the PROCESS NAME and on the identity followed by `/`. The
# first keeps a shell whose own command line merely mentions the path
# from counting; the second keeps /x/myfs from matching /x/myfs-old.
#
# No `grep -q` on a pipeline here: under `pipefail`, grep -q exiting on
# the first match SIGPIPEs `ps`, and the pipeline then fails BECAUSE it
# matched — which read as "not running" precisely when it was.
engine_alive() {
    engine_qemu_process_args "$1" >/dev/null
}

# The command line of this machine's QEMU, with engine_alive's statuses. awk reads
# to the end: stopping at the match would fail the printf under pipefail.
engine_qemu_process_args() {
    local identity="$1" procs candidates=""
    [ -n "$identity" ] || return 1
    # 2 when the process table cannot be read: "could not look" is not
    # "nothing is running".
    if command -v pgrep >/dev/null 2>&1; then
        candidates="$(pgrep -x 'qemu-system-.*' 2>/dev/null)" || candidates=""
    fi
    if [ -n "$candidates" ]; then
        # A QEMU that exits between pgrep finding it and ps reading it (#205): ps
        # finds none of the pids and fails, which is a VM that has stopped, not a
        # table that could not be read. One that is still there reads again whole.
        if ! procs="$(ps -p "${candidates//$'\n'/,}" -o args= 2>/dev/null)" || [ -z "$procs" ]; then
            local pid gone=1
            # Another user's process answers EPERM, and is there all the same.
            for pid in $candidates; do
                if perl -e 'exit((kill(0, $ARGV[0]) || $!{EPERM}) ? 0 : 1)' "$pid"; then gone=0; fi
            done
            [ "$gone" = 0 ] || return 1
            procs="$(ps -eo args= 2>/dev/null)" || return 2
        fi
    else
        procs="$(ps -eo args= 2>/dev/null)" || return 2
    fi
    [ -n "$procs" ] || return 2
    printf '%s\n' "$procs" | awk -v want="$identity/" '
        { n = split($1, parts, "/") }
        !found && parts[n] ~ /^qemu-system-/ && index($0, want) > 0 { print; found = 1 }
        END { exit !found }'
}

# WHAT A LOST GUEST IS ASKED (#105). Both run under a call a consumer is waiting
# for, against a machine that may be in any state, so each has a limit of its own.
ENGINE_MONITOR_LIMIT=5

ENGINE_ANSWER_LIMIT=10

# QEMU's monitor: a readline monitor on a socket the provider names on QEMU's
# command line. Perl, as for the port above: macOS has no timeout(1), and netcat
# is not on every Linux host. The monitor redraws each typed character, so a
# prompt only ends an answer at the very end of what has arrived.
engine_monitor() {
    local args socket
    args="$(engine_qemu_process_args "$(engine_identity)")" || return 1
    socket="$(printf '%s\n' "$args" | sed -n 's/.*id=mon0,path=\([^, ]*\).*/\1/p')"
    [ -n "$socket" ] || return 1
    perl -MIO::Select -MIO::Socket::UNIX -e '
        my ($limit, $path, @commands) = @ARGV;
        $SIG{ALRM} = sub { exit 1 };
        alarm $limit;
        my $monitor = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $path) or exit 1;
        $monitor->autoflush(1);
        my $ready = IO::Select->new($monitor);
        sub answer {
            my $text = "";
            until ($text =~ /\(qemu\) $/) {
                $ready->can_read(1) or next;
                sysread($monitor, my $chunk, 65536) or exit 1;
                $text .= $chunk;
            }
            return $text;
        }
        answer();
        foreach my $command (@commands) {
            print {$monitor} "$command\n";
            print answer();
        }' "$ENGINE_MONITOR_LIMIT" "$socket" "$@"
}

# The overlay is the top of the machine's disk's chain, so the first `disk size`
# under disk0 is its size. Unlinked as it is, nothing else on the host can say.
engine_vm_status() {
    local answer
    answer="$(engine_monitor 'info status' 'info block -v')" || return 1
    answer="$(printf '%s\n' "$answer" | tr -d '\r')"
    printf '%s\n' "$answer" | grep '^VM status: ' >/dev/null || return 1
    printf '%s\n' "$answer" | awk '/^VM status: / { print; exit }'
    printf '%s\n' "$answer" | awk '/^ *I\/O status: / && $3 != "ok" { print "I/O status: " $3; exit }'
    printf '%s\n' "$answer" | awk '
        /^disk0 / { disk = 1 }
        disk && /^disk size: / { sub(/^disk size: /, ""); print "overlay: " $0; exit }'
}

# A connection of its own, because the shared one is what was lost. alarm outlasts
# the exec, so ssh is killed at the limit wherever it has got to. The guest is
# asked whether it is shutting down, since its console can lag the shutdown by
# seconds: systemd says `stopping` from the moment the power-off job starts.
engine_guest_answers() {
    local cfg
    cfg="$(engine_ssh_config)" || return 1
    perl -e 'alarm shift; exec @ARGV or exit 127' "$ENGINE_ANSWER_LIMIT" \
        ssh -F "$cfg" -o ControlPath=none -o ConnectTimeout="$ENGINE_ANSWER_LIMIT" \
        -T default '[ "$(systemctl is-system-running 2>/dev/null)" != stopping ] || exit 3' \
        </dev/null >/dev/null 2>&1
}

# The watchdog's question (#190). A connection of its own, as above, since the shared
# one can be what has gone wrong, and a limit, since a call into a stuck guest can sit
# for ever.
ENGINE_REPORT_LIMIT=30

engine_guest_report() {
    local cfg
    cfg="$(engine_ssh_config)" || return 1
    perl -e 'alarm shift; exec @ARGV or exit 127' "$ENGINE_REPORT_LIMIT" \
        ssh -F "$cfg" -o ControlPath=none -o ConnectTimeout="$ENGINE_ANSWER_LIMIT" \
        -T default "sudo FLTH_GUEST_RUNS=$FLTH_GUEST_RUNS bash -s" \
        < "$FLTH_HARNESS/guest/watchdog-probe.sh" 2>/dev/null
}

# Where engine_up points QEMU's TMPDIR.
engine_overlay_dir() {
    # shellcheck disable=SC2153  # FLTH_STATE_DIR, set in lib/common.sh
    printf '%s/tmp\n' "$FLTH_STATE_DIR"
}

# A RUN'S TREE, ATTACHED WHILE THE GUEST RUNS (#222). Each run has a virtiofsd of
# its own serving its tree, a vhost-user-fs device fs-<run> on a free root port
# flth_rp<N>, its chardev c-<run>, and the run id as the tag the guest mounts. The
# record of each attachment is a file in the machine directory, holding the slot,
# the daemon's pid and its start, the socket and the tree.
#
# THE ONE RULE (measured on two guests, see the pull request): a virtiofsd must
# never end while the guest can still use its mount. A request the guest sends after
# the daemon has gone never completes, and removing that device then wedges PCI
# hot-plug and every new virtiofs mount in the whole guest until it reboots. So the
# daemon is started in a session of its own, where no signal to a suite reaches it,
# and it is only ever stopped after its device has gone: it ends by itself when QEMU
# lets go of its socket, and is signalled only if it has not.
# The qemu engine's record of this machine, which its QEMU's pidfile names
# (lib/engine-qemu.sh): here, so this engine can tell a guest that one booted.
engine_qemu_state_dir() { printf '%s/qemu/%s\n' "$FLTH_STATE_DIR" "$(flth_hash8 "$FLTH_MACHINE_DIR")"; }

engine_qmp_socket() { printf '%s/qmp/%s.sock\n' "$FLTH_STATE_DIR" "$(flth_hash8 "$FLTH_MACHINE_DIR")"; }

engine_attached_dir() { printf '%s/attached\n' "$FLTH_MACHINE_DIR"; }

engine_vfs_socket() { printf '%s/vfs/%s.sock\n' "$FLTH_STATE_DIR" "$(flth_hash8 "$FLTH_MACHINE_DIR/$1")"; }

engine_qmp() { perl "$FLTH_HARNESS/scripts/lib/qmp.pl" "$FLTH_VM_QMP" "$@"; }

# The distribution's virtiofsd on Linux, the tap's on macOS (scripts/host-tools.sh).
engine_virtiofsd() {
    local candidate
    for candidate in "${FLTH_VIRTIOFSD:-}" "$(command -v virtiofsd 2>/dev/null || true)" \
        /usr/libexec/virtiofsd /usr/lib/qemu/virtiofsd; do
        [ -n "$candidate" ] && [ -x "$candidate" ] && { printf '%s\n' "$candidate"; return 0; }
    done
    return 1
}

# The virtiofsd flags: no sandbox (it runs as the host user), no file handles,
# extended attributes, and on macOS one thread, because the port switches
# credentials process-wide, with guest ids translated to the host user.
engine_virtiofsd_args() {
    local bin="$1" ids
    printf '%s\n' --sandbox=none --inode-file-handles=never --xattr
    if [ "$(uname -s)" = Darwin ]; then
        printf '%s\n' --thread-pool-size=1
        if "$bin" --help 2>&1 | grep -- --translate-uid >/dev/null; then
            ids="$(engine_guest_ids)" || return 1
            printf '%s\n' --translate-uid "map:${ids% *}:$(id -u):1" --translate-gid "map:${ids#* }:$(id -g):1"
        fi
    fi
}

# The box's login user, "<uid> <gid>". The Mac's own box made it 1001. The Debian
# cloud box, which a Mac boots under TCG, is asked once and the answer kept with the
# machine: the box is pinned, so it cannot change under it.
engine_guest_ids() {
    local cache="$FLTH_MACHINE_DIR/guest-ids" ids
    if [ "$(flth_guest_box)" = rpi ]; then
        printf '1001 1001\n'
        return 0
    fi
    ids="$(cat "$cache" 2>/dev/null)"
    case "$ids" in
        [0-9]*' '[0-9]*) ;;
        *)
            ids="$(engine_run 'printf "%s %s\n" "$(id -u)" "$(id -g)"' | tail -n 1)"
            case "$ids" in
                [0-9]*' '[0-9]*) printf '%s\n' "$ids" > "$cache" ;;
                *) echo "vm: could not read the guest's user and group ids (got '${ids}')" >&2; return 1 ;;
            esac ;;
    esac
    printf '%s\n' "$ids"
}

# Process start time, to tell a daemon from a pid reused since.
engine_started() { LC_ALL=C TZ=UTC ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//'; }

# The devices QEMU has, one id a line.
engine_devices() {
    engine_qmp '{"execute":"qom-list","arguments":{"path":"/machine/peripheral"}}' |
        perl -MJSON::PP -ne 'print "$_->{name}\n" for @{decode_json($_)}'
}

# The root port a device sits on, from QOM, so a device with no record is still found.
engine_device_slot() {
    engine_qmp "{\"execute\":\"qom-get\",\"arguments\":{\"path\":\"/machine/peripheral/$1\",\"property\":\"parent_bus\"}}" |
        sed -n 's/.*flth_rp\([0-9][0-9]*\).*/\1/p'
}

# engine_attach_tree <run> <tree>: attach a tree as the run's device. Exit 1, saying
# why, when it could not; nothing is left behind then.
engine_attach_tree() {
    local run="$1" tree="$2" bin sock record log devices taken dev slot="" n pid start tries=0 err arg
    local -a args=()
    record="$(engine_attached_dir)/$run"
    bin="$(engine_virtiofsd)" || {
        echo "vm: no virtiofsd on this host, so $tree cannot be attached to the guest. 'chore vm:host:check' says what to install." >&2
        return 1
    }
    devices="$(engine_devices)" || return 1
    # Taken: what the records say and what QEMU says, so a device nobody recorded is
    # not attached over.
    taken=" $(cat "$(engine_attached_dir)"/* 2>/dev/null | sed -n 's/^slot //p' | tr '\n' ' ')"
    for dev in $(printf '%s\n' "$devices" | grep '^fs-' || true); do
        taken="$taken$(engine_device_slot "$dev") "
    done
    for n in $(seq 1 "$FLTH_VM_SLOTS"); do
        printf '%s\n' "$devices" | grep -x "flth_rp$n" >/dev/null || continue
        case "$taken" in *" $n "*) continue ;; esac
        slot="$n"
        break
    done
    if [ -z "$slot" ]; then
        echo "vm: all $FLTH_VM_SLOTS slots for a run's tree are in use; $tree is not attached. FLTH_SHARED_SLOTS reserves more at the next boot." >&2
        return 1
    fi
    sock="$(engine_vfs_socket "$run")"
    if [ "${#sock}" -gt "$ENGINE_SOCKET_MAX" ]; then
        echo "vm: virtiofsd's socket would be $sock, a path of ${#sock} bytes; a Unix socket path must be at" >&2
        echo "    most $ENGINE_SOCKET_MAX. Put FLTH_STATE_DIR (or XDG_STATE_HOME) on a shorter path." >&2
        return 1
    fi
    mkdir -p "$(dirname "$sock")"
    rm -f "$sock"
    log="$record.log"
    arg="$(engine_virtiofsd_args "$bin")" || return 1
    while IFS= read -r arg; do args+=("$arg"); done <<<"$arg"
    # A session of its own, like the watchdog's: no signal to the run reaches it.
    perl -MPOSIX -e '
        my ($pidfile, $log) = splice(@ARGV, 0, 2);
        my $child = fork;
        exit 1 unless defined $child;
        if ($child) { open my $f, ">", $pidfile or exit 1; print {$f} "$child\n"; close $f; exit 0; }
        POSIX::setsid();
        open STDIN, "<", "/dev/null"; open STDOUT, ">", $log; open STDERR, ">&", \*STDOUT;
        exec @ARGV or exit 127;
    ' "$record.pid" "$log" "$bin" "--socket-path=$sock" "--shared-dir=$tree" "${args[@]}" </dev/null >/dev/null 2>&1 5<&- 6>&- 7<&- 8>&- 9>&- || {
        echo "vm: virtiofsd for $tree could not be started" >&2
        return 1
    }
    pid="$(cat "$record.pid" 2>/dev/null)"
    rm -f "$record.pid"
    until [ -S "$sock" ]; do
        if [ "$tries" -ge 100 ] || ! kill -0 "$pid" 2>/dev/null; then
            echo "vm: virtiofsd for $tree did not start: $(tail -n 3 "$log" 2>/dev/null | tr '\n' ' ')" >&2
            kill -TERM "$pid" 2>/dev/null || true
            return 1
        fi
        command -p sleep 0.05
        tries=$((tries + 1))
    done
    start="$(engine_started "$pid")"
    printf 'slot %s\npid %s\nstart %s\nsocket %s\ntree %s\n' "$slot" "$pid" "$start" "$sock" "$tree" > "$record"
    if ! err="$(engine_qmp \
        "{\"execute\":\"chardev-add\",\"arguments\":{\"id\":\"c-$run\",\"backend\":{\"type\":\"socket\",\"data\":{\"addr\":{\"type\":\"unix\",\"data\":{\"path\":\"$sock\"}},\"server\":false}}}}" \
        "{\"execute\":\"device_add\",\"arguments\":{\"driver\":\"vhost-user-fs-pci\",\"id\":\"fs-$run\",\"chardev\":\"c-$run\",\"tag\":\"$run\",\"bus\":\"flth_rp$slot\"}}" 2>&1 >/dev/null)"; then
        echo "vm: $tree could not be attached to the guest: $err" >&2
        # No device reached the guest, so nothing can be using the daemon.
        engine_qmp "{\"execute\":\"chardev-remove\",\"arguments\":{\"id\":\"c-$run\"}}" >/dev/null 2>&1 || true
        kill -TERM "$pid" 2>/dev/null || true
        rm -f "$record"
        return 1
    fi
}

# engine_tree_attached <run>: 0 when its device is on record and its virtiofsd is
# alive, 1 when it is not attached, 3 when it is attached and its virtiofsd has gone.
engine_tree_attached() {
    local record pid start
    record="$(engine_attached_dir)/$1"
    [ -f "$record" ] || return 1
    pid="$(sed -n 's/^pid //p' "$record")"
    start="$(sed -n 's/^start //p' "$record")"
    [ -n "$pid" ] && [ "$(engine_started "$pid")" = "$start" ] || return 3
    return 0
}

# The runs with a device on record, one a line.
engine_attached_runs() {
    local record
    for record in "$(engine_attached_dir)"/*; do
        [ -f "$record" ] || continue
        case "$record" in *.log | *.pid) continue ;; esac
        printf '%s\n' "${record##*/}"
    done
}

# engine_tree_record <run> <tree|pid>: the tree a run's device serves, or its
# virtiofsd's pid, from the record; nothing when there is none.
engine_tree_record() { sed -n "s/^$2 //p" "$(engine_attached_dir)/$1" 2>/dev/null; }

# The slot of a run's device, for the guest's side of a detach.
engine_tree_slot() { sed -n 's/^slot //p' "$(engine_attached_dir)/$1" 2>/dev/null; }

# engine_detach_tree <run>: remove a run's device and then stop its virtiofsd. The
# guest must have let go of the mount already (lib/guest-run.sh, end), unless the
# daemon has died, when nothing may touch the mount and the device goes first.
#
# The Mac's own box boots a kernel with no ACPI, and a device_del waits five seconds
# after the attention button before the guest powers the slot off: the guest is asked
# to power it off itself, which QEMU takes as the unplug, about a second. The Debian
# cloud box, on any host, takes device_del as it is.
engine_detach_tree() {
    local run="$1" record slot pid start tries=0
    record="$(engine_attached_dir)/$run"
    slot="$(engine_tree_slot "$run")"
    pid="$(sed -n 's/^pid //p' "$record" 2>/dev/null)"
    start="$(sed -n 's/^start //p' "$record" 2>/dev/null)"
    if engine_alive "$(engine_identity)" && engine_devices 2>/dev/null | grep -x "fs-$run" >/dev/null; then
        if [ "$(flth_guest_box)" = rpi ] && [ -n "$slot" ]; then
            engine_run "echo 0 > /sys/bus/pci/slots/$slot/power" >/dev/null 2>&1 || true
            # A second at most, measured; a guest that did not power it off by three
            # is asked the slower way.
            while engine_devices 2>/dev/null | grep -x "fs-$run" >/dev/null && [ "$tries" -lt 30 ]; do
                command -p sleep 0.1
                tries=$((tries + 1))
            done
            if engine_devices 2>/dev/null | grep -x "fs-$run" >/dev/null; then
                engine_qmp "{\"execute\":\"device_del\",\"arguments\":{\"id\":\"fs-$run\"}}" >/dev/null 2>&1 || true
            fi
        else
            engine_qmp "{\"execute\":\"device_del\",\"arguments\":{\"id\":\"fs-$run\"}}" >/dev/null 2>&1 || true
        fi
        while engine_devices 2>/dev/null | grep -x "fs-$run" >/dev/null; do
            if [ "$tries" -ge 300 ]; then
                echo "vm: the guest did not let go of run $run's device in 30s; its virtiofsd is left running, since stopping it now could wedge the guest." >&2
                return 1
            fi
            command -p sleep 0.1
            tries=$((tries + 1))
        done
        engine_qmp "{\"execute\":\"chardev-remove\",\"arguments\":{\"id\":\"c-$run\"}}" >/dev/null 2>&1 || true
    fi
    # The device has gone, or the guest has: the daemon ends by itself, and is told to
    # if it has not.
    if [ -n "$pid" ] && [ "$(engine_started "$pid")" = "$start" ]; then
        tries=0
        while kill -0 "$pid" 2>/dev/null && [ "$tries" -lt 50 ]; do command -p sleep 0.1; tries=$((tries + 1)); done
        kill -TERM "$pid" 2>/dev/null || true
    fi
    rm -f "$record" "$record.log" "$(engine_vfs_socket "$run")"
}

# Every record and daemon, for a guest that has gone: nothing can use them now.
engine_forget_attached() {
    local run pid start record
    for record in "$(engine_attached_dir)"/*; do
        [ -f "$record" ] || continue
        case "$record" in *.log | *.pid) rm -f "$record"; continue ;; esac
        run="${record##*/}"
        pid="$(sed -n 's/^pid //p' "$record")"
        start="$(sed -n 's/^start //p' "$record")"
        if [ -n "$pid" ] && [ "$(engine_started "$pid")" = "$start" ]; then
            kill -TERM "$pid" 2>/dev/null || true
        fi
        rm -f "$record" "$(engine_vfs_socket "$run")"
    done
}
