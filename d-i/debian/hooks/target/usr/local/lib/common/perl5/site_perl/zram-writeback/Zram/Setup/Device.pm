package Zram::Setup::Device;

use strict;
use warnings;

use Moo;
use MooX::StrictConstructor;

use Time::HiRes qw(sleep);
use Zram::Config qw(cfg cfg_default);
use Zram::Error qw(fatal);
use Zram::Logger qw(log_msg);
use Zram::Setup::BackingDevice;
use Zram::Setup::Sysfs;
use Zram::Procfs qw(mem_total_bytes);
use Zram::Sizing qw(bytes_to_writeback_pages);
use Zram::Swap qw(swap_active);
use Zram::Sysfs qw(normalize_attr read_uint_attr write_attr_optional);
use Zram::Tuning qw(writeback_batch_size_for_state);
use lib '__INSTALLER_PATH_DIR_PERL5_SITE_PERL__/runtime';
use Managed::Process qw(capture_command status_from_wait);

has sysfs => (is => 'ro', default => sub { Zram::Setup::Sysfs->new() });
has backing => (is => 'ro', default => sub { Zram::Setup::BackingDevice->new() });

sub _active_compressor {
    my ($advertised) = @_;
    return undef if !defined $advertised;
    return $1 if $advertised =~ /\[([A-Za-z0-9_.:+-]+)\]/;
    return $1 if $advertised =~ /\A([A-Za-z0-9_.:+-]+)\z/;
    return undef;
}

sub _run {
    my ($self, @command) = @_;
    my $result = capture_command(
        argv => \@command,
        timeout => cfg_default('ZRAM_COMMAND_TIMEOUT_SEC', 30),
        limit => 65_536,
    );
    my $status = status_from_wait($result->{status});
    log_msg('warning', 'zram child stderr=' . substr($result->{stderr} // '', 0, 512))
        if ($status != 0 && length($result->{stderr} // ''));
    return $status == 0;
}

sub _run_quiet { my ($self, @command) = @_; return $self->_run(@command); }

sub _wait_for_block {
    my ($self, $device, $timeout) = @_;
    my $deadline = time() + $timeout;
    while (time() < $deadline) {
        return 1 if -b $device;
        sleep 0.2;
    }
    return -b $device ? 1 : 0;
}

sub _is_uninitialized {
    my ($self) = @_;
    my $state = $self->sysfs()->read('initstate');
    my $size = $self->sysfs()->read_uint('disksize') // 0;
    return $size == 0 && (!defined($state) || $state eq '' || $state eq '0') ? 1 : 0;
}

sub _wait_uninitialized {
    my ($self, $timeout) = @_;
    my $deadline = time() + $timeout;
    while (time() < $deadline) {
        return 1 if $self->_is_uninitialized();
        sleep 0.2;
    }
    return $self->_is_uninitialized();
}

sub _wait_swap_inactive {
    my ($self, $timeout) = @_;
    my $deadline = time() + $timeout;
    while (time() < $deadline) {
        return 1 if !swap_active(cfg('ZRAM_SWAP_DEVICE'));
        sleep 0.2;
    }
    return !swap_active(cfg('ZRAM_SWAP_DEVICE'));
}

sub _try_sysfs_reset {
    my ($self) = @_;
    my $path = $self->sysfs()->path('reset');
    return 0 if !-e $path || !-w $path;
    open my $fh, '>', $path or return 0;
    my $ok = print {$fh} "1\n";
    $ok = close($fh) && $ok;
    return $ok ? 1 : 0;
}

sub _reset_with_retry {
    my ($self, $device) = @_;
    for my $attempt (1 .. 8) {
        return 1 if $self->_is_uninitialized();
        my $requested = $self->_run_quiet('__INSTALLER_PATH_DIR_USR__/sbin/zramctl', '--reset', $device);
        $requested ||= $self->_try_sysfs_reset();
        return 1 if $requested && $self->_wait_uninitialized(2);
        sleep 0.25 if $attempt < 8;
    }
    return 0;
}

sub _clear_runtime_state {
    my ($self) = @_;
    my $runtime = cfg('ZRAM_RUNTIME_DIR');
    my $name = cfg('ZRAM_SWAP_DEVICE_NAME');
    for my $path ("$runtime/$name.metrics") {
        next if !-e $path && !-l $path;
        -d $path and fatal("unexpected directory in zram runtime state path: $path");
        unlink $path or fatal("failed to clear zram runtime state $path: $!");
    }
}

sub reset {
    my ($self) = @_;
    my $device = cfg('ZRAM_SWAP_DEVICE');
    -d cfg('ZRAM_SYSFS') or fatal('zram sysfs path is unavailable: ' . cfg('ZRAM_SYSFS'));
    if (swap_active($device)) {
        $self->_run('__INSTALLER_PATH_DIR_USR__/sbin/swapoff', $device)
            or fatal("failed to swapoff $device");
        $self->_wait_swap_inactive(30) or fatal("zram swap stayed active after swapoff: $device");
    }
    if (!$self->_is_uninitialized()) {
        $self->_reset_with_retry($device)
            or fatal("zram reset stayed busy after bounded retries for $device");
    }
    $self->_clear_runtime_state();
    log_msg('info', 'event=explicit-reset device=' . $device);
    return 1;
}

sub _memory_mib {
    my ($self) = @_;
    my $bytes = mem_total_bytes();
    defined($bytes) && $bytes > 0 or fatal('unable to determine total RAM; zram setup is degraded');
    return int(($bytes + 1_048_575) / 1_048_576);
}

sub _backing_mib {
    my ($self) = @_;
    my $device = cfg('ZRAM_BACKING_DEVICE');
    -b $device or fatal("missing block device for size probe: $device");
    my $result = capture_command(
        argv => ['__INSTALLER_PATH_DIR_USR__/sbin/blockdev', '--getsize64', $device],
        timeout => cfg_default('ZRAM_COMMAND_TIMEOUT_SEC', 30),
        limit => 1024,
    );
    my $status = status_from_wait($result->{status});
    $status == 0 or fatal("unable to determine block device size for $device");
    my ($bytes) = ($result->{stdout} // '') =~ /\A([0-9]+)\s*\z/;
    defined($bytes) && $bytes > 0 or fatal("unable to determine block device size for $device");
    return int($bytes / 1_048_576);
}

sub _dynamic_sizes {
    my ($self) = @_;
    my $ram = $self->_memory_mib();
    my $size = int(($ram * cfg('ZRAM_SIZE_PERCENT') + 99) / 100);
    $size = cfg('ZRAM_SIZE_MIN_MIB') if $size < cfg('ZRAM_SIZE_MIN_MIB');
    $size = cfg('ZRAM_SIZE_MAX_MIB') if $size > cfg('ZRAM_SIZE_MAX_MIB');
    my $memory_base = $size < $ram ? $size : $ram;
    my $mem_limit = int(($memory_base * cfg('ZRAM_MEM_LIMIT_PERCENT') + 99) / 100);
    $mem_limit = $size if $mem_limit > $size;
    my $writeback_pages = 0;
    if (cfg('ZRAM_WRITEBACK_ENABLED') && cfg('ZRAM_WRITEBACK_LIMIT_ENABLE')) {
        my $backing_mib = $self->_backing_mib();
        my $reserve_mib = cfg_default('ZRAM_BACKING_RESERVE_MIB', 128);
        $backing_mib > $reserve_mib
            or fatal('zram backing device is too small after reserve');
        my $usable_mib = $backing_mib - $reserve_mib;
        my $limit_mib = int(($size * cfg('ZRAM_WRITEBACK_LIMIT_PCT') + 99) / 100);
        my $cap_mib = int($usable_mib / 2);
        $cap_mib = $usable_mib if $cap_mib < 1024;
        $limit_mib = $cap_mib if $limit_mib > $cap_mib;
        $writeback_pages = bytes_to_writeback_pages('zram writeback limit', $limit_mib * 1_048_576);
    }
    return ($size, $mem_limit, $writeback_pages);
}

sub _configure_algorithms {
    my ($self) = @_;
    my $available = $self->sysfs()->read('comp_algorithm') // '';
    my $primary = cfg('ZRAM_COMPRESSION_ALGORITHM');
    $available =~ /(?:\A|\s|\[)\Q$primary\E(?:\]|\s|\z)/
        or fatal("primary zram algorithm $primary is unavailable");
    $self->sysfs()->required('comp_algorithm', $primary, 'zram comp_algorithm');
    my $active = _active_compressor($self->sysfs()->read('comp_algorithm'));
    defined($active) && $active eq $primary
        or fatal("zram primary compressor readback differs from policy: active=" . (defined($active) ? $active : 'unknown') . " configured=$primary");
    my $recomp = $self->sysfs()->read('recomp_algorithm');
    for my $tier (1 .. 3) {
        next if !cfg("ZRAM_TIER${tier}_ENABLE");
        if (!defined($recomp) || $recomp eq '' || !-w $self->sysfs()->path('recomp_algorithm')) {
            log_msg('warning', "zram secondary tier $tier unavailable; primary compressor remains active");
            next;
        }
        my $algorithm = cfg("ZRAM_TIER${tier}_ALGORITHM");
        my $priority = cfg("ZRAM_TIER${tier}_PRIORITY");
        my $value = "algo=$algorithm priority=$priority";
        $self->sysfs()->optional('recomp_algorithm', $value, "zram recompression tier $tier")
            or log_msg('warning', "zram recompression tier $tier selector was not accepted");
        my $level = cfg("ZRAM_TIER${tier}_LEVEL");
        if ($level > 0 && -e $self->sysfs()->path('algorithm_params')
            && -w $self->sysfs()->path('algorithm_params')) {
            # algorithm_params is a complete replacement for the selected
            # priority. Keep the priority in the parameter record so tiers
            # using the same algorithm retain independent settings.
            my $params = "algo=$algorithm priority=$priority level=$level";
            $self->sysfs()->optional('algorithm_params', $params, "zram recompression tier $tier parameters")
                or log_msg('warning', "zram recompression tier $tier parameters were not accepted");
        }
    }
    my $params = cfg('ZRAM_ALGORITHM_PARAMS');
    $self->sysfs()->optional('algorithm_params', $params, 'zram algorithm_params')
        if defined($params) && $params ne '';
}

sub _validate_active_compressor {
    my ($self) = @_;
    my $algorithm = normalize_attr($self->sysfs()->path('comp_algorithm')) // '';
    my $active = _active_compressor($algorithm);
    defined($active) && $active eq cfg('ZRAM_COMPRESSION_ALGORITHM')
        or fatal('active zram primary compressor differs from policy; remediation requires explicit reset');
    return 1;
}

sub _configure_writeback {
    my ($self, $writeback_pages) = @_;
    return 0 if !cfg('ZRAM_WRITEBACK_ENABLED');
    my $backing_path = $self->sysfs()->path('backing_dev');
    if (!-e $backing_path || !-w $backing_path) {
        log_msg('warning', 'zram backing_dev is unavailable; continuing in zram-only mode');
        return 0;
    }
    $self->sysfs()->optional('backing_dev', cfg('ZRAM_BACKING_DEVICE'), 'zram backing_dev')
        or return 0;
    if (cfg('ZRAM_COMPRESSED_WRITEBACK')) {
        $self->sysfs()->optional('compressed_writeback', 'yes', 'zram compressed_writeback');
    }
    $self->sysfs()->optional('writeback_batch_size', writeback_batch_size_for_state('normal'), 'zram initial writeback_batch_size');
    $self->sysfs()->optional('writeback_limit_enable', cfg('ZRAM_WRITEBACK_LIMIT_ENABLE'), 'zram writeback_limit_enable');
    $self->sysfs()->optional('writeback_limit', $writeback_pages, 'zram writeback_limit')
        if cfg('ZRAM_WRITEBACK_LIMIT_ENABLE');
    return 1;
}

sub _reconcile_active {
    my ($self, $size_mib, $mem_mib, %opts) = @_;
    my $device = cfg('ZRAM_SWAP_DEVICE');
    my $effective_size = $self->sysfs()->read_uint('disksize') // 0;
    my $effective_mem = $self->sysfs()->read_uint('mem_limit') // 0;
    my $want_size = $size_mib * 1_048_576;
    my $want_mem = $mem_mib * 1_048_576;
    $effective_size == $want_size or fatal("active zram disksize mismatch: effective=$effective_size requested=$want_size; reset is an explicit maintenance action");
    $effective_mem == $want_mem or fatal("active zram mem_limit mismatch: effective=$effective_mem requested=$want_mem; reset is an explicit maintenance action");
    $self->_validate_active_compressor() if !$opts{compressor_validated};
    if (cfg('ZRAM_WRITEBACK_ENABLED')) {
        my $backing = normalize_attr($self->sysfs()->path('backing_dev')) // '';
        my $configured = cfg('ZRAM_BACKING_DEVICE');
        $backing eq $configured or fatal('active zram backing device differs from policy; remediation requires explicit reset');
    } else {
        my $backing = normalize_attr($self->sysfs()->path('backing_dev')) // '';
        $backing eq '' or fatal('active zram writeback backing differs from disabled policy; remediation requires explicit reset');
    }
    $self->sysfs()->optional('writeback_batch_size', writeback_batch_size_for_state('normal'), 'zram reconcile writeback_batch_size');
    log_msg('info', "event=setup-reconciled device=$device logical_mib=$size_mib mem_limit_mib=$mem_mib reset=0 swapoff=0 mkswap=0");
    return 1;
}

sub start {
    my ($self) = @_;
    my $device = cfg('ZRAM_SWAP_DEVICE');
    if (!-b $device) {
        $self->_run('__INSTALLER_PATH_DIR_USR__/sbin/modprobe', 'zram', 'num_devices=1')
            or fatal('failed to load zram kernel module');
    }
    $self->_wait_for_block($device, 10) or fatal("zram device node not present: $device");
    -d cfg('ZRAM_SYSFS') or fatal('zram sysfs path is unavailable: ' . cfg('ZRAM_SYSFS'));
    my $uninitialized = $self->_is_uninitialized();
    $self->_validate_active_compressor() if !$uninitialized;
    my ($size_mib, $mem_mib, $writeback_pages) = $self->_dynamic_sizes();
    if (!$uninitialized) {
        $self->_reconcile_active($size_mib, $mem_mib, compressor_validated => 1);
        $self->backing()->prepare() if cfg('ZRAM_WRITEBACK_ENABLED');
        if (!swap_active($device)) {
            $self->_run('__INSTALLER_PATH_DIR_USR__/sbin/swapon', '-p', cfg('ZRAM_SWAP_PRIORITY'), $device)
                or fatal("failed to activate matching zram swap $device");
        }
        return 0;
    }
    my $streams = cfg('ZRAM_MAX_COMP_STREAMS');
    $self->sysfs()->optional('max_comp_streams', $streams, 'zram max_comp_streams') if $streams > 0;
    $self->_configure_algorithms();
    for my $attribute (qw(mem_limit disksize)) {
        my $path = $self->sysfs()->path($attribute);
        -e $path && -w $path or fatal("zram $attribute is unavailable at $path");
    }
    my $backing_prepared = 0;
    if (cfg('ZRAM_WRITEBACK_ENABLED')) {
        my $backing_path = $self->sysfs()->path('backing_dev');
        if (-e $backing_path && -w $backing_path) {
            $self->backing()->prepare();
            $backing_prepared = 1;
        } else {
            log_msg('warning', 'zram backing_dev is unavailable; continuing in zram-only mode');
        }
    }
    my $writeback_configured = $self->_configure_writeback($writeback_pages);
    if (!$writeback_configured && $backing_prepared) {
        $self->backing()->close();
        $backing_prepared = 0;
    }
    if (!write_attr_optional($self->sysfs()->path('mem_limit'), $mem_mib * 1_048_576, 'zram mem_limit')) {
        $self->backing()->close() if $backing_prepared;
        fatal('failed to set zram mem_limit');
    }
    if (!write_attr_optional($self->sysfs()->path('disksize'), $size_mib * 1_048_576, 'zram disksize')) {
        $self->backing()->close() if $backing_prepared;
        fatal('failed to set zram disksize');
    }
    if (!$self->_run('__INSTALLER_PATH_DIR_USR__/sbin/mkswap', '-L', 'zram0', $device)) {
        $self->reset() if !$self->_is_uninitialized();
        $self->backing()->close() if $backing_prepared;
        fatal("failed to format zram swap $device");
    }
    if (!$self->_run('__INSTALLER_PATH_DIR_USR__/sbin/swapon', '-p', cfg('ZRAM_SWAP_PRIORITY'), $device)) {
        $self->reset() if !$self->_is_uninitialized();
        $self->backing()->close() if $backing_prepared;
        fatal("failed to activate zram swap $device");
    }
    log_msg('info', "event=setup-active device=$device logical_mib=$size_mib mem_limit_mib=$mem_mib writeback_limit_4k=$writeback_pages reset=0");
    return 0;
}

sub stop {
    my ($self) = @_;
    log_msg('info', 'event=setup-stop device=' . cfg('ZRAM_SWAP_DEVICE'));
    $self->reset();
    $self->backing()->close() if cfg('ZRAM_WRITEBACK_ENABLED');
    log_msg('info', 'event=setup-stopped device=' . cfg('ZRAM_SWAP_DEVICE'));
    return 0;
}

sub wait_backing {
    my ($self) = @_;
    return 0 if !cfg('ZRAM_WRITEBACK_ENABLED');
    $self->backing()->wait_until_ready();
    return 0;
}

sub status {
    my ($self) = @_;
    my $device = cfg('ZRAM_SWAP_DEVICE');
    my $backing = cfg('ZRAM_BACKING_DEVICE');
    my $state = $self->sysfs()->read('initstate') // 'unknown';
    my $ro = -b $backing ? $self->backing()->_block_read_only($backing) : undef;
    printf "enabled=1\n";
    printf "zram_device=%s\n", $device;
    printf "zram_device_present=%d\n", -b $device ? 1 : 0;
    printf "zram_sysfs=%s\n", cfg('ZRAM_SYSFS');
    printf "zram_sysfs_exists=%d\n", -d cfg('ZRAM_SYSFS') ? 1 : 0;
    printf "zram_initialized=%d\n", $self->_is_uninitialized() ? 0 : 1;
    printf "zram_swap_active=%d\n", swap_active($device) ? 1 : 0;
    printf "backing_mapper=%s\n", cfg('ZRAM_BACKING_MAPPER_NAME');
    printf "backing_device=%s\n", $backing;
    printf "backing_mapper_exists=%d\n", -b $backing ? 1 : 0;
    printf "backing_mapper_writable=%d\n", defined($ro) && !$ro ? 1 : 0;
    printf "controller_socket=%s\n", cfg('ZRAM_CONTROL_SOCKET');
    printf "initstate=%s\n", $state;
    return 0;
}

1;
