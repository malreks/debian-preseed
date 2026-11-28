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
    while (length($text) <= MAX_BYTES) {
        my $n = read($fh, my $chunk, 4096);
        last if !defined($n) || $n == 0;
        $text .= $chunk;
    }
    close $fh;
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
        next if !defined $name || !$wanted{$name};
        $counters{$name} = 0 + $value;
    }
    return { valid => 1, reason => 'ok', counters => \%counters };
}

1;
