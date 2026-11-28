package Zram::Procfs;

use strict;
use warnings;

use Exporter qw(import);
use Zram::Config qw(cfg);
use Zram::Procfs::Reader;
use Zram::VMStat qw(vmstat_snapshot);

our @EXPORT_OK = qw(
  proc_path memory_pressure_snapshot pressure_snapshot psi_avg10_millionths
  mem_available_bytes mem_total_bytes vmstat_snapshot
);

my $READER;
sub _reader { $READER ||= Zram::Procfs::Reader->new(); return $READER; }

sub proc_path {
    my (@parts) = @_;
    my $root = cfg('ZRAM_PROCFS_ROOT');
    $root =~ s{/+\z}{};
    return join '/', $root, @parts;
}

sub pressure_snapshot {
    my ($resource) = @_;
    return _reader()->pressure(proc_path('pressure', $resource));
}

sub memory_pressure_snapshot {
    my $mem = _reader()->meminfo(proc_path('meminfo'));
    my $psi = pressure_snapshot('memory');
    return {
        mem_available_bytes => $mem->{available},
        mem_total_bytes => $mem->{total},
        psi_some_avg10_millionths => $psi->{some},
        psi_full_avg10_millionths => $psi->{full},
        meminfo_valid => $mem->{valid},
        psi_valid => $psi->{valid},
        telemetry_state => ($mem->{valid} && $psi->{valid}) ? 'ok' : 'degraded',
    };
}

sub psi_avg10_millionths {
    my ($field) = @_;
    my $value = pressure_snapshot('memory')->{$field};
    return $value;
}

sub mem_available_bytes { return _reader()->meminfo(proc_path('meminfo'))->{available}; }
sub mem_total_bytes { return _reader()->meminfo(proc_path('meminfo'))->{total}; }

1;
