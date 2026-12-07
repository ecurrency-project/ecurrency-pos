#! /usr/bin/env perl
use warnings;
use strict;

# The main loop must wake up when the nearest connection timeout expires, not only
# when something else happens (or SELECT_TIMEOUT is over): a silent RPC client
# is disconnected in RPC_TIMEOUT, and the loop does not spin while it waits for that

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use Time::HiRes;
use Socket;

use QBitcoin::Test::ORM;
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::Connection;
use QBitcoin::Network;

$config->{pinned_only} = 1; # no outgoing connections
$config->{generate} = 0;

my $next_port = 0;
sub rpc_client {
    socketpair(my $client, my $server, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
        or die "socketpair: $!";
    QBitcoin::Connection::socket_set_blocking($_, 0) foreach $client, $server;
    my $connection = QBitcoin::Connection->new(
        type_id    => PROTOCOL_RPC,
        socket     => $server,
        state      => STATE_CONNECTED,
        state_time => time(),
        ip         => "127.0.0.1",
        addr       => IPV6_V4_PREFIX . pack("C4", 127, 0, 0, 1),
        port       => 50000 + ++$next_port,
        direction  => DIR_IN,
    );
    return ($client, $connection);
}

sub is_closed {
    my ($client) = @_;
    my $n = sysread($client, my $data, 1);
    return defined($n) && $n == 0;
}

# The first client connected RPC_TIMEOUT-2 seconds ago and is silent since then;
# the second one has just sent the beginning of its request, this wakes up the loop
my ($idle_client, $idle_connection) = rpc_client();
my ($slow_client) = rpc_client();
$idle_connection->protocol->update_time = time() - (RPC_TIMEOUT - 2);
syswrite($slow_client, "POST / HTTP/1.1\r\n");

my $network = Test::MockModule->new('QBitcoin::Network');
$network->mock($_ => sub { [] }) foreach qw(bind_addr bind_rpc_addr bind_rest_addr);
my $start = Time::HiRes::time();
my ($passes, $closed_after, $slow_closed);
# Called once per pass of the main loop, before select()
$network->mock(cleanup_peers => sub {
    $passes++;
    if (is_closed($idle_client)) {
        $closed_after = Time::HiRes::time() - $start;
        $slow_closed = is_closed($slow_client);
        die "done\n";
    }
});

alarm(SELECT_TIMEOUT * 3);
eval { QBitcoin::Network->main_loop() };
is($@, "done\n", "main loop was running until the idle client is disconnected");
alarm(0);

cmp_ok($closed_after, '<', SELECT_TIMEOUT / 2, "idle client is disconnected by its own timeout, not by the next wake up of the loop");
cmp_ok($closed_after, '>', 0.5, "and not before this timeout");
ok(!$slow_closed, "the client with the later timeout is still connected");
cmp_ok($passes, '<', 10, "the loop does not spin waiting for the timeout");

done_testing();
