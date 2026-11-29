package Zram::Capabilities;

use strict;
use warnings;

use Exporter qw(import);
use Zram::Config qw(cfg cfg_default);
use Zram::Sysfs qw(normalize_attr read_first_line);

our @EXPORT_OK = qw(capability_matrix attribute_capability algorithm_available);

sub _attribute_capability {
    my ($path, $source) = @_;
    my %cap = (
        present => -e $path ? 1 : 0,
        readable => -r $path ? 1 : 0,
        writable => -w $path ? 1 : 0,
        semantically_verified => 0,
        source => $source,
        reason => '',
        fallback => 'unavailable',
    );
    if (!$cap{present}) {
        $cap{reason} = 'attribute is absent';
        return \%cap;
    }
    if (!$cap{readable}) {
        $cap{reason} = 'attribute is not readable';
        return \%cap;
    }
    my $value = read_first_line($path);
    if (!defined $value) {
        $cap{reason} = 'attribute read failed';
        return \%cap;
    }
    $cap{semantically_verified} = 1;
    $cap{reason} = $cap{writable} ? 'readable and writable' : 'read-only';
    $cap{fallback} = $cap{writable} ? 'native' : 'observe-only';
    return \%cap;
}

sub attribute_capability {
    my ($name) = @_;
    my $sysfs = cfg('ZRAM_SYSFS');
    return _attribute_capability("$sysfs/$name", "sysfs:$name");
}

sub _algorithm_names {
    my ($value) = @_;
    return () if !defined $value || $value eq '';
    $value =~ s/[\[\]]//g;
    return grep { /\A[A-Za-z0-9_.:+-]+\z/ } split /\s+/, $value;
}

sub algorithm_available {
    my ($algorithm, $value) = @_;
    return 0 if !defined $algorithm || $algorithm eq '';
    return scalar grep { $_ eq $algorithm } _algorithm_names($value);
}

sub capability_matrix {
    my $sysfs = cfg('ZRAM_SYSFS');
    my @attributes = qw(
        comp_algorithm recomp_algorithm algorithm_params max_comp_streams
        backing_dev compressed_writeback writeback writeback_batch_size
        writeback_limit_enable writeback_limit recompress compact initstate
        disksize mem_limit
    );
    my %matrix = (
        abi_baseline => 'linux-7.3-zram',
        attributes => {},
        compressors => {},
        telemetry => {},
        features => {},
        ownership => {},
        backing => {
            integrity_required => cfg_default('ZRAM_INTEGRITY_REQUIRED', 0) ? 1 : 0,
            integrity_state => cfg_default('ZRAM_INTEGRITY_STATE', 'unavailable'),
            integrity_usable => cfg_default('ZRAM_INTEGRITY_STATE', 'unavailable') eq 'available' ? 1 : 0,
        },
        fallback => 'native',
    );
    for my $name (@attributes) {
        $matrix{attributes}{$name} = _attribute_capability("$sysfs/$name", "sysfs:$name");
    }
    my $primary = normalize_attr("$sysfs/comp_algorithm");
    my $secondary = normalize_attr("$sysfs/recomp_algorithm");
    $matrix{compressors}{primary_advertised} = $primary // 'unknown';
    $matrix{compressors}{secondary_advertised} = $secondary // 'unknown';
    $matrix{compressors}{primary} = [ _algorithm_names($primary) ];
    $matrix{compressors}{secondary} = [ _algorithm_names($secondary) ];
    my ($active_primary) = defined($primary)
        ? ($primary =~ /\[([A-Za-z0-9_.:+-]+)\]/
            ? $1
            : $primary =~ /\A([A-Za-z0-9_.:+-]+)\z/ ? $1 : ())
        : ();
    $matrix{compressors}{active_primary} = $active_primary // 'unknown';
    $matrix{compressors}{configured_primary} = cfg_default('ZRAM_COMPRESSION_ALGORITHM', 'unknown');
    $matrix{compressors}{configured_primary_available} = algorithm_available(
        $matrix{compressors}{configured_primary}, $primary,
    ) ? 1 : 0;
    $matrix{compressors}{configured_primary_active} = defined($active_primary)
        && $active_primary eq $matrix{compressors}{configured_primary} ? 1 : 0;
    for my $tier (1 .. 3) {
        my $algorithm = cfg_default("ZRAM_TIER${tier}_ALGORITHM", '');
        $matrix{compressors}{"configured_tier${tier}"} = {
            algorithm => $algorithm,
            enabled => cfg_default("ZRAM_TIER${tier}_ENABLE", 0) ? 1 : 0,
            advertised => algorithm_available($algorithm, $secondary) ? 1 : 0,
        };
    }

    for my $resource (qw(memory cpu io)) {
        my $path = cfg('ZRAM_PROCFS_ROOT') . "/pressure/$resource";
        my $enabled = ($resource eq 'cpu' ? cfg_default('ZRAM_CPU_PSI_ENABLE', 1)
            : $resource eq 'io' ? cfg_default('ZRAM_IO_PSI_ENABLE', 1) : 1) ? 1 : 0;
        $matrix{telemetry}{"psi_$resource"} = _attribute_capability($path, "procfs:pressure/$resource");
        $matrix{telemetry}{"psi_$resource"}{enabled} = $enabled;
        $matrix{telemetry}{"psi_${resource}_triggers"} = {
            present => -e $path ? 1 : 0,
            readable => -r $path ? 1 : 0,
            writable => -w $path ? 1 : 0,
            semantically_verified => 0,
            source => "procfs:pressure/$resource",
            reason => 'trigger registration is verified only by the persistent controller',
            fallback => 'safe-sampler',
            enabled => $enabled,
        };
    }
    my $mglru = cfg('ZRAM_SYSFS_ROOT') . '/kernel/mm/lru_gen';
    $mglru =~ s{/+}{/}g;
    $matrix{telemetry}{mglru_enabled} = _attribute_capability("$mglru/enabled", 'sysfs:mm/lru_gen/enabled');
    $matrix{telemetry}{mglru_min_ttl_ms} = _attribute_capability("$mglru/min_ttl_ms", 'sysfs:mm/lru_gen/min_ttl_ms');
    my $debugfs = cfg('ZRAM_DEBUGFS_ROOT');
    $matrix{telemetry}{block_state} = _attribute_capability(
        "$debugfs/zram/" . cfg('ZRAM_SWAP_DEVICE_NAME') . '/block_state',
        'debugfs:zram/block_state',
    );
    $matrix{telemetry}{zsmalloc_classes} = _attribute_capability(
        "$debugfs/zsmalloc/classes", 'debugfs:zsmalloc/classes',
    );
    my $procfs = cfg('ZRAM_PROCFS_ROOT');
    $matrix{telemetry}{vmstat} = _attribute_capability("$procfs/vmstat", 'procfs:vmstat');
    $matrix{telemetry}{cgroup_v2} = {
        present => -r "$procfs/cgroups" ? 1 : 0,
        readable => -r "$procfs/cgroups" ? 1 : 0,
        writable => 0,
        semantically_verified => -r "$procfs/cgroups" ? 1 : 0,
        source => 'procfs:cgroups',
        reason => -r "$procfs/cgroups" ? 'cgroup controller inventory readable' : 'cgroup inventory unavailable',
        fallback => -r "$procfs/cgroups" ? 'native' : 'disable-cgroup-policy',
    };
    my $raw = cfg_default('ZRAM_BACKING_RAW_DEVICE', '');
    my $raw_name = $raw;
    $raw_name =~ s{.*/}{};
    my $sysfs_root = cfg('ZRAM_SYSFS_ROOT');
    my $queue_root = $raw_name ne '' ? "$sysfs_root/class/block/$raw_name/queue" : '';
    $matrix{backing}{queue} = {
        logical_block_size => $queue_root ne '' ? read_first_line("$queue_root/logical_block_size") : undef,
        rotational => $queue_root ne '' ? read_first_line("$queue_root/rotational") : undef,
        removable => $raw_name ne '' ? read_first_line("$sysfs_root/class/block/$raw_name/removable") : undef,
    };
    $matrix{backing}{identity} = {
        present => $raw ne '' && -b $raw ? 1 : 0,
        readable => $raw ne '' && -b $raw ? 1 : 0,
        writable => 0,
        semantically_verified => 0,
        source => 'blockdev:backing-identity',
        reason => 'stable identity is verified by setup before lifecycle use',
        fallback => 'fail-closed',
    };
    $matrix{backing}{mount_exclusion} = _attribute_capability("$procfs/mounts", 'procfs:mounts');
    $matrix{backing}{swap_exclusion} = _attribute_capability("$procfs/swaps", 'procfs:swaps');
    $matrix{backing}{health} = {
        present => 0,
        readable => 0,
        writable => 0,
        semantically_verified => 0,
        source => 'sysfs:block-health',
        reason => 'health is media-specific and requires an eligible sysfs health source',
        fallback => cfg_default('ZRAM_HEALTH_GATE', 'required') eq 'required' ? 'disable-writeback' : 'advisory',
    };
    $matrix{ownership}{identity_file} = {
        present => -f cfg('ZRAM_IDENTITY_FILE') && !-l cfg('ZRAM_IDENTITY_FILE') ? 1 : 0,
        readable => -r cfg('ZRAM_IDENTITY_FILE') && !-l cfg('ZRAM_IDENTITY_FILE') ? 1 : 0,
        writable => 0,
        semantically_verified => 0,
        source => 'state:backing.identity',
        reason => 'exact record validation is performed by setup preflight',
        fallback => 'fail-closed',
    };
    $matrix{ownership}{controller_singleton} = {
        present => -e cfg('ZRAM_LOCK_FILE') ? 1 : 0,
        readable => -r cfg('ZRAM_LOCK_FILE') ? 1 : 0,
        writable => 0,
        semantically_verified => 0,
        source => 'state:zram-writeback.lock',
        reason => 'live ownership is proven by flock during controller startup',
        fallback => 'refuse-duplicate-writer',
    };

    $matrix{features}{recompression} = $matrix{attributes}{recomp_algorithm}{semantically_verified} ? 'native' : 'primary-only';
    $matrix{features}{targeted_writeback} =
        ($matrix{telemetry}{block_state}{semantically_verified}
         && $matrix{attributes}{writeback}{semantically_verified}) ? 1 : 0;
    $matrix{features}{writeback} = $matrix{attributes}{writeback}{semantically_verified} ? 'native' : 'zram-only';
    $matrix{features}{compaction} = $matrix{telemetry}{zsmalloc_classes}{semantically_verified} ? 'gated' : 'disabled';
    my $all_psi = 1;
    for my $resource (qw(memory cpu io)) {
        $all_psi = 0 if $matrix{telemetry}{"psi_$resource"}{enabled}
            && !$matrix{telemetry}{"psi_$resource"}{semantically_verified};
    }
    $matrix{features}{pressure_sampling} = $all_psi ? 'native' : 'safe-sampler';

    if (!$matrix{attributes}{comp_algorithm}{semantically_verified}
        || !$matrix{compressors}{configured_primary_available}
        || !$matrix{compressors}{configured_primary_active}) {
        $matrix{fallback} = 'degraded';
    } elsif (!$matrix{attributes}{recomp_algorithm}{semantically_verified}) {
        $matrix{fallback} = 'primary-only';
    }
    return \%matrix;
}

1;
