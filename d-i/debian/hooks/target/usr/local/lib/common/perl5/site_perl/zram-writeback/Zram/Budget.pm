package Zram::Budget;

use strict;
use warnings;

use Exporter qw(import);
use File::Basename qw(basename);
use Cwd qw(abs_path);
use POSIX qw(strftime);
use Zram::AtomicFile qw(write_atomic_text);
use Zram::Config qw(cfg cfg_default);
use Zram::Error qw(fatal);
use Zram::Lock qw(ensure_runtime_dir);
use Zram::Logger qw(log_msg);
use Zram::Sizing qw(bytes_to_writeback_pages);
use Zram::Sysfs qw(read_first_line read_uint_attr write_attr_optional);

our @EXPORT_OK = qw(
  budget_state_file refresh_daily_writeback_budget writeback_budget_allows
  writeback_budget_pages_available writeback_budget_remaining
);

use constant MAX_STATE_BYTES => 16_384;
use constant MAX_STATE_LINE_BYTES => 1024;

sub budget_state_file {
    my $configured = cfg_default('ZRAM_LEDGER_FILE', '');
    return $configured if defined($configured) && $configured ne '';
    return cfg('ZRAM_RUNTIME_DIR') . '/wear-ledger.state';
}

sub _today_utc { return strftime('%Y-%m-%d', gmtime(time)); }
sub _identity_key {
    my $path = cfg_default('ZRAM_IDENTITY_FILE', '');
    return undef if $path eq '' || !-f $path || -l $path;
    open my $fh, '<', $path or return undef;
    my $value = '';
    while (my $line = <$fh>) { $value .= $line; last if length($value) > 4096; }
    close $fh;
    return undef if $value eq '' || length($value) > 4096;
    $value =~ s/[\r\n]+/;/g;
    return $value;
}

sub _read_state {
    my $path = budget_state_file();
    my %state;
    if (-e $path || -l $path) {
        my @st = lstat($path);
        return undef if !@st || ($st[2] & 0170000) != 0100000 || ($st[2] & 0777) != 0600;
        return undef if $st[4] != 0 && !(cfg_default('ZRAM_DRY_RUN', 0) && $st[4] == $>);
    }
    if (open my $fh, '<', $path) {
        my $bytes = 0;
        while (my $line = <$fh>) {
            $bytes += length($line);
            $bytes <= MAX_STATE_BYTES or fatal("zram wear ledger $path is too large");
            length($line) <= MAX_STATE_LINE_BYTES or fatal("zram wear ledger $path has an oversized line");
            chomp $line;
            my ($key, $value) = $line =~ /\A([A-Za-z0-9_]+)=(.*)\z/;
            return undef if !defined($key) || exists $state{$key};
            return undef if $value =~ /[\r\n\x00-\x1f\x7f]/;
            $state{$key} = $value;
        }
        close $fh;
    }
    return \%state;
}

sub _write_state {
    my ($state) = @_;
    ensure_runtime_dir();
    my @lines;
    for my $key (sort keys %{$state}) {
        my $value = defined($state->{$key}) ? $state->{$key} : '';
        $value =~ s/[\r\n]//g;
        push @lines, "$key=$value";
    }
    write_atomic_text(budget_state_file(), join("\n", @lines) . "\n", mode => 0600);
}

sub _history_read {
    my ($encoded) = @_;
    my %history;
    return \%history if !defined($encoded) || $encoded eq '';
    for my $record (split /,/, $encoded) {
        my ($date, $pages) = split /:/, $record, 2;
        next if !defined($date) || !defined($pages);
        next if $date !~ /\A20[0-9]{2}-[0-9]{2}-[0-9]{2}\z/;
        next if $pages !~ /\A[0-9]{1,20}\z/;
        $history{$date} = 0 + $pages;
    }
    return \%history;
}

sub _counter {
    my ($state, $key) = @_;
    my $value = $state->{$key};
    return 0 if !defined($value) || $value !~ /\A[0-9]{1,20}\z/;
    return 0 + $value;
}

sub _history_write {
    my ($history) = @_;
    my @dates = sort keys %{$history};
    splice @dates, 0, @dates - 7 if @dates > 7;
    my @records = map { $_ . ':' . (0 + ($history->{$_} // 0)) } @dates;
    return join ',', @records;
}

sub _pages_from_bytes {
    my ($label, $bytes) = @_;
    return 0 if !defined($bytes) || $bytes <= 0;
    return bytes_to_writeback_pages($label, $bytes);
}

sub _default_daily_pages {
    my $media = lc(cfg_default('ZRAM_MEDIA_CLASS', 'unknown'));
    return 32_768 if $media eq 'emmc';
    return 262_144 if $media eq 'ssd' || $media eq 'nvme';
    return 65_536;
}

sub _daily_limit_pages {
    my $configured = _pages_from_bytes('writeback.daily_writeback_limit', cfg('ZRAM_DAILY_WRITEBACK_LIMIT_BYTES'));
    return $configured > 0 ? $configured : _default_daily_pages();
}

sub _rolling_limit_pages {
    my $configured = _pages_from_bytes('writeback.rolling_writeback_limit', cfg_default('ZRAM_ROLLING_WRITEBACK_LIMIT_BYTES', 0));
    return $configured > 0 ? $configured : _daily_limit_pages() * 7;
}

sub _lifetime_limit_pages {
    return _pages_from_bytes('writeback.lifetime_writeback_limit', cfg_default('ZRAM_LIFETIME_WRITEBACK_LIMIT_BYTES', 0));
}

sub _health_available {
    my $media = lc(cfg_default('ZRAM_MEDIA_CLASS', 'unknown'));
    my $gate = lc(cfg_default('ZRAM_HEALTH_GATE', 'required'));
    return 1 if $gate eq 'none' || $gate eq 'advisory';
    return 1 if $media ne 'ssd' && $media ne 'nvme';
    my $raw = cfg_default('ZRAM_BACKING_RAW_DEVICE', '');
    my $canonical = $raw ne '' ? abs_path($raw) : undef;
    return 0 if !defined($canonical);
    my $name = basename($canonical);
    return 0 if $name !~ /\A[A-Za-z0-9_.:+-]+\z/;
    for my $path (
        cfg_default('ZRAM_SYSFS_ROOT', '/sys') . "/class/block/$name/device/health",
        cfg_default('ZRAM_SYSFS_ROOT', '/sys') . "/class/block/$name/device/state",
    ) {
        my $value = read_first_line($path);
        return 1 if defined($value) && $value =~ /\A(?:PASSED|pass|good|running|active|live|online)\z/i;
    }
    return 0;
}

sub _bd_writes {
    my $line = read_first_line(cfg('ZRAM_SYSFS') . '/bd_stat');
    return undef if !defined($line);
    my @fields = split ' ', $line;
    return undef if !defined($fields[2]) || $fields[2] !~ /\A[0-9]+\z/;
    return 0 + $fields[2];
}

sub refresh_daily_writeback_budget {
    return 0 if !cfg('ZRAM_WRITEBACK_ENABLED');
    my $today = _today_utc();
    my $identity = _identity_key();
    if (!defined($identity)) {
        log_msg('warning', 'zram wear ledger identity unavailable; writeback is fail-closed');
        return 0;
    }
    my $state = _read_state();
    if (!defined($state)) {
        log_msg('warning', 'zram wear ledger is malformed or has unsafe ownership; writeback is fail-closed');
        return 0;
    }
    if (defined($state->{identity_key}) && $state->{identity_key} ne $identity) {
        # A single ledger file must never carry wear from one backing device
        # into another. Keep the identity marker and start a new accounting
        # epoch. Restarting with the same marker retains lifetime totals.
        $state = {
            identity_key => $identity,
            daily_date => $today,
            daily_pages => 0,
            daily_history => '',
            rolling_pages => 0,
            lifetime_pages => 0,
            reset_generation => 1 + _counter($state, 'reset_generation'),
        };
        log_msg('warning', 'zram backing identity changed; wear ledger entered a new accounting epoch');
    } else {
        $state->{identity_key} = $identity;
    }
    $state->{daily_date} = $today if !defined($state->{daily_date}) || $state->{daily_date} eq '';
    $state->{daily_pages} = _counter($state, 'daily_pages');
    $state->{rolling_pages} = _counter($state, 'rolling_pages');
    $state->{lifetime_pages} = _counter($state, 'lifetime_pages');
    $state->{reset_generation} = _counter($state, 'reset_generation');
    if ($state->{daily_date} ne $today) {
        $state->{daily_date} = $today;
        $state->{daily_pages} = 0;
    }
    my $history = _history_read($state->{daily_history});
    my $current = _bd_writes();
    if (defined($current)) {
        my $last_bd_writes = _counter($state, 'last_bd_writes');
        if (defined($state->{last_bd_writes}) && $current < $last_bd_writes) {
            $state->{reset_generation}++;
            log_msg('info', 'zram kernel writeback counter reset reconciled; lifetime ledger retained');
        } elsif (defined($state->{last_bd_writes})) {
            my $delta = $current - $last_bd_writes;
            $state->{daily_pages} += $delta;
            $state->{lifetime_pages} += $delta;
            $history->{$today} = 0 + ($history->{$today} // 0) + $delta;
        }
        $state->{last_bd_writes} = $current;
    }
    $state->{daily_history} = _history_write($history);
    my $retained_history = _history_read($state->{daily_history});
    $state->{rolling_pages} = 0;
    $state->{rolling_pages} += $retained_history->{$_} for keys %{$retained_history};
    my $limit = _daily_limit_pages();
    if (cfg('ZRAM_WRITEBACK_LIMIT_ENABLE') && $limit > 0) {
        write_attr_optional(cfg('ZRAM_SYSFS') . '/writeback_limit', $limit, 'zram daily writeback_limit');
        write_attr_optional(cfg('ZRAM_SYSFS') . '/writeback_limit_enable', 1, 'zram writeback_limit_enable');
    }
    _write_state($state);
    return 1;
}

sub writeback_budget_remaining {
    return undef if !cfg('ZRAM_WRITEBACK_LIMIT_ENABLE');
    return read_uint_attr(cfg('ZRAM_SYSFS') . '/writeback_limit');
}

sub writeback_budget_pages_available {
    return 0 if !cfg('ZRAM_WRITEBACK_ENABLED');
    return 0 if !_health_available();
    my $state = _read_state();
    return 0 if !defined($state);
    return 0 if !defined(_identity_key()) || (($state->{identity_key} // '') ne _identity_key());
    my @limits;
    my $kernel = writeback_budget_remaining();
    push @limits, $kernel if defined($kernel);
    my $reserve = cfg('ZRAM_WRITEBACK_MIN_REMAINING_PAGES');
    push @limits, $kernel - $reserve if defined($kernel) && $kernel > $reserve;
    push @limits, 0 if defined($kernel) && $kernel <= $reserve;
    my $daily = _daily_limit_pages() - _counter($state, 'daily_pages');
    my $rolling = _rolling_limit_pages() - _counter($state, 'rolling_pages');
    push @limits, $daily, $rolling;
    my $lifetime = _lifetime_limit_pages();
    push @limits, $lifetime - _counter($state, 'lifetime_pages') if $lifetime > 0;
    my $minimum = $limits[0];
    for my $candidate (@limits) {
        $minimum = $candidate if $candidate < $minimum;
    }
    return $minimum > 0 ? $minimum : 0;
}

sub writeback_budget_allows {
    my $available = writeback_budget_pages_available();
    return defined($available) && $available > 0 ? 1 : 0;
}

1;
