package Zram::Setup::BackingDevice;

use strict;
use warnings;

use Moo;
use MooX::StrictConstructor;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Basename qw(basename);
use File::stat qw(stat);
use Zram::AtomicFile qw(write_atomic_text);
use Zram::Config qw(cfg cfg_default config);
use Zram::Error qw(fatal);
use Zram::Path qw(same_path);
use Zram::Setup::Mapper;
use Zram::Swap qw(swap_active);
use Zram::Sysfs qw(read_first_line);
use lib '__INSTALLER_PATH_DIR_PERL5_SITE_PERL__/runtime';
use Managed::Process qw(capture_command status_from_wait);

has mapper => (is => 'ro', default => sub { Zram::Setup::Mapper->new() });

use constant IDENTITY_SCHEMA_VERSION => 1;

sub _partuuid {
    my ($self) = @_;
    my $raw = cfg('ZRAM_BACKING_RAW_DEVICE');
    my $partuuid = basename($raw);
    $raw =~ m{/dev/disk/by-partuuid/\Q$partuuid\E\z}
        && $partuuid =~ /\A[A-Fa-f0-9-]{8,64}\z/
        or fatal('zram raw backing device must use a validated PARTUUID path');
    return lc($partuuid);
}

sub _policy_hash {
    my $cfg = config();
    my @pairs = map { $_ . '=' . (defined($cfg->{$_}) ? $cfg->{$_} : '') } sort keys %{$cfg};
    return sha256_hex(join("\n", @pairs));
}

sub _sysfs_value {
    my ($self, $name, $field) = @_;
    my $canonical = abs_path($name);
    return undef if !defined $canonical;
    my $base = basename($canonical);
    return read_first_line(cfg('ZRAM_SYSFS_ROOT') . "/class/block/$base/$field");
}

sub _size_bytes {
    my ($self, $device) = @_;
    my $canonical = abs_path($device);
    return undef if !defined $canonical;
    my $base = basename($canonical);
    my $sectors = read_first_line(cfg('ZRAM_SYSFS_ROOT') . "/class/block/$base/size");
    return undef if !defined($sectors) || $sectors !~ /\A[0-9]+\z/;
    return 0 + $sectors * 512;
}

sub _major_minor {
    my ($device_number) = @_;
    # Linux dev_t uses 12 major bits and 20 minor bits. The legacy eight-bit
    # shift silently aliases devices once either extended field is used.
    return (
        (($device_number >> 8) & 0xfff) | (($device_number >> 32) & 0xfffff000),
        ($device_number & 0xff) | (($device_number >> 12) & 0xffffff00),
    );
}

sub _block_read_only {
    my ($self, $device) = @_;
    my $canonical = abs_path($device);
    defined $canonical && $canonical =~ m{\A/dev/[A-Za-z0-9_.:+-]+\z}
        or fatal("unable to resolve zram backing device: $device");
    my $name = basename($canonical);
    $name =~ /\A[A-Za-z0-9_.:+-]+\z/ or fatal("unsafe canonical zram backing device name: $canonical");
    my $value = read_first_line(cfg('ZRAM_SYSFS_ROOT') . "/class/block/$name/ro");
    return undef if !defined $value || $value !~ /\A[01]\z/;
    return int $value;
}

sub _mounted {
    my ($self, $device) = @_;
    open my $fh, '<', cfg('ZRAM_PROCFS_ROOT') . '/mounts' or fatal('failed to read mount state');
    while (my $line = <$fh>) {
        my ($source) = split /\s+/, $line, 2;
        if (defined $source && same_path($source, $device)) {
            close $fh;
            return 1;
        }
    }
    close $fh;
    return 0;
}

sub _identity {
    my ($self) = @_;
    my $raw = cfg('ZRAM_BACKING_RAW_DEVICE');
    my $mapper = cfg('ZRAM_BACKING_DEVICE');
    my $raw_canonical = abs_path($raw);
    my $mapper_canonical = abs_path($mapper);
    defined $raw_canonical
        or fatal('zram raw backing identity cannot be resolved');
    my $raw_stat = stat($raw_canonical) or fatal('zram raw backing stat failed');
    my $mapper_stat = defined($mapper_canonical) ? stat($mapper_canonical) : undef;
    my ($raw_major, $raw_minor) = _major_minor($raw_stat->rdev);
    my ($mapper_major, $mapper_minor) = $mapper_stat
        ? _major_minor($mapper_stat->rdev) : ('', '');
    my $mapper_source = $mapper_stat ? $self->mapper()->_mapped_source() : undef;
    my $logical_block_size = $self->_sysfs_value($raw, 'queue/logical_block_size') // '';
    my $rotational = $self->_sysfs_value($raw, 'queue/rotational') // '';
    my $removable = $self->_sysfs_value($raw, 'removable') // '';
    return {
        identity_schema_version => IDENTITY_SCHEMA_VERSION,
        raw_partuuid => $self->_partuuid(),
        raw_path => $raw,
        raw_canonical => $raw_canonical,
        raw_major => $raw_major,
        raw_minor => $raw_minor,
        mapper_name => cfg('ZRAM_BACKING_MAPPER_NAME'),
        mapper_path => $mapper,
        mapper_canonical => $mapper_canonical // '',
        mapper_major => $mapper_major,
        mapper_minor => $mapper_minor,
        mapper_source => $mapper_source // '',
        dedicated_evidence => $ENV{ZRAM_DEDICATED_EVIDENCE} // 'installer-partman',
        ownership_generation => $ENV{ZRAM_OWNERSHIP_GENERATION} // '1',
        policy_hash => _policy_hash(),
        device_size_bytes => $self->_size_bytes($raw) // 0,
        logical_block_size => $logical_block_size,
        rotational => $rotational,
        removable => $removable,
        media_class => cfg_default('ZRAM_MEDIA_CLASS', 'unknown'),
        integrity_state => cfg_default('ZRAM_INTEGRITY_STATE', 'unavailable'),
    };
}

sub _identity_text {
    my ($identity) = @_;
    return join("\n", map { $_ . '=' . ($identity->{$_} // '') } sort keys %{$identity}) . "\n";
}

sub _read_identity {
    my ($self, $identity) = @_;
    my $path = cfg('ZRAM_IDENTITY_FILE');
    return undef if !-f $path || -l $path;
    my @st = lstat($path);
    return undef if !@st || $st[4] != 0 || ($st[2] & 0777) != 0600;
    open my $fh, '<', $path or return undef;
    my %saved;
    while (my $line = <$fh>) {
        return undef if length($line) > 1024;
        chomp $line;
        my ($key, $value) = split /=/, $line, 2;
        return undef if !defined($key) || !defined($value) || $key !~ /\A[A-Za-z0-9_]+\z/;
        return undef if exists $saved{$key};
        $saved{$key} = $value;
    }
    close $fh;
    return undef if scalar(keys %saved) > 64;
    return \%saved;
}

sub _identity_matches {
    my ($self, $identity, %opts) = @_;
    my $saved = $self->_read_identity();
    return 0 if !defined $saved;
    my %ignored = map { $_ => 1 } qw(raw_major raw_minor mapper_major mapper_minor mapper_canonical);
    if ($opts{raw_only}) {
        $ignored{mapper_source} = 1;
        $ignored{mapper_path} = 1;
    }
    for my $key (keys %{$identity}) {
        next if $ignored{$key};
        return 0 if !defined($saved->{$key}) || $saved->{$key} ne ($identity->{$key} // '');
    }
    for my $key (keys %{$saved}) {
        next if $ignored{$key};
        return 0 if !exists $identity->{$key};
    }
    return 1;
}

sub _persist_identity {
    my ($self, $identity) = @_;
    write_atomic_text(cfg('ZRAM_IDENTITY_FILE'), _identity_text($identity), mode => 0600);
}

sub _validate_common {
    my ($self, $require_mapper) = @_;
    $require_mapper = 0 if !defined $require_mapper;
    my $device = cfg('ZRAM_BACKING_DEVICE');
    my $raw = cfg('ZRAM_BACKING_RAW_DEVICE');
    !same_path($raw, cfg('ZRAM_SWAP_DEVICE'))
        or fatal('zram raw backing device must differ from the zram swap device');
    !same_path($raw, $device)
        or fatal('zram raw backing device must differ from the mapper device');
    -b $raw or fatal("missing zram raw backing device $raw");
    my $raw_read_only = $self->_block_read_only($raw);
    defined($raw_read_only) && !$raw_read_only or fatal("zram raw backing device is read-only or unverifiable: $raw");
    -b $device or fatal("missing zram backing device $device") if $require_mapper;
    if ($require_mapper) {
        !same_path($device, cfg('ZRAM_SWAP_DEVICE')) or fatal('zram swap device and backing device must differ');
    }
    if ($require_mapper) {
        my $read_only = $self->_block_read_only($device);
        defined $read_only && !$read_only or fatal("zram backing device is read-only or unverifiable: $device");
        !$self->_mounted($device) or fatal("zram backing device must not be mounted: $device");
        !swap_active($device) or fatal("zram backing device must not be active swap: $device");
    }
    !$self->_mounted($raw) or fatal("zram raw backing device must not be mounted: $raw");
    !swap_active($raw) or fatal("zram raw backing device must not be active swap: $raw");
    return $self->_identity();
}

sub prepare {
    my ($self) = @_;
    my $raw_identity = $self->_validate_common(0);
    $self->_identity_matches($raw_identity, raw_only => 1)
        or fatal('zram backing owner marker is missing or does not match the stable raw identity');
    $self->mapper()->ensure_open();
    my $identity = $self->_validate_common(1);
    $self->_identity_matches($identity)
        or fatal('zram backing owner marker is missing or does not match the configured raw/mapper identity');
    cfg('ZRAM_INTEGRITY_REQUIRED')
        && cfg_default('ZRAM_INTEGRITY_STATE', 'unavailable') ne 'available'
        and fatal('zram backing integrity is required but unavailable');
    return 1;
}

sub validate_runtime {
    my ($self) = @_;
    my $raw_identity = $self->_validate_common(0);
    $self->_identity_matches($raw_identity, raw_only => 1)
        or fatal('unsafe: zram backing owner marker is missing or does not match the stable raw identity');
    -b cfg('ZRAM_BACKING_DEVICE')
        or fatal('unsafe: zram backing mapper is unavailable');
    my $source = $self->mapper()->_mapped_source();
    defined($source) && same_path($source, cfg('ZRAM_BACKING_RAW_DEVICE'))
        or fatal('unsafe: zram backing mapper source does not match the raw identity');
    my $identity = $self->_validate_common(1);
    $self->_identity_matches($identity)
        or fatal('unsafe: zram backing owner marker does not match the mapper identity');
    return 1;
}

sub provision {
    my ($self, @args) = @_;
    @args == 1 && $args[0] eq '--confirm=I_UNDERSTAND_ZRAM_DESTRUCTIVE_INIT'
        or fatal('destructive zram provisioning requires an explicit confirmation token');
    $ENV{ZRAM_INSTALL_PROVISIONING} eq '1'
        && defined($ENV{ZRAM_DEDICATED_EVIDENCE}) && $ENV{ZRAM_DEDICATED_EVIDENCE} ne ''
        or fatal('zram provisioning is restricted to the validated installer transaction');
    my $identity = $self->_validate_common(0);
    return 1 if $self->_identity_matches($identity, raw_only => 1);
    my $raw = cfg('ZRAM_BACKING_RAW_DEVICE');
    my $probe = capture_command(
        argv => [cfg_default('ZRAM_USR_SBIN', '__INSTALLER_PATH_DIR_USR__/sbin') . '/blkid', '-p', '-o', 'value', '-s', 'TYPE', $raw],
        timeout => cfg_default('ZRAM_COMMAND_TIMEOUT_SEC', 30),
        limit => 4096,
    );
    my $probe_status = status_from_wait($probe->{status});
    $probe_status == 0 || $probe_status == 2
        or fatal("unable to inspect zram backing signatures: $raw");
    (($probe->{stdout} // '') !~ /\S/)
        or fatal("zram backing partition has an existing filesystem or signature: $raw");
    my $result = capture_command(
        argv => [cfg_default('ZRAM_USR_SBIN', '__INSTALLER_PATH_DIR_USR__/sbin') . '/wipefs', '-a', '-f', $raw],
        timeout => cfg_default('ZRAM_COMMAND_TIMEOUT_SEC', 30),
        limit => 65_536,
    );
    my $status = status_from_wait($result->{status});
    $status == 0 or fatal("explicit zram install-time wipefs failed for $raw");
    $self->mapper()->ensure_open();
    $identity = $self->_validate_common(1);
    $self->_persist_identity($identity);
    return 1;
}

sub wait_until_ready {
    my ($self) = @_;
    my $identity = $self->_validate_common(1);
    $self->_identity_matches($identity) or fatal('zram backing identity changed while waiting for mapper');
    return 1;
}

sub close { my ($self) = @_; return $self->mapper()->close(); }

1;
