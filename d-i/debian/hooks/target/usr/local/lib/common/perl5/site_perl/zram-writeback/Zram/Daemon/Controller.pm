package Zram::Daemon::Controller;

use strict;
use warnings;

use Moo;
use MooX::StrictConstructor;
use MooX::Types::MooseLike::Numeric qw(PositiveOrZeroInt);
use Zram::Error qw(fatal);

sub _number { my ($value) = @_; return !ref($value) && defined($value) && $value =~ /\A(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)\z/; }
sub _state { my ($value) = @_; return defined($value) && $value =~ /\A(?:normal|pressure|emergency|elevated|critical|recovery|degraded)\z/; }
sub _canonical {
    my ($value) = @_;
    return 'elevated' if $value eq 'pressure';
    return 'critical' if $value eq 'emergency';
    return $value;
}
sub _legacy { my ($value) = @_; return 'pressure' if $value eq 'elevated'; return 'emergency' if $value eq 'critical'; return $value; }
sub _elapsed { my ($now, $then) = @_; my $elapsed = $now - $then; return $elapsed > 0 ? $elapsed : 0; }

has pressure_cooldown_seconds => (is => 'ro', isa => PositiveOrZeroInt, required => 1);
has emergency_cooldown_seconds => (is => 'ro', isa => PositiveOrZeroInt, required => 1);
has recovery_hysteresis_seconds => (is => 'ro', isa => PositiveOrZeroInt, required => 1);
has entry_dwell_seconds => (is => 'ro', isa => PositiveOrZeroInt, default => sub { 3 });
has minimum_dwell_seconds => (is => 'ro', isa => PositiveOrZeroInt, default => sub { 5 });
has jitter_percent => (is => 'ro', isa => PositiveOrZeroInt, default => sub { 10 });
has last_state => (is => 'rw', isa => sub { _state($_[0]) ? 1 : fatal('invalid controller state') }, default => sub { 'normal' });
has last_tuning_state => (is => 'rw', isa => sub { _state($_[0]) ? 1 : fatal('invalid controller tuning state') }, default => sub { 'normal' });
has last_pass_at => (is => 'rw', isa => sub { !defined($_[0]) || _number($_[0]) }, default => sub { undef });
has last_emergency_pass_at => (is => 'rw', isa => sub { !defined($_[0]) || _number($_[0]) }, default => sub { undef });
has normal_since => (is => 'rw', isa => sub { !defined($_[0]) || _number($_[0]) }, default => sub { undef });
has candidate_since => (is => 'rw', isa => sub { !defined($_[0]) || _number($_[0]) }, default => sub { undef });
has last_idle_mark_generation => (is => 'rw', isa => sub { !defined($_[0]) || _number($_[0]) }, default => sub { 0 });
has capability_generation => (is => 'rw', isa => sub { !defined($_[0]) || _number($_[0]) }, default => sub { 0 });
has last_operation => (is => 'rw', isa => sub { !defined($_[0]) || length($_[0]) <= 128 }, default => sub { '' });
has last_fault => (is => 'rw', isa => sub { !defined($_[0]) || length($_[0]) <= 512 }, default => sub { '' });
has recovery_backoff_seconds => (is => 'rw', isa => PositiveOrZeroInt, default => sub { 0 });

sub restore {
    my ($self, $state) = @_;
    return 0 if ref($state) ne 'HASH';
    for my $key (qw(last_state last_tuning_state)) {
        $self->$key($state->{$key}) if defined($state->{$key}) && _state($state->{$key});
    }
    for my $key (qw(last_pass_at last_emergency_pass_at normal_since candidate_since last_idle_mark_generation capability_generation)) {
        $self->$key(0 + $state->{$key}) if defined($state->{$key}) && _number($state->{$key});
    }
    for my $key (qw(last_operation last_fault)) {
        $self->$key($state->{$key}) if defined($state->{$key}) && !ref($state->{$key}) && length($state->{$key}) <= ($key eq 'last_fault' ? 512 : 128);
    }
    $self->recovery_backoff_seconds(0 + $state->{recovery_backoff_seconds})
        if defined($state->{recovery_backoff_seconds}) && $state->{recovery_backoff_seconds} =~ /\A[0-9]+\z/;
    return 1;
}

sub _rank { my ($self, $state) = @_; return 2 if $state eq 'critical'; return 1 if $state eq 'elevated'; return 0; }
sub _cooldown {
    my ($self, $state, $now) = @_;
    my $base = $state eq 'critical' ? $self->emergency_cooldown_seconds() : $self->pressure_cooldown_seconds();
    my $jitter = $self->jitter_percent();
    return $base if !$jitter || !$base;
    # A monotonic-time phase avoids a shared random generator while spreading
    # multiple hosts that otherwise have identical cooldown boundaries.
    my $phase = int($now * 1000) % 2001;
    my $offset = (($phase - 1000) * $jitter) / 1000;
    my $adjusted = int($base + ($base * $offset / 100));
    return $adjusted > 0 ? $adjusted : 1;
}

sub observe {
    my ($self, $now, $observed) = @_;
    _number($now) && _state($observed) or fatal('invalid zram controller observation');
    my $state = _canonical($observed);
    my %decision = (state => $state, legacy_state => _legacy($state), tune => undef, run => 0, recovered => 0, degraded => 0);
    if ($state eq 'degraded') {
        $self->last_state('degraded');
        $self->normal_since(undef);
        $self->candidate_since(undef);
        $decision{degraded} = 1;
        $decision{tune} = 'normal' if $self->last_tuning_state() ne 'normal';
        return \%decision;
    }
    if ($state eq 'normal') {
        $self->candidate_since(undef);
        $self->normal_since($now) if !defined $self->normal_since();
        if ($self->last_state() ne 'normal' && _elapsed($now, $self->normal_since()) >= $self->recovery_hysteresis_seconds()) {
            $self->last_state('recovery');
            $decision{recovered} = 1;
        }
        if (($self->last_state() eq 'recovery' || $self->last_state() eq 'normal')
            && _elapsed($now, $self->normal_since()) >= $self->minimum_dwell_seconds()) {
            $self->last_state('normal');
        }
        $decision{tune} = 'normal' if $self->last_tuning_state() ne 'normal';
        return \%decision;
    }
    $self->normal_since(undef);
    $self->candidate_since($now) if !defined $self->candidate_since();
    $decision{tune} = _legacy($state) if $self->last_tuning_state() ne _legacy($state);
    return \%decision if _elapsed($now, $self->candidate_since()) < $self->entry_dwell_seconds();
    my $last = $self->last_pass_at();
    $decision{run} = 1 if !defined($last)
        || $self->_rank($state) > $self->_rank(_canonical($self->last_state()))
        || _elapsed($now, $last) >= $self->_cooldown($state, $now);
    my $emergency_last = $self->last_emergency_pass_at();
    $decision{run} = 0 if $state eq 'critical' && defined($emergency_last)
        && _elapsed($now, $emergency_last) < $self->emergency_cooldown_seconds();
    return \%decision;
}

sub tuning_applied {
    my ($self, $state) = @_;
    _state($state) or fatal('invalid zram daemon tuning state');
    $self->last_tuning_state($state);
}

sub pass_completed {
    my ($self, $state, $now) = @_;
    _state($state) && _number($now) or fatal('invalid zram daemon completion');
    $state = _canonical($state);
    $self->last_state($state);
    $self->last_pass_at($now);
    $self->last_emergency_pass_at($now) if $state eq 'critical';
}

1;
