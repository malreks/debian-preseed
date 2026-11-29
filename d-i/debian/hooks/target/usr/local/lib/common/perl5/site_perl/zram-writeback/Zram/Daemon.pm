package Zram::Daemon;

use strict;
use warnings;

use Errno qw(EINTR EAGAIN);
use Exporter qw(import);
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK O_RDWR FD_CLOEXEC F_GETFD F_SETFD);
use IO::Handle qw();
use IO::Poll qw(POLLERR POLLHUP POLLIN POLLNVAL POLLPRI);
use IO::Select;
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

use Zram::AtomicFile qw(write_atomic_text);
use Zram::Config qw(cfg cfg_default);
use Zram::Budget qw(refresh_daily_writeback_budget writeback_budget_pages_available);
use Zram::Control qw(control_socket_path);
use Zram::Daemon::Controller;
use Zram::Device qw(render_status_json);
use Zram::Error qw(fatal);
use Zram::Lock qw(ensure_runtime_dir try_acquire_lock);
use Zram::Logger qw(log_msg);
use Zram::Metrics qw(capture_zram_state);
use Zram::Policy qw(run_maintenance);
use Zram::Pressure qw(determine_pressure_state);
use Zram::Procfs qw(proc_path);
use Zram::Tuning qw(apply_writeback_batch_size);
use Zram::Sysfs qw(writeback_spec operation_accepted read_first_line);
use Zram::Types qw(validate_writeback_spec count_page_index_spec_pages);

our @EXPORT_OK = qw(run_daemon);

sub _set_nonblocking {
    my ($fh) = @_;
    my $flags = fcntl($fh, F_GETFL, 0);
    defined $flags && fcntl($fh, F_SETFL, $flags | O_NONBLOCK)
        or fatal('failed to set zram controller descriptor nonblocking');
    my $fdflags = fcntl($fh, F_GETFD, 0);
    defined $fdflags && fcntl($fh, F_SETFD, $fdflags | FD_CLOEXEC)
        or fatal('failed to set zram controller descriptor close-on-exec');
}

sub _register_psi_trigger {
    my ($resource, $kind, $stall_us, $window_us) = @_;
    return if !defined($stall_us) || $stall_us <= 0;
    my $path = proc_path('pressure', $resource);
    sysopen my $fh, $path, O_RDWR | O_NONBLOCK or return;
    _set_nonblocking($fh);
    my $trigger = "$kind $stall_us $window_us\n";
    if (!print {$fh} $trigger || !$fh->flush) {
        close $fh;
        return;
    }
    return { fh => $fh, resource => $resource, kind => $kind, stall_us => $stall_us, window_us => $window_us };
}

sub _psi_resource_enabled {
    my ($resource) = @_;
    return 0 if $resource eq 'cpu' && !cfg_default('ZRAM_CPU_PSI_ENABLE', 1);
    return 0 if $resource eq 'io' && !cfg_default('ZRAM_IO_PSI_ENABLE', 1);
    return 1;
}

sub _expected_trigger_count {
    my $count = 0;
    for my $resource (qw(memory cpu io)) {
        next if !_psi_resource_enabled($resource);
        for my $kind (qw(some full)) {
            my $stall = $kind eq 'some'
                ? cfg('ZRAM_DAEMON_PSI_SOME_STALL_US')
                : cfg('ZRAM_DAEMON_PSI_FULL_STALL_US');
            $count++ if defined($stall) && $stall > 0;
        }
    }
    return $count;
}

sub _register_triggers {
    my $window = cfg('ZRAM_DAEMON_PSI_WINDOW_US');
    my @triggers;
    for my $resource (qw(memory cpu io)) {
        next if !_psi_resource_enabled($resource);
        for my $kind (qw(some full)) {
            my $trigger = _register_psi_trigger(
                $resource, $kind,
                $kind eq 'some' ? cfg('ZRAM_DAEMON_PSI_SOME_STALL_US') : cfg('ZRAM_DAEMON_PSI_FULL_STALL_US'),
                $window,
            );
            if ($trigger) {
                push @triggers, $trigger;
                log_msg('info', "registered zram PSI trigger resource=$resource kind=$kind");
            } else {
                log_msg('warning', "zram PSI trigger unavailable resource=$resource kind=$kind; fallback sampling remains active");
            }
        }
    }
    return @triggers;
}

sub _open_control_socket {
    ensure_runtime_dir();
    my $path = control_socket_path();
    if (-e $path || -l $path) {
        -S $path or fatal('zram controller socket path is not a socket');
        my @st = lstat($path) or fatal('failed to inspect zram controller socket');
        $st[4] == 0 or fatal('zram controller socket is not root-owned');
        ($st[2] & 0777) == 0600 or fatal('zram controller socket has unsafe permissions');
        unlink $path or fatal("failed to replace stale zram controller socket: $!");
    }
    my $server = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $path, Listen => 8)
        or fatal("failed to create zram controller socket $path: $!");
    chmod 0600, $path or fatal("failed to protect zram controller socket $path: $!");
    _set_nonblocking($server);
    return $server;
}

sub _queue_request {
    my ($pending, $request) = @_;
    if ($request eq 'wake' || $request eq 'maintenance') {
        $pending->{wake} = 1;
        return 'ok queued';
    }
    if ($request =~ /\Amaintenance\s+--state=(normal|pressure|emergency)\z/) {
        $pending->{state} = $1;
        return 'ok queued';
    }
    if ($request =~ /\Awriteback-spec\s+(.+)\z/) {
        my $spec = $1;
        validate_writeback_spec('controller writeback request', $spec, 0, cfg('ZRAM_WRITEBACK_SPEC_MAX_BYTES'));
        $pending->{writeback} = $spec;
        return 'ok queued';
    }
    if ($request eq 'apply') {
        $pending->{apply} = 1;
        return 'ok queued';
    }
    return undef;
}

sub _handle_control_client {
    my ($client, $pending) = @_;
    _set_nonblocking($client);
    my $readable = IO::Select->new($client)->can_read(1);
    if (!$readable) {
        close $client;
        return;
    }
    my $buffer = '';
    my $read = sysread($client, $buffer, 4096);
    if (!defined($read) || $read == 0) {
        close $client;
        return;
    }
    $buffer =~ s/\A\s+//;
    $buffer =~ s/\s+\z//;
    my $response;
    if ($buffer eq 'status') {
        $response = 'ok ' . render_status_json();
    } elsif ($buffer eq 'metrics') {
        capture_zram_state('controller-query', scan_block_state => 0);
        $response = 'ok metrics';
    } else {
        $response = _queue_request($pending, $buffer) // 'error unsupported request';
    }
    print {$client} "$response\n";
    close $client;
}

sub _boot_id {
    return read_first_line(proc_path('sys/kernel/random/boot_id')) // '';
}

sub _read_controller_state {
    my $path = cfg('ZRAM_RUNTIME_DIR') . '/controller.state';
    return {} if !-f $path || -l $path;
    open my $fh, '<', $path or return {};
    my (%state, $bytes);
    while (my $line = <$fh>) {
        $bytes += length($line);
        last if $bytes > 16_384 || length($line) > 1024;
        chomp $line;
        my ($key, $value) = split /=/, $line, 2;
        next if !defined($key) || !defined($value);
        next if $key !~ /\A[A-Za-z0-9_]+\z/ || $value =~ /[\x00-\x1f\x7f]/;
        $state{$key} = $value;
    }
    close $fh;
    return {} if $bytes > 16_384;
    return { boot_mismatch => 1 } if defined($state{boot_id}) && $state{boot_id} ne _boot_id();
    return \%state;
}

sub _persist_controller_state {
    my ($controller) = @_;
    write_atomic_text(
        cfg('ZRAM_RUNTIME_DIR') . '/controller.state',
        join("\n",
            'schema_version=1',
            'boot_id=' . _boot_id(),
            'state=' . $controller->last_state(),
            'tuning_state=' . $controller->last_tuning_state(),
            'last_pass_at=' . ($controller->last_pass_at() // ''),
            'last_emergency_pass_at=' . ($controller->last_emergency_pass_at() // ''),
            'normal_since=' . ($controller->normal_since() // ''),
            'candidate_since=' . ($controller->candidate_since() // ''),
            'last_idle_mark_generation=' . $controller->last_idle_mark_generation(),
            'capability_generation=' . $controller->capability_generation(),
            'last_operation=' . $controller->last_operation(),
            'last_fault=' . $controller->last_fault(),
            'recovery_backoff_seconds=' . $controller->recovery_backoff_seconds(),
        ) . "\n",
        mode => 0600,
    );
}

sub _run_queued {
    my ($pending, $controller) = @_;
    if ($pending->{apply}) {
        apply_writeback_batch_size('normal');
        $pending->{apply} = 0;
    }
    if (defined $pending->{writeback}) {
        my $spec = delete $pending->{writeback};
        refresh_daily_writeback_budget();
        my $available = writeback_budget_pages_available();
        my $pages = count_page_index_spec_pages('controller writeback request', $spec);
        if (defined($available) && $pages > $available) {
            log_msg('warning', "controller writeback request suppressed by durable budget pages=$pages available=$available");
            return 1;
        }
        my $result = writeback_spec($spec);
        operation_accepted($result) or fatal('controller writeback request was rejected');
        refresh_daily_writeback_budget();
        return 1;
    }
    if (defined $pending->{state}) {
        my $state = delete $pending->{state};
        run_maintenance(state => $state, reasons => ['protected control request']);
        return 1;
    }
    if ($pending->{wake}) {
        $pending->{wake} = 0;
        return 1;
    }
    return 0;
}

sub run_daemon {
    return 0 if !cfg('ZRAM_DAEMON_ENABLED');
    return 0 if !cfg('ZRAM_PRESSURE_ENABLED');
    my $controller_lock = try_acquire_lock();
    defined $controller_lock or fatal('zram controller singleton is already owned');
    my @triggers = _register_triggers();
    my $server = _open_control_socket();
    my $signal_read;
    my $signal_write;
    pipe($signal_read, $signal_write) or fatal('failed to create zram controller signal pipe');
    _set_nonblocking($signal_read);
    _set_nonblocking($signal_write);
    my $stop = 0;
    local $SIG{TERM} = sub { syswrite($signal_write, 'T'); };
    local $SIG{INT} = sub { syswrite($signal_write, 'I'); };
    local $SIG{HUP} = sub { syswrite($signal_write, 'H'); };

    my $poll = IO::Poll->new();
    $poll->mask($server => POLLIN | POLLERR | POLLHUP);
    $poll->mask($signal_read => POLLIN | POLLERR | POLLHUP);
    for my $trigger (@triggers) {
        $poll->mask($trigger->{fh} => POLLPRI | POLLERR | POLLHUP | POLLNVAL);
    }
    my $controller = Zram::Daemon::Controller->new(
        pressure_cooldown_seconds => cfg('ZRAM_DAEMON_PRESSURE_COOLDOWN_SEC'),
        emergency_cooldown_seconds => cfg('ZRAM_DAEMON_EMERGENCY_COOLDOWN_SEC'),
        recovery_hysteresis_seconds => cfg('ZRAM_DAEMON_RECOVERY_HYSTERESIS_SEC'),
        entry_dwell_seconds => cfg_default('ZRAM_DAEMON_ENTRY_DWELL_SEC', 3),
        minimum_dwell_seconds => cfg_default('ZRAM_DAEMON_MIN_DWELL_SEC', 5),
        jitter_percent => cfg_default('ZRAM_DAEMON_JITTER_PERCENT', 10),
    );
    my $saved_state = _read_controller_state();
    if ($saved_state->{boot_mismatch}) {
        $controller->last_state('recovery');
        $controller->last_tuning_state('normal');
    } elsif (%{$saved_state}) {
        $controller->restore($saved_state);
    }
    my %pending;
    my $fallback_min = cfg_default('ZRAM_DAEMON_FALLBACK_SAMPLE_MIN_SEC', 1);
    my $fallback_max = cfg_default('ZRAM_DAEMON_FALLBACK_SAMPLE_MAX_SEC', 60);
    my $expected_triggers = _expected_trigger_count();
    my $safe_sampler = @triggers != $expected_triggers;
    my $fallback_ceiling = $safe_sampler
        ? ($fallback_min * 2 < $fallback_max ? $fallback_min * 2 : $fallback_max)
        : $fallback_max;
    my $fallback = $safe_sampler ? $fallback_min : $fallback_max;
    my $next_sample = clock_gettime(CLOCK_MONOTONIC);
    log_msg('info', 'zram single-writer controller started');

    while (!$stop) {
        my $now = clock_gettime(CLOCK_MONOTONIC);
        my $deadline = $next_sample - $now;
        $deadline = 0 if $deadline < 0;
        my $ready = $poll->poll($deadline);
        if (!defined($ready) || $ready < 0) {
            next if $! == EINTR;
            fatal("zram controller poll failed: $!");
        }
        my $event = 0;
        if ($poll->events($signal_read) & POLLIN) {
            sysread($signal_read, my $signal, 32);
            $stop = 1 if defined($signal) && $signal =~ /[TI]/;
            $event = 1 if defined($signal) && $signal =~ /H/;
        }
        if ($poll->events($server) & POLLIN) {
            my $client = $server->accept();
            _handle_control_client($client, \%pending) if $client;
            $event = 1;
        }
        for my $trigger (@triggers) {
            next if $trigger->{closed};
            my $events = $poll->events($trigger->{fh});
            if ($events & (POLLERR | POLLHUP | POLLNVAL)) {
                log_msg('warning', "zram PSI trigger closed resource=$trigger->{resource} kind=$trigger->{kind}");
                # A descriptor can disappear after successful registration.
                # Treat that as a permanent loss of the event-driven path for
                # this daemon instance and immediately return to bounded
                # short-interval sampling.
                $trigger->{closed} = 1;
                $poll->remove($trigger->{fh});
                close $trigger->{fh};
                $safe_sampler = 1;
                $fallback_ceiling = $fallback_min * 2 < $fallback_max
                    ? $fallback_min * 2 : $fallback_max;
                $fallback = $fallback_min;
                $next_sample = clock_gettime(CLOCK_MONOTONIC) + $fallback_min;
                next;
            }
            $event = 1 if $events & POLLPRI;
        }
        $now = clock_gettime(CLOCK_MONOTONIC);
        if ($now >= $next_sample) {
            $event = 1;
            $next_sample = $now + $fallback;
            $fallback = $fallback < $fallback_ceiling ? $fallback * 2 : $fallback_ceiling;
        }
        if (!$event && !%pending) {
            next;
        }
        my ($state, $reasons) = determine_pressure_state();
        my $decision = $controller->observe($now, $state);
        my $ran = _run_queued(\%pending, $controller);
        if (!$ran && $decision->{run} && !$decision->{degraded}) {
            my $policy_state = $decision->{state} eq 'critical' ? 'emergency' :
                $decision->{state} eq 'elevated' ? 'pressure' : 'normal';
            run_maintenance(state => $policy_state, reasons => $reasons);
            $controller->pass_completed($decision->{state}, clock_gettime(CLOCK_MONOTONIC));
            $controller->last_operation('maintenance-' . $policy_state);
            _persist_controller_state($controller);
        }
        $controller->tuning_applied($decision->{tune}) if defined $decision->{tune};
        my $active_triggers = scalar grep { !$_->{closed} } @triggers;
        $fallback = $fallback_max if !$safe_sampler && $active_triggers == $expected_triggers;
    }
    # Stop accepting work, then close the socket and persist a final bounded snapshot.
    close $server;
    close $_->{fh} for @triggers;
    close $signal_read;
    close $signal_write;
    unlink control_socket_path() if -S control_socket_path();
    capture_zram_state('controller-stop', scan_block_state => 0);
    _persist_controller_state($controller);
    close $controller_lock;
    log_msg('info', 'zram single-writer controller stopped');
    return 0;
}

1;
