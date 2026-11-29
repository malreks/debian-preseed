package Zram::Control;

use strict;
use warnings;

use Errno qw(EAGAIN EINPROGRESS EINTR EWOULDBLOCK);
use Exporter qw(import);
use Fcntl qw(FD_CLOEXEC F_GETFD F_GETFL F_SETFD F_SETFL O_NONBLOCK);
use IO::Select;
use IO::Socket::UNIX;
use Socket qw(AF_UNIX SOCK_STREAM SOL_SOCKET SO_ERROR sockaddr_un);
use Time::HiRes qw(time);
use Zram::Config qw(cfg cfg_default);
use Zram::Error qw(fatal);

our @EXPORT_OK = qw(control_socket_path request_control);

use constant MAX_RESPONSE_BYTES => 65_536;
use constant REQUEST_TIMEOUT_SECONDS => 3;

sub _set_nonblocking {
    my ($socket) = @_;
    my $flags = fcntl($socket, F_GETFL, 0);
    defined($flags) && fcntl($socket, F_SETFL, $flags | O_NONBLOCK)
        or fatal('failed to make zram control socket nonblocking');
    my $fdflags = fcntl($socket, F_GETFD, 0);
    defined($fdflags) && fcntl($socket, F_SETFD, $fdflags | FD_CLOEXEC)
        or fatal('failed to set zram control socket close-on-exec');
}

sub _wait_for {
    my ($socket, $mode, $deadline) = @_;
    my $select = IO::Select->new($socket);
    while (1) {
        my $remaining = $deadline - time();
        return 0 if $remaining <= 0;
        my @ready = $mode eq 'read'
            ? $select->can_read($remaining)
            : $select->can_write($remaining);
        return 1 if @ready;
    }
}

sub _connect {
    my ($path, $deadline) = @_;
    my $socket = IO::Socket::UNIX->new(Type => SOCK_STREAM)
        or fatal("zram controller socket allocation failed: $!");
    _set_nonblocking($socket);
    my $connected = connect($socket, sockaddr_un($path));
    if (!$connected) {
        my $error = 0 + $!;
        if ($error != EINPROGRESS && $error != EAGAIN && $error != EWOULDBLOCK && $error != EINTR) {
            close $socket;
            fatal("zram controller connection failed: errno=$error");
        }
        if (!_wait_for($socket, 'write', $deadline)) {
            close $socket;
            fatal('zram controller connection timed out');
        }
        my $raw_error = getsockopt($socket, SOL_SOCKET, SO_ERROR);
        my $socket_error = defined($raw_error) ? unpack('i', $raw_error) : 0;
        if ($socket_error) {
            close $socket;
            fatal("zram controller connection failed: errno=$socket_error");
        }
    }
    return $socket;
}

sub _write_request {
    my ($socket, $payload, $deadline) = @_;
    my $offset = 0;
    while ($offset < length($payload)) {
        _wait_for($socket, 'write', $deadline)
            or fatal('zram controller request timed out while sending');
        my $written = syswrite($socket, $payload, length($payload) - $offset, $offset);
        if (!defined $written) {
            next if $! == EINTR || $! == EAGAIN || $! == EWOULDBLOCK;
            fatal("failed to send zram controller request: errno=" . (0 + $!));
        }
        $written > 0 or fatal('zram controller closed while receiving request');
        $offset += $written;
    }
}

sub control_socket_path {
    my $configured = cfg_default('ZRAM_CONTROL_SOCKET', '');
    return $configured if defined $configured && $configured ne '';
    return cfg('ZRAM_RUNTIME_DIR') . '/controller.sock';
}

sub request_control {
    my ($request) = @_;
    defined $request && $request =~ /\A[A-Za-z0-9_.:= -]{1,4096}\z/
        or fatal('invalid zram controller request');
    my $deadline = time() + REQUEST_TIMEOUT_SECONDS;
    my $socket = _connect(control_socket_path(), $deadline);
    _write_request($socket, "$request\n", $deadline);
    my $response = '';
    my $complete = 0;
    while (length($response) < MAX_RESPONSE_BYTES && time() < $deadline) {
        _wait_for($socket, 'read', $deadline)
            or last;
        my $read_limit = MAX_RESPONSE_BYTES - length($response);
        my $n = sysread($socket, my $chunk, $read_limit < 4096 ? $read_limit : 4096);
        if (!defined $n) {
            next if $! == EINTR || $! == EAGAIN || $! == EWOULDBLOCK;
            close $socket;
            fatal("failed to read zram controller response: errno=" . (0 + $!));
        }
        last if $n == 0;
        $response .= $chunk;
        if ($response =~ /\n\z/) {
            $complete = 1;
            last;
        }
    }
    close $socket;
    $complete or fatal('zram controller response timed out or exceeded its limit');
    $response =~ s/\s+\z//;
    length($response) > 0 or fatal('zram controller returned no response');
    $response =~ /\Aok(?:\s|\z)/ or fatal("zram controller rejected request: $response");
    return $response;
}

1;
