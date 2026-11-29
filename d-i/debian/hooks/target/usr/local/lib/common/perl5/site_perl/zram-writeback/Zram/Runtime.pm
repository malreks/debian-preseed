package Zram::Runtime;

use strict;
use warnings;

use Moo;
use MooX::HandlesVia;
use MooX::StrictConstructor;
use MooX::TypeTiny;
use Types::Standard qw(ArrayRef Str);

use Zram::Command qw(dispatch requires_lock requires_sysfs);
use Zram::Config;
use Zram::Config qw(validate_config);
use Zram::Capabilities qw(capability_matrix);
use Zram::Device qw(device_status);
use Zram::Lock qw(lock_available);
use Zram::Setup::BackingDevice;
use Zram::Sysfs qw(normalize_attr read_uint_attr);
use Zram::Lock qw(acquire_lock);
use Zram::Control qw(request_control);

sub _assert_non_empty_string {
    my ($value) = @_;
    defined($value) && !ref($value) && length($value) > 0
        or die "action must be a non-empty string\n";
    return;
}

has config_path => (
    is      => 'ro',
    isa     => Str,
    required => 1,
);

has action => (
    is      => 'ro',
    isa     => \&_assert_non_empty_string,
    required => 1,
);

has arguments => (
    is          => 'ro',
    isa         => ArrayRef,
    default     => sub { [] },
    handles_via => 'Array',
    handles     => {
        command_arguments => 'elements',
    },
);

sub validate_runtime {
    validate_config(require_sysfs => 1);
    my $sysfs = Zram::Config::cfg('ZRAM_SYSFS');
    my $initstate = normalize_attr("$sysfs/initstate");
    defined($initstate) && $initstate ne '' && $initstate ne '0'
        or die "unsafe: zram device is not initialized\n";
    read_uint_attr("$sysfs/disksize") > 0
        or die "unsafe: zram disksize is not initialized\n";
    my $status = device_status();
    $status->{device}{active_swap}
        or die "unsafe: zram swap is not active\n";
    lock_available()
        or die "unsafe: zram controller singleton is already owned\n";
    if (Zram::Config::cfg('ZRAM_WRITEBACK_ENABLED')) {
        my $identity = Zram::Setup::BackingDevice->new();
        $identity->validate_runtime();
    }
    my $capabilities = capability_matrix();
    $capabilities->{attributes}{comp_algorithm}{semantically_verified}
        or die "unavailable: zram compressor capability is not verified\n";
    $capabilities->{compressors}{configured_primary_active}
        or die "unsafe: active zram compressor differs from policy\n";
    return 0;
}

sub run {
    my ($self) = @_;
    Zram::Config->new(path => $self->config_path())->load();
    my $action = $self->action();
    if ($action =~ /\A(?:run|idle|idle-writeback|cold-tier|writeback|writeback-spec|apply)\z/) {
        my $request = $action;
        $request = 'maintenance'
            if $action =~ /\A(?:run|idle|idle-writeback|cold-tier)\z/;
        $request = 'writeback-spec' if $action eq 'writeback';
        my @args = $self->command_arguments();
        $request .= ' ' . join(' ', @args) if @args;
        request_control($request);
        return 0;
    }
    if ($action eq 'validate-runtime') {
        return validate_runtime();
    }
    validate_config(require_sysfs => requires_sysfs($action));
    my $lock = requires_lock($action) ? acquire_lock() : undef;
    return dispatch($action, $self->command_arguments());
}

1;
