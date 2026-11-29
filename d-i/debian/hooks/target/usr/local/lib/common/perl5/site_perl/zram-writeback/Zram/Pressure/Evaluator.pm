package Zram::Pressure::Evaluator;

use strict;
use warnings;

use Moo;
use MooX::StrictConstructor;
use MooX::Types::MooseLike::Numeric qw(PositiveInt);

use Zram::Error qw(fatal);
use Zram::Types qw(ensure_percent ensure_uint);

has max_reason_bytes => (
    is      => 'ro',
    isa     => PositiveInt,
    default => sub { 512 },
);

sub _reason { my ($self, $value) = @_; return substr($value, 0, $self->max_reason_bytes()); }
sub _optional_uint { my ($label, $value) = @_; return undef if !defined $value; return ensure_uint($label, $value); }

sub evaluate {
    my ($self, $snapshot, $thresholds) = @_;
    ref $snapshot eq 'HASH' && ref $thresholds eq 'HASH'
        or fatal('zram pressure evaluator requires hash references');
    my $available = _optional_uint('zram pressure snapshot mem_available_bytes', $snapshot->{mem_available_bytes});
    my $total = _optional_uint('zram pressure snapshot mem_total_bytes', $snapshot->{mem_total_bytes});
    my $some = _optional_uint('zram pressure snapshot psi_some_avg10_millionths', $snapshot->{psi_some_avg10_millionths});
    my $full = _optional_uint('zram pressure snapshot psi_full_avg10_millionths', $snapshot->{psi_full_avg10_millionths});
    my $cpu = _optional_uint('zram CPU PSI some', $snapshot->{cpu_some_avg10_millionths});
    my $cpu_full = _optional_uint('zram CPU PSI full', $snapshot->{cpu_full_avg10_millionths});
    my $io = _optional_uint('zram I/O PSI some', $snapshot->{io_some_avg10_millionths});
    my $io_full = _optional_uint('zram I/O PSI full', $snapshot->{io_full_avg10_millionths});
    my $pressure_mem = ensure_percent('zram pressure pressure_mem_available_pct', $thresholds->{pressure_mem_available_pct});
    my $emergency_mem = ensure_percent('zram pressure emergency_mem_available_pct', $thresholds->{emergency_mem_available_pct});
    my $pressure_some = ensure_uint('zram pressure pressure_some', $thresholds->{pressure_some});
    my $pressure_full = ensure_uint('zram pressure pressure_full', $thresholds->{pressure_full});
    my $emergency_some = ensure_uint('zram pressure emergency_some', $thresholds->{emergency_some});
    my $emergency_full = ensure_uint('zram pressure emergency_full', $thresholds->{emergency_full});
    my $minimum_free = ensure_uint('zram pressure minimum_free', $thresholds->{minimum_free});
    my $cpu_threshold = ensure_uint('zram CPU PSI threshold', $thresholds->{cpu_some});
    my $cpu_full_threshold = ensure_uint('zram CPU PSI full threshold', $thresholds->{cpu_full});
    my $io_threshold = ensure_uint('zram I/O PSI threshold', $thresholds->{io_some});
    my $io_full_threshold = ensure_uint('zram I/O PSI full threshold', $thresholds->{io_full});
    my $available_pct = defined($total) && $total > 0 && defined($available)
        ? int(($available * 100 + $total - 1) / $total) : undef;
    my @emergency;
    my @pressure;
    return ('degraded', [$self->_reason('required memory or PSI telemetry is unavailable')], {
        telemetry_state => 'degraded',
        mem_available_bytes => $available,
        mem_total_bytes => $total,
        mem_available_percent => $available_pct,
        psi_some_avg10_millionths => $some,
        psi_full_avg10_millionths => $full,
        cpu_some_avg10_millionths => $cpu,
        cpu_full_avg10_millionths => $cpu_full,
        io_some_avg10_millionths => $io,
        io_full_avg10_millionths => $io_full,
    }) if !defined($available_pct) || !defined($some) || !defined($full)
        || ($thresholds->{cpu_required} && (!defined($cpu) || !defined($cpu_full)))
        || ($thresholds->{io_required} && (!defined($io) || !defined($io_full)));

    push @emergency, $self->_reason("MemAvailablePct=$available_pct<=$emergency_mem")
        if $available_pct <= $emergency_mem;
    push @emergency, $self->_reason('PSI some avg10 reached emergency threshold') if $some >= $emergency_some;
    push @emergency, $self->_reason('PSI full avg10 reached emergency threshold') if $full >= $emergency_full;
    push @pressure, $self->_reason("MemAvailablePct=$available_pct<=$pressure_mem") if $available_pct <= $pressure_mem;
    push @pressure, $self->_reason('PSI some avg10 reached pressure threshold') if $some >= $pressure_some;
    push @pressure, $self->_reason('PSI full avg10 reached pressure threshold') if $full >= $pressure_full;
    push @pressure, $self->_reason('MemAvailable bytes below configured floor')
        if $minimum_free > 0 && $available <= $minimum_free;
    # A disabled resource is outside the admission contract. Keep any
    # sampled value in the facts for diagnostics, but never let its configured
    # threshold change the policy state.
    push @pressure, $self->_reason('CPU PSI limits compression admission')
        if $thresholds->{cpu_required} && defined($cpu) && $cpu >= $cpu_threshold;
    push @pressure, $self->_reason('CPU full PSI limits compression admission')
        if $thresholds->{cpu_required} && defined($cpu_full) && $cpu_full >= $cpu_full_threshold;
    push @pressure, $self->_reason('I/O PSI limits writeback admission')
        if $thresholds->{io_required} && defined($io) && $io >= $io_threshold;
    push @pressure, $self->_reason('I/O full PSI limits writeback admission')
        if $thresholds->{io_required} && defined($io_full) && $io_full >= $io_full_threshold;
    my $facts = {
        telemetry_state => 'ok', mem_available_bytes => $available, mem_total_bytes => $total,
        mem_available_percent => $available_pct, psi_some_avg10_millionths => $some,
        psi_full_avg10_millionths => $full, cpu_some_avg10_millionths => $cpu,
        cpu_full_avg10_millionths => $cpu_full,
        io_some_avg10_millionths => $io,
        io_full_avg10_millionths => $io_full,
    };
    return ('emergency', \@emergency, $facts) if @emergency;
    return ('pressure', \@pressure, $facts) if @pressure;
    return ('normal', [$self->_reason('below pressure thresholds')], $facts);
}

1;
