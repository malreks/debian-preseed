package Zram::Policy;

use strict;
use warnings;

use Exporter qw(import);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Zram::AtomicFile qw(write_atomic_text);
use Zram::Budget qw(refresh_daily_writeback_budget writeback_budget_allows writeback_budget_pages_available);
use Zram::Config qw(cfg cfg_default);
use Zram::Error qw(fatal);
use Zram::Logger qw(log_msg);
use Zram::IOPressure qw(io_pressure_snapshot io_pressure_log_fields);
use Zram::Metrics qw(
  block_state_authoritative capture_zram_state has_candidate_at_least previous_working_set_counters
);
use Zram::Capabilities qw(capability_matrix);
use Zram::Pressure qw(determine_pressure_state);
use Zram::Sysfs qw(
  compact_device recompress_spec write_attr_optional writeback_spec zram_fill_pct
  operation_accepted
);
use Zram::Tuning qw(
  apply_writeback_batch_size writeback_pass_pages_for_state
);
use Zram::Types qw(count_page_index_spec_pages);
use Zram::Sysfs qw(read_first_line);

our @EXPORT_OK = qw(
  mark_idle_for_state policy_plan run_maintenance writeback_budget_allows
);

my %STATE_IDLE_KEY = (
    normal    => 'ZRAM_IDLE_AGE_SEC',
    pressure  => 'ZRAM_PRESSURE_IDLE_AGE_SEC',
    emergency => 'ZRAM_EMERGENCY_IDLE_AGE_SEC',
);

my %TIER_RECOMPRESS_CAP_KEY = (
    idle      => 'ZRAM_COLD_TIER_RECOMPRESS_IDLE_MAX_PAGES',
    huge_idle => 'ZRAM_COLD_TIER_RECOMPRESS_HUGE_IDLE_MAX_PAGES',
    huge      => 'ZRAM_COLD_TIER_RECOMPRESS_HUGE_MAX_PAGES',
);

my %TIER_MIN_KEY = (
    idle      => 'ZRAM_COLD_TIER_MIN_IDLE_PAGES',
    huge_idle => 'ZRAM_COLD_TIER_MIN_HUGE_IDLE_PAGES',
);

my %TIER_CANDIDATE_KEYS = (
    idle      => [qw(idle_pages cold_pages targeted_idle_pages)],
    huge_idle => [qw(huge_idle_pages huge_idle_cold_pages targeted_huge_idle_pages)],
);

sub _enabled {
    my ($key) = @_;
    return cfg($key) ? 1 : 0;
}

sub _page_index_spec_pages {
    my ($label, $spec) = @_;
    return count_page_index_spec_pages(
        $label,
        $spec,
        cfg('ZRAM_WRITEBACK_SPEC_MAX_BYTES'),
    );
}

sub _state_idle_age {
    my ($state) = @_;
    my $key = $STATE_IDLE_KEY{$state} || 'ZRAM_IDLE_AGE_SEC';
    return cfg($key);
}

sub mark_idle_for_state {
    my ($state) = @_;
    my $sysfs = cfg('ZRAM_SYSFS');
    my $path = "$sysfs/idle";
    return 0 if !-e $path || !-w $path;
    my $age = _state_idle_age($state);
    return write_attr_optional($path, 'all', "zram idle mark for $state") if $age == 0;
    return write_attr_optional($path, $age, "zram idle age for $state");
}

sub _tier {
    my ($number) = @_;
    my $prefix = "ZRAM_TIER$number";
    return {
        number => $number,
        enabled => cfg("${prefix}_ENABLE") ? 1 : 0,
        type => cfg("${prefix}_TYPE"),
        algorithm => cfg("${prefix}_ALGORITHM"),
        priority => cfg("${prefix}_PRIORITY"),
        level => cfg("${prefix}_LEVEL"),
        threshold_bytes => cfg("${prefix}_THRESHOLD_BYTES"),
        max_pages => {
            normal => cfg("${prefix}_MAX_PAGES_NORMAL"),
            pressure => cfg("${prefix}_MAX_PAGES_PRESSURE"),
            emergency => cfg("${prefix}_MAX_PAGES_EMERGENCY"),
        },
    };
}

sub _tiers {
    return map { _tier($_) } 1 .. 3;
}

sub _cold_minimum_met {
    my ($stats) = @_;
    return has_candidate_at_least(
        $stats,
        cfg('ZRAM_COLD_TIER_MIN_COLD_PAGES'),
        qw(cold_pages idle_cold_pages huge_idle_cold_pages incompressible_cold_pages),
    );
}

sub _class_minimum_met {
    my ($stats, $minimum_key, @candidate_keys) = @_;
    return has_candidate_at_least($stats, cfg($minimum_key), @candidate_keys);
}

sub _tier_has_candidate {
    my ($tier, $stats, $cold_minimum_met, $state) = @_;
    return 0 if !$tier->{enabled};
    # Without debugfs block_state, pressure work remains bounded and class-based.
    # Normal cold work stays disabled because candidate discovery is unavailable.
    return ($state ne 'normal' && _tier_max_pages($tier, $state) > 0)
        if !$stats->{block_state_available};
    return 0 if !$cold_minimum_met;
    if (exists $TIER_MIN_KEY{$tier->{type}}) {
        return _class_minimum_met(
            $stats,
            $TIER_MIN_KEY{$tier->{type}},
            @{$TIER_CANDIDATE_KEYS{$tier->{type}}},
        );
    }
    if ($tier->{type} eq 'huge') {
        return 1 if !block_state_authoritative($stats);
        my $huge_pages = $stats->{huge_pages} || 0;
        my $huge_idle_pages = $stats->{huge_idle_pages} || 0;
        return ($huge_pages - $huge_idle_pages) >= cfg('ZRAM_COLD_TIER_MIN_HUGE_PAGES') ? 1 : 0;
    }
    return 0;
}

sub _tier_max_pages {
    my ($tier, $state) = @_;
    my $state_max = $tier->{max_pages}{$state} // 0;
    return 0 if $state_max <= 0;
    my $cap_key = $TIER_RECOMPRESS_CAP_KEY{$tier->{type}};
    return $state_max if !defined $cap_key;
    my $class_cap = cfg($cap_key);
    return $class_cap < $state_max ? $class_cap : $state_max;
}

sub _recompress_possible {
    my ($state) = @_;
    return 0 if !_enabled('ZRAM_COLD_TIER_RECOMPRESS_ENABLE');
    for my $tier (_tiers()) {
        next if !$tier->{enabled};
        return 1 if _tier_max_pages($tier, $state) > 0;
    }
    return 0;
}

sub _writeback_possible {
    my ($state, $budget_allows) = @_;
    return 0 if $state eq 'normal';
    return 0 if !$budget_allows;
    return 0 if !_enabled('ZRAM_WRITEBACK_ENABLED');
    return 0 if !_enabled('ZRAM_COLD_TIER_WRITEBACK_ENABLE');
    return 1;
}

sub _maintenance_possible {
    my ($state, $budget_allows) = @_;
    return 0 if !_enabled('ZRAM_COLD_TIER_ENABLE');
    return 1 if _recompress_possible($state);
    return 1 if _writeback_possible($state, $budget_allows);
    return 0;
}

sub _recompress_spec {
    my ($tier, $state, $remaining) = @_;
    my $max_pages = _tier_max_pages($tier, $state);
    $max_pages = $remaining if defined $remaining && $max_pages > $remaining;
    return '' if $max_pages <= 0;
    return join ' ',
        'type=' . $tier->{type},
        'priority=' . $tier->{priority},
        'threshold=' . $tier->{threshold_bytes},
        'max_pages=' . $max_pages;
}

sub _incompressible_candidate {
    my ($stats, $cold_minimum_met) = @_;
    return $cold_minimum_met
        && has_candidate_at_least(
            $stats,
            cfg('ZRAM_COLD_TIER_MIN_INCOMPRESSIBLE_PAGES'),
            qw(incompressible_pages incompressible_cold_pages targeted_incompressible_pages),
        );
}

sub _writeback_class_caps {
    my ($state, $budget_pages_available, $io) = @_;
    return {} if $state eq 'normal';
    return {} if !cfg('ZRAM_WRITEBACK_ENABLED');
    return {} if !cfg('ZRAM_COLD_TIER_WRITEBACK_ENABLE');
    return {} if defined $budget_pages_available && $budget_pages_available <= 0;

    my $pass_cap = writeback_pass_pages_for_state($state, $budget_pages_available, $io);
    return {} if $pass_cap <= 0;

    my %caps;
    if ($state eq 'pressure' || $state eq 'emergency') {
        my $class_cap = cfg('ZRAM_COLD_TIER_WRITEBACK_INCOMPRESSIBLE_MAX_PAGES');
        $caps{incompressible} = $class_cap < $pass_cap ? $class_cap : $pass_cap;
    }
    if ($state eq 'emergency') {
        $caps{huge_idle} = $pass_cap;
    }
    return \%caps;
}

sub _huge_idle_writeback_candidate {
    my ($stats, $cold_minimum_met) = @_;
    return $cold_minimum_met
        && has_candidate_at_least(
            $stats,
            cfg('ZRAM_COLD_TIER_MIN_HUGE_IDLE_PAGES'),
            qw(huge_idle_pages huge_idle_cold_pages targeted_huge_idle_pages),
        );
}

sub _truncate_page_index_spec {
    my ($label, $spec, $max_pages) = @_;
    return '' if !defined $max_pages || $max_pages <= 0;
    return $spec if _page_index_spec_pages($label, $spec) <= $max_pages;

    my @kept;
    my $remaining = $max_pages;
    for my $token (split /\s+/, $spec) {
        last if $remaining <= 0;
        if ($token =~ /\Apage_index=([0-9]+)\z/) {
            push @kept, $token;
            $remaining--;
            next;
        }
        if ($token =~ /\Apage_indexes=([0-9]+)-([0-9]+)\z/) {
            my ($low, $high) = (0 + $1, 0 + $2);
            my $count = $high - $low + 1;
            if ($count <= $remaining) {
                push @kept, $token;
                $remaining -= $count;
                next;
            }
            my $slice_high = $low + $remaining - 1;
            push @kept,
                $slice_high == $low
                ? "page_index=$low"
                : "page_indexes=$low-$slice_high";
            $remaining = 0;
            next;
        }
        fatal("unsupported page index token while truncating $label: $token");
    }

    @kept or fatal("unable to retain any pages while truncating $label");
    return join ' ', @kept;
}

sub _add_writeback {
    my ($plan, $stats, $kind, $remaining_ref) = @_;
    # Even preselected indexes from an incomplete scan are not authoritative.
    # Explicit manual indexes are admitted separately in policy_plan.
    return if !block_state_authoritative($stats);
    my $spec_key = $kind . '_writeback_specs';
    my $targeted = $stats->{$spec_key} || [];
    for my $spec (@{$targeted}) {
        next if !defined $spec || $spec eq '';
        if (defined $remaining_ref && defined ${$remaining_ref}) {
            my $pages = _page_index_spec_pages("$kind writeback spec", $spec);
            if ($pages > ${$remaining_ref}) {
                if (${$remaining_ref} <= 0) {
                    log_msg('debug', "skipping $kind writeback spec with $pages pages; pass budget remaining=${$remaining_ref}");
                    next;
                }
                my $truncated = _truncate_page_index_spec(
                    "$kind writeback spec",
                    $spec,
                    ${$remaining_ref},
                );
                my $truncated_pages = _page_index_spec_pages(
                    "$kind writeback spec",
                    $truncated,
                );
                log_msg(
                    'debug',
                    "truncating $kind writeback spec from $pages pages to $truncated_pages pages; pass budget remaining=${$remaining_ref}",
                );
                ${$remaining_ref} -= $truncated_pages;
                push @{$plan->{writeback}}, $truncated;
                next;
            }
            ${$remaining_ref} -= $pages;
        }
        push @{$plan->{writeback}}, $spec;
    }
    return if @{$targeted};
    if (!block_state_authoritative($stats)) {
        log_msg('debug', "skipping generic $kind writeback; targeted page indexes require authoritative block_state");
        return;
    }
}

sub _fill_gate_met {
    my ($fill_pct) = @_;
    return $fill_pct >= cfg('ZRAM_COLD_TIER_MIN_ZRAM_FILL_PCT') ? 1 : 0;
}

sub _boot_id {
    return read_first_line(cfg('ZRAM_PROCFS_ROOT') . '/sys/kernel/random/boot_id') // '';
}

sub _compaction_cooldown_elapsed {
    my $path = cfg('ZRAM_RUNTIME_DIR') . '/compaction.state';
    return 1 if !-f $path || -l $path;
    open my $fh, '<', $path or return 1;
    my (%saved, $bytes);
    while (my $line = <$fh>) {
        $bytes += length($line);
        last if $bytes > 1024;
        chomp $line;
        my ($key, $value) = split /=/, $line, 2;
        $saved{$key} = $value if defined $key && defined $value;
    }
    close $fh;
    return 1 if ($saved{boot_id} // '') ne _boot_id();
    return 1 if ($saved{monotonic} // '') !~ /\A[0-9]+(?:\.[0-9]+)?\z/;
    return clock_gettime(CLOCK_MONOTONIC) - $saved{monotonic}
        >= cfg('ZRAM_COMPACT_COOLDOWN_SECONDS') ? 1 : 0;
}

sub _compaction_admitted {
    my ($state, $stats, $plan) = @_;
    return 0 if $state ne 'normal' || !_enabled('ZRAM_COLD_TIER_COMPACT_ENABLE');
    return 0 if !(@{$plan->{recompress}} || @{$plan->{writeback}});
    return 0 if !defined($stats->{zsmalloc_freeable_ratio_percent})
        || $stats->{zsmalloc_freeable_ratio_percent} eq 'unknown'
        || $stats->{zsmalloc_freeable_ratio_percent} < cfg('ZRAM_COMPACT_FREEABLE_RATIO_PERCENT');
    return 0 if !_compaction_cooldown_elapsed();
    return 0 if cfg_default('ZRAM_CPU_PSI_ENABLE', 1)
        && defined($stats->{cpu_psi_some_avg10_millionths})
        && $stats->{cpu_psi_some_avg10_millionths} ne 'unknown'
        && $stats->{cpu_psi_some_avg10_millionths} >= cfg('ZRAM_CPU_PSI_SOME_AVG10_THRESHOLD_UNITS');
    return 1;
}

sub _record_compaction {
    my $path = cfg('ZRAM_RUNTIME_DIR') . '/compaction.state';
    write_atomic_text(
        $path,
        'boot_id=' . _boot_id() . "\nmonotonic=" . clock_gettime(CLOCK_MONOTONIC) . "\n",
        mode => 0600,
    );
}

sub policy_plan {
    my ($state, $stats, %opts) = @_;
    my $budget_pages_available = exists $opts{writeback_pages_available}
        ? $opts{writeback_pages_available}
        : (exists $opts{budget_allows} ? undef : writeback_budget_pages_available());
    my $budget_allows = exists $opts{budget_allows}
        ? $opts{budget_allows}
        : (!defined $budget_pages_available || $budget_pages_available > 0 ? 1 : 0);
    my $io = $opts{io_pressure} // io_pressure_snapshot();
    my $remaining_pages = writeback_pass_pages_for_state($state, $budget_pages_available, $io);
    # One pressure-state envelope covers all recompression tiers plus writeback.
    # Reserve half for disk relief when it is available, so recompression
    # cannot consume the whole pass before incompressible pages are handled.
    my $work_remaining = $state eq 'normal' ? undef
        : cfg($state eq 'emergency' ? 'ZRAM_EMERGENCY_WORK_MAX_PAGES' : 'ZRAM_PRESSURE_WORK_MAX_PAGES');
    my $recompress_remaining = defined $work_remaining
        ? (_writeback_possible($state, $budget_allows) ? int($work_remaining / 2) : $work_remaining)
        : undef;
    my $cold_tier_enabled = _enabled('ZRAM_COLD_TIER_ENABLE');
    my $cold_minimum_met;
    my %plan = (
        state => $state,
        io_pressure => $io,
        recompress => [],
        writeback => [],
        compact => 0,
        budget_allows => $budget_allows ? 1 : 0,
        writeback_pass_pages => $remaining_pages,
    );

    if (!$opts{working_set_guard} && $cold_tier_enabled && _enabled('ZRAM_COLD_TIER_RECOMPRESS_ENABLE')) {
        $cold_minimum_met = _cold_minimum_met($stats);
        for my $tier (_tiers()) {
            next if !_tier_has_candidate($tier, $stats, $cold_minimum_met, $state);
            my $spec = _recompress_spec($tier, $state, $recompress_remaining);
            next if $spec eq '';
            push @{$plan{recompress}}, $spec;
            if (defined $work_remaining) {
                my ($pages) = $spec =~ /\bmax_pages=(\d+)\z/;
                defined $pages or fatal('bounded recompression specification lacks its page count');
                $recompress_remaining -= $pages;
                $work_remaining -= $pages;
            }
        }
    }

    if (defined $work_remaining && $remaining_pages > $work_remaining) {
        $remaining_pages = $work_remaining;
        $plan{writeback_pass_pages} = $remaining_pages;
    }

    if ($cold_tier_enabled && _writeback_possible($state, $budget_allows)) {
        $cold_minimum_met = _cold_minimum_met($stats) if !defined $cold_minimum_met;
        my $manual_page_indexes = cfg_default('ZRAM_MAINTENANCE_PAGE_INDEXES', '');
        if ($state ne 'normal' && $manual_page_indexes ne '') {
            my $manual_pages = _page_index_spec_pages('maintenance_page_indexes', $manual_page_indexes);
            if ($manual_pages <= $remaining_pages) {
                push @{$plan{writeback}}, $manual_page_indexes;
                $remaining_pages -= $manual_pages;
            } elsif ($remaining_pages > 0) {
                my $truncated = _truncate_page_index_spec(
                    'maintenance_page_indexes',
                    $manual_page_indexes,
                    $remaining_pages,
                );
                my $truncated_pages = _page_index_spec_pages(
                    'maintenance_page_indexes',
                    $truncated,
                );
                log_msg(
                    'debug',
                    "truncating manual page indexes from $manual_pages pages to $truncated_pages pages; pass budget remaining=$remaining_pages",
                );
                push @{$plan{writeback}}, $truncated;
                $remaining_pages -= $truncated_pages;
            } else {
                log_msg('debug', "skipping manual page indexes with $manual_pages pages; pass budget remaining=$remaining_pages");
            }
        }
        if (!$opts{working_set_guard}
            && ($state eq 'pressure' || $state eq 'emergency')
            && _incompressible_candidate($stats, $cold_minimum_met)) {
            _add_writeback(
                \%plan,
                $stats,
                'incompressible',
                \$remaining_pages,
            );
        }
        if (!$opts{working_set_guard}
            && $state eq 'emergency'
            && _huge_idle_writeback_candidate($stats, $cold_minimum_met)) {
            _add_writeback(\%plan, $stats, 'huge_idle', \$remaining_pages);
        }
    }

    # Device-wide compaction has no page budget; leave it to normal
    # maintenance rather than adding an unbounded tail to a relief pass.
    $plan{compact} = _compaction_admitted($state, $stats, \%plan) ? 1 : 0;
    return \%plan;
}

sub _apply_plan {
    my ($plan) = @_;
    my $operations = 0;
    for my $spec (@{$plan->{recompress}}) {
        my $result = recompress_spec($spec);
        if (!operation_accepted($result) && ref($result) eq 'HASH' && $result->{retryable}) {
            select undef, undef, undef, 0.05;
            $result = recompress_spec($spec);
        }
        $operations++ if operation_accepted($result);
    }
    if (@{$plan->{writeback}}) {
        # Recompression is always first. Its CPU work and candidate discovery
        # can take time, so do not reuse their pre-pass I/O sample for disk I/O.
        my $io = io_pressure_snapshot();
        my $tuning = apply_writeback_batch_size($plan->{state}, $io);
        my $limit = writeback_pass_pages_for_state(
            $plan->{state}, writeback_budget_pages_available(), $io,
        );
        $limit = $plan->{writeback_pass_pages} if $limit > $plan->{writeback_pass_pages};
        if (!$tuning->{applied} && $io->{throttle}) {
            # Older kernels or a denied batch knob cannot guarantee reduced
            # concurrency. Bound the entire synchronous pass to that batch.
            $limit = $tuning->{effective_batch_size} if $limit > $tuning->{effective_batch_size};
            log_msg('warning', 'zram I/O throttle batch knob unavailable; bounding total pass pages to batch limit');
        }
        my $remaining = $limit;
        my @bounded;
        for my $spec (@{$plan->{writeback}}) {
            last if $remaining <= 0;
            my $bounded = _truncate_page_index_spec('I/O-throttled writeback', $spec, $remaining);
            $remaining -= _page_index_spec_pages('I/O-throttled writeback', $bounded);
            push @bounded, $bounded;
        }
        $plan->{writeback} = \@bounded;
        $plan->{io_pressure} = $io;
        $plan->{writeback_pass_pages} = $limit;
        $plan->{writeback_batch_size} = $tuning->{effective_batch_size};
        $plan->{writeback_batch_applied} = $tuning->{applied};
        log_msg('info', 'zram writeback admission state=' . $plan->{state} . ' ' .
            io_pressure_log_fields($io) .
            ' recompression_first=1 batch_size=' . $tuning->{effective_batch_size} .
            ' batch_applied=' . $tuning->{applied} .
            " pass_page_limit=$limit selected_pages=" . ($limit - $remaining));
        for my $spec (@bounded) {
            my $result = writeback_spec($spec);
            if (!operation_accepted($result) && ref($result) eq 'HASH' && $result->{retryable}) {
                select undef, undef, undef, 0.05;
                $result = writeback_spec($spec);
            }
            $operations++ if operation_accepted($result);
        }
    }
    if ($operations > 0 && $plan->{compact} && $plan->{state} eq 'normal') {
        my $result = compact_device();
        _record_compaction() if ref($result) eq 'HASH' ? $result->{accepted} : $result;
    }
    return $operations;
}

sub run_maintenance {
    my (%opts) = @_;
    if (!cfg('ZRAM_COLD_TIER_ENABLE')) {
        log_msg('debug', 'skipping zram maintenance; policy disabled');
        capture_zram_state('maintenance-disabled', scan_block_state => 0);
        return { state => 'disabled', operations => 0 };
    }

    my ($state, $reasons) = $opts{state}
        ? ($opts{state}, $opts{reasons} // ['operator override'])
        : determine_pressure_state();
    $state =~ /\A(?:normal|pressure|emergency)\z/
        or fatal("invalid zram maintenance state: $state");
    my $idle_age = _state_idle_age($state);
    refresh_daily_writeback_budget();
    my $budget_pages_available = writeback_budget_pages_available();
    my $budget_allows = !defined $budget_pages_available || $budget_pages_available > 0 ? 1 : 0;
    my $io = io_pressure_snapshot();
    my $tuning = apply_writeback_batch_size($state, $io);
    if ($state eq 'normal' && !cfg('ZRAM_IDLE_WRITEBACK_ENABLE')) {
        log_msg('debug', 'skipping normal zram maintenance; normal idle policy disabled');
        capture_zram_state(
            'maintenance-normal-disabled',
            state => $state,
            idle_age_sec => $idle_age,
            scan_block_state => 0,
        );
        return { state => $state, operations => 0 };
    }
    if (!_maintenance_possible($state, $budget_allows)) {
        log_msg(
            'debug',
            'skipping zram maintenance state=' . $state .
            ' reason=no enabled recompression/writeback work'
        );
        capture_zram_state(
            "maintenance-$state-no-work",
            state => $state,
            idle_age_sec => $idle_age,
            scan_block_state => 0,
        );
        return { state => $state, operations => 0 };
    }

    my $fill_pct = zram_fill_pct();
    # Logical fill is an idle-work efficiency gate, not a host-memory gate.
    # Poorly compressible data can reach mem_limit well below logical capacity.
    # PSI pressure still obeys cold-page, tier, pass and kernel quota limits.
    if ($state eq 'normal' && !_fill_gate_met($fill_pct)) {
        log_msg(
            'info',
            'skipping zram maintenance state=' . $state .
            ' reason=' . join('; ', @{$reasons || []}) .
            " zram_fill_percent=$fill_pct<" . cfg('ZRAM_COLD_TIER_MIN_ZRAM_FILL_PCT')
        );
        capture_zram_state(
            "maintenance-$state-below-fill",
            state => $state,
            idle_age_sec => $idle_age,
            scan_block_state => 0,
        );
        return {
            state => $state,
            operations => 0,
            skipped => 'below-fill',
            zram_fill_percent => $fill_pct,
        };
    }
    my $mark_succeeded = mark_idle_for_state($state);
    my $previous = previous_working_set_counters();
    my $capabilities = capability_matrix();
    my $block_state_cap = $capabilities->{features}{targeted_writeback}
        // ($capabilities->{telemetry}{block_state}{semantically_verified} ? 1 : 0);
    my $scan_block_state = $block_state_cap ? 1 : 0;
    my $stats = capture_zram_state(
        "maintenance-$state-candidates",
        state => $state,
        idle_age_sec => $idle_age,
        scan_block_state => $scan_block_state,
        writeback_class_caps => _writeback_class_caps($state, $budget_pages_available, $io),
    );
    my $working_set_guard = 0;
    # Working-set telemetry is an admission prerequisite for every automatic
    # state. An emergency does not turn an incomplete counter snapshot into a
    # safe decision.
    $working_set_guard = 1 if !$stats->{vmstat_valid};
    if ($previous->{valid} && $stats->{vmstat_valid}) {
        my $refault_now = ($stats->{refault_anon} // 0) + ($stats->{refault_file} // 0);
        my $refault_before = ($previous->{counters}{refault_anon} // 0) + ($previous->{counters}{refault_file} // 0);
        my $activate_now = ($stats->{activate_anon} // 0) + ($stats->{activate_file} // 0);
        my $activate_before = ($previous->{counters}{activate_anon} // 0) + ($previous->{counters}{activate_file} // 0);
        my $refault_delta = $refault_now >= $refault_before ? $refault_now - $refault_before : 0;
        my $activate_delta = $activate_now >= $activate_before ? $activate_now - $activate_before : 0;
        my $refault_threshold = int(($activate_delta * cfg('ZRAM_WORKING_SET_REFAULT_SUPPRESS_PERCENT')) / 100);
        $refault_threshold = 1 if $refault_threshold < 1;
        $working_set_guard = 1 if $refault_delta >= $refault_threshold && $refault_delta > 0;
        for my $counter (qw(allocstall compaction_stall)) {
            next if !defined($stats->{$counter}) || $stats->{$counter} eq 'unknown';
            next if !defined($previous->{counters}{$counter});
            my $delta = $stats->{$counter} >= $previous->{counters}{$counter}
                ? $stats->{$counter} - $previous->{counters}{$counter} : 0;
            $working_set_guard = 1 if $delta > 0;
        }
    }
    log_msg('info', 'zram working-set guard active; incomplete or adverse counters suppress automatic maintenance')
        if $working_set_guard;
    if (!block_state_authoritative($stats)) {
        log_msg('warning', 'zram candidate snapshot is not authoritative; automatic targeted writeback suppressed, bounded recompression remains available');
    }
    my $plan = policy_plan(
        $state,
        $stats,
        budget_allows => $budget_allows,
        io_pressure => $io,
        writeback_pages_available => $budget_pages_available,
        working_set_guard => $working_set_guard,
    );

    log_msg(
        'info',
        'zram maintenance state=' . $state .
        ' reason=' . join('; ', @{$reasons || []}) .
        ' ' . io_pressure_log_fields($io) .
        ' zram_fill_percent=' . $fill_pct .
        ' idle_mark=' . ($mark_succeeded ? 1 : 0) .
        ' recompress=' . scalar(@{$plan->{recompress}}) .
        ' writeback=' . scalar(@{$plan->{writeback}}) .
        ' budget_allows=' . $plan->{budget_allows} .
        ' writeback_batch_size=' . $tuning->{effective_batch_size} .
        ' writeback_pass_pages=' . $plan->{writeback_pass_pages} .
        (defined $budget_pages_available ? " writeback_budget_pages=$budget_pages_available" : '')
    );
    if (!$plan->{budget_allows} && ($state eq 'pressure' || $state eq 'emergency')) {
        log_msg('info', 'zram writeback budget exhausted; writeback is suppressed for this pass');
    }

    my $operations = _apply_plan($plan);
    if ($operations > 0) {
        capture_zram_state(
            "maintenance-$state-after",
            state => $state,
            idle_age_sec => $idle_age,
            scan_block_state => 0, # no second full scan while relieving pressure
        );
    }
    $plan->{writeback_batch_size} //= $tuning->{effective_batch_size};
    $plan->{operations} = $operations;
    return $plan;
}

1;
