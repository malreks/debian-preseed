package Zram::VMStat;

use strict;
use warnings;

use Exporter qw(import);
use Fcntl qw(O_NOFOLLOW O_RDONLY);
use Zram::Config qw(cfg);

our @EXPORT_OK = qw(vmstat_snapshot);

use constant MAX_BYTES => 131_072;
use constant MAX_LINE => 512;

sub vmstat_snapshot {
    my $path = cfg('ZRAM_PROCFS_ROOT') . '/vmstat';
    sysopen my $fh, $path, O_RDONLY | O_NOFOLLOW or return { valid => 0, reason => 'unreadable' };
    binmode $fh, ':raw';
    my $text = '';
    my $read_error = 0;
    while (length($text) <= MAX_BYTES) {
        my $n = read($fh, my $chunk, 4096);
        if (!defined $n) {
            $read_error = 1;
            last;
        }
        last if $n == 0;
        $text .= $chunk;
    }
    my $closed = close $fh;
    return { valid => 0, reason => 'read-failed' } if $read_error;
    return { valid => 0, reason => 'close-failed' } if !$closed;
    return { valid => 0, reason => 'oversized' } if length($text) > MAX_BYTES;
    my %wanted = map { $_ => 1 } qw(
        workingset_refault_anon workingset_refault_file
        workingset_activate_anon workingset_activate_file
        pswpin pswpout allocstall allocstall_dma allocstall_normal
        allocstall_movable compact_stall compaction_stall
    );
    my %counters;
    for my $line (split /\n/, $text) {
        next if length($line) > MAX_LINE;
        my ($name, $value) = $line =~ /\A([a-z0-9_]+)\s+([0-9]+)\s*\z/;
        next if !defined $name || (!$wanted{$name} && $name !~ /\Aallocstall_[a-z0-9_]+\z/);
        $counters{$name} = 0 + $value;
    }

    # These counters are consumed together by the working-set admission
    # guard. A readable file with only a subset would otherwise look valid and
    # silently turn missing evidence into zero activity. Normalize common
    # kernel spelling variants before enforcing completeness.
    if (!exists $counters{allocstall}) {
        my $allocstall = 0;
        my $have_allocstall = 0;
        for my $name (keys %counters) {
            next if $name !~ /\Aallocstall_[a-z0-9_]+\z/;
            $allocstall += $counters{$name};
            $have_allocstall = 1;
        }
        $counters{allocstall} = $allocstall if $have_allocstall;
    }
    $counters{compaction_stall} = $counters{compact_stall}
        if !exists($counters{compaction_stall}) && exists($counters{compact_stall});

    my @required = qw(
        workingset_refault_anon workingset_refault_file
        workingset_activate_anon workingset_activate_file
        allocstall compaction_stall
    );
    for my $name (@required) {
        return {
            valid => 0,
            reason => 'incomplete',
            counters => \%counters,
            missing => [grep { !exists $counters{$_} } @required],
        } if !exists $counters{$name};
    }
    return { valid => 1, reason => 'ok', counters => \%counters };
}

1;
