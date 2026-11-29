package Zram::Pressure;

use strict;
use warnings;

use Exporter qw(import);
use Zram::Config qw(cfg cfg_default);
use Zram::Logger qw(log_msg);
use Zram::Pressure::Evaluator;
use Zram::Procfs qw(memory_pressure_snapshot pressure_snapshot);

our @EXPORT_OK = qw(determine_pressure_state memory_pressure_gate_met);
my $EVALUATOR;
sub _evaluator { $EVALUATOR ||= Zram::Pressure::Evaluator->new(); return $EVALUATOR; }

sub _thresholds {
    return {
        pressure_mem_available_pct => cfg('ZRAM_PRESSURE_MEM_AVAILABLE_PCT'),
        emergency_mem_available_pct => cfg('ZRAM_EMERGENCY_MEM_AVAILABLE_PCT'),
        pressure_some => cfg('ZRAM_PRESSURE_SOME_AVG10_THRESHOLD_UNITS'),
        pressure_full => cfg('ZRAM_PRESSURE_FULL_AVG10_THRESHOLD_UNITS'),
        emergency_some => cfg('ZRAM_EMERGENCY_SOME_AVG10_THRESHOLD_UNITS'),
        emergency_full => cfg('ZRAM_EMERGENCY_FULL_AVG10_THRESHOLD_UNITS'),
        minimum_free => cfg('ZRAM_MIN_FREE_MEMORY_BYTES'),
        cpu_some => cfg_default('ZRAM_CPU_PSI_SOME_AVG10_THRESHOLD_UNITS', 200000),
        cpu_full => cfg_default('ZRAM_CPU_PSI_FULL_AVG10_THRESHOLD_UNITS', 100000),
        io_some => cfg_default('ZRAM_IO_PSI_SOME_AVG10_THRESHOLD_UNITS', 10000000),
        io_full => cfg_default('ZRAM_IO_PSI_FULL_AVG10_THRESHOLD_UNITS', 2000000),
        cpu_required => cfg_default('ZRAM_CPU_PSI_ENABLE', 1),
        io_required => cfg_default('ZRAM_IO_PSI_ENABLE', 1),
    };
}

sub determine_pressure_state {
    return ('normal', ['pressure policy disabled'], {}) if !cfg('ZRAM_PRESSURE_ENABLED');
    my $memory = memory_pressure_snapshot();
    my $cpu = cfg_default('ZRAM_CPU_PSI_ENABLE', 1)
        ? pressure_snapshot('cpu') : { some => undef, full => undef };
    my $io = cfg_default('ZRAM_IO_PSI_ENABLE', 1)
        ? pressure_snapshot('io') : { some => undef, full => undef };
    $memory->{cpu_some_avg10_millionths} = $cpu->{some};
    $memory->{cpu_full_avg10_millionths} = $cpu->{full};
    $memory->{io_some_avg10_millionths} = $io->{some};
    $memory->{io_full_avg10_millionths} = $io->{full};
    my ($state, $reasons, $facts) = _evaluator()->evaluate($memory, _thresholds());
    log_msg('debug', 'pressure state=' . $state . ' telemetry=' . ($facts->{telemetry_state} // 'unknown'));
    return ($state, $reasons, $facts);
}

sub memory_pressure_gate_met {
    my ($state) = determine_pressure_state();
    return ($state eq 'pressure' || $state eq 'emergency') ? 1 : 0;
}

1;
