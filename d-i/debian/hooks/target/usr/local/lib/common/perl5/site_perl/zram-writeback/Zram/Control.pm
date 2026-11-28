package Zram::Control;

use strict;
use warnings;

use Exporter qw(import);
use IO::Socket::UNIX;
use Time::HiRes qw(time);
use Zram::Config qw(cfg cfg_default);
use Zram::Error qw(fatal);

our @EXPORT_OK = qw(control_socket_path request_control);

use constant MAX_RESPONSE_BYTES => 65_536;
use constant REQUEST_TIMEOUT_SECONDS => 3;

sub control_socket_path {
    my $configured = cfg_default('ZRAM_CONTROL_SOCKET', '');
    return $configured if defined $configured && $configured ne '';
    return cfg('ZRAM_RUNTIME_DIR') . '/controller.sock';
}

sub request_control {
    my ($request) = @_;
    defined $request && $request =~ /\A[A-Za-z0-9_.:= -]{1,4096}\z/
        or fatal('invalid zram controller request');
    my $socket = IO::Socket::UNIX->new(
        Type => SOCK_STREAM,
        Peer => control_socket_path(),
    ) or fatal('zram controller is unavailable');
    $socket->autoflush(1);
    print {$socket} "$request\n" or fatal('failed to send zram controller request');
    my $deadline = time() + REQUEST_TIMEOUT_SECONDS;
    my $response = '';
    while (length($response) < MAX_RESPONSE_BYTES && time() < $deadline) {
        my $n = sysread($socket, my $chunk, 4096);
        last if !defined($n) || $n == 0;
        $response .= $chunk;
        last if $response =~ /\n\z/;
    }
    close $socket;
    $response =~ s/\s+\z//;
    length($response) > 0 or fatal('zram controller returned no response');
    $response =~ /\Aok(?:\s|\z)/ or fatal("zram controller rejected request: $response");
    return $response;
}

1;
