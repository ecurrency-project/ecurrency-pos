#!/usr/bin/env perl
use warnings;
use strict;

# RPC and REST connections over the limit: the client is told that the node is
# overloaded (http 503) instead of a connection closed without any answer.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use HTTP::Response;
use Cpanel::JSON::XS;
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use QBitcoin::Test::ORM;
use QBitcoin::Const;
use QBitcoin::RPC::Const;
use QBitcoin::Config;
use QBitcoin::Connection qw(socket_set_blocking);
use QBitcoin::REST; # not loaded by QBitcoin::Connection itself
use QBitcoin::Network;

$config->{regtest} = 1;
$config->{fork_requests} = 0;
$SIG{PIPE} = 'IGNORE'; # as in the main loop

my $JSON = Cpanel::JSON::XS->new;

my $network_mock = Test::MockModule->new('QBitcoin::Network');
$network_mock->mock('Warningf', sub {});
my $rpc_mock = Test::MockModule->new('QBitcoin::RPC');
my $processed = 0;
$rpc_mock->mock('cmd_ping', sub { $processed++; $_[0]->response_ok("pong") });

my $next_port = 40000;

# A client connection as the main loop creates it
sub connection {
    my ($type_id, $overloaded) = @_;
    socketpair(my $client, my $server, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
        or die "socketpair: $!";
    socket_set_blocking($server, 0);
    my $connection = QBitcoin::Connection->new(
        type_id   => $type_id,
        socket    => $server,
        state     => STATE_CONNECTED,
        host      => "10.0.0.7",
        ip        => "10.0.0.7",
        addr      => IPV6_V4_PREFIX . pack("C4", 10, 0, 0, 7),
        port      => $next_port++,
        my_ip     => "127.0.0.1",
        my_port   => 1234,
        my_addr   => IPV6_V4_PREFIX . pack("C4", 127, 0, 0, 1),
        direction => DIR_IN,
    );
    $connection->protocol->overloaded = $overloaded;
    return { connection => $connection, client => $client };
}

# The data came from the client; returns what the client got back, undef if nothing yet
sub receive {
    my ($conn, $data) = @_;
    $conn->{connection}->recvbuf .= $data;
    $conn->{connection}->protocol->receive();
    my $rin = "";
    vec($rin, fileno($conn->{client}), 1) = 1;
    select($rin, undef, undef, 0)
        or return undef;
    my $response = "";
    1 while sysread($conn->{client}, $response, 65536, length($response));
    return HTTP::Response->parse($response);
}

sub slot {
    my ($type_id) = @_;
    return QBitcoin::Network::api_connection_slot($type_id, 2, "10.0.0.7");
}

# --- Which connections are served ---

is(slot(PROTOCOL_RPC), 0, "a connection is served while the limit is not reached");
my @served = map { connection(PROTOCOL_RPC, slot(PROTOCOL_RPC)) } 1 .. 2;
is(slot(PROTOCOL_RPC), 1, "a connection over the limit is accepted to be refused");
is(slot(PROTOCOL_REST), 0, "the connections of another protocol are counted apart");
my @refused = map { connection(PROTOCOL_RPC, slot(PROTOCOL_RPC)) } 1 .. 2;
is_deeply([ map { $_->{connection}->protocol->overloaded } @refused ], [ 1, 1 ], "the next connections are over the limit too");
is(slot(PROTOCOL_RPC), undef, "the connection is closed when too many are being refused already");
$refused[1]->{connection}->disconnect();
is(slot(PROTOCOL_RPC), 1, "one more may be refused when one of them has gone");
$served[1]->{connection}->disconnect();
is(slot(PROTOCOL_RPC), 0, "and one more may be served when a served one has gone");

# --- The answer to a connection over the limit ---

my $body = $JSON->encode({ method => "ping", params => [] });
my $request = "POST / HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: " . length($body) . "\r\n\r\n$body";
is(receive($refused[0], substr($request, 0, 40)), undef, "no answer until the whole request is read");
my $response = receive($refused[0], substr($request, 40));
is($response && $response->code, 503, "rpc request over the limit gets 503");
is(eval { $JSON->decode($response->content)->{error}->{message} }, "Server is overloaded", "with the reason in the rpc error");
is($processed, 0, "the request is not processed");
ok(!$refused[0]->{connection}->protocol, "the connection is closed after the answer");
$response = receive($served[0], $request);
is($response && $response->code, 200, "a served connection is answered as usual");
is($processed, 1, "its request is processed");

my $rest = connection(PROTOCOL_REST, 1);
$response = receive($rest, "GET /api/blocks/tip/height HTTP/1.1\r\nHost: localhost\r\n\r\n");
is($response && $response->code, 503, "rest request over the limit gets 503");
is($response->content, "Server is overloaded", "with the reason");
ok(!$rest->{connection}->protocol, "the connection is closed after the answer");

done_testing();
