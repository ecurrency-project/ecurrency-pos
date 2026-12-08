#! /usr/bin/env perl
use warnings;
use strict;

# The main loop must wake up when the nearest connection timeout expires, not only
# when something else happens (or SELECT_TIMEOUT is over): a silent RPC client
# is disconnected in RPC_TIMEOUT, and the loop does not spin while it waits for that.
# A client whose request is being processed by a snapshot worker has no time limit:
# it is neither disconnected nor a reason to wake up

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

my ($select_timeout, $no_wait);
BEGIN {
    # installed before QBitcoin::Network is compiled to see the timeout of its select()
    *CORE::GLOBAL::select = sub {
        @_ == 4 or return CORE::select($_[0]);
        $select_timeout = $_[3];
        return CORE::select($_[0], $_[1], $_[2], $no_wait ? 0 : $_[3]);
    };
}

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
# the second one has just sent the beginning of its request, this wakes up the loop;
# the request of the third one is being processed by a snapshot worker for a long time
my ($idle_client, $idle_connection) = rpc_client();
my ($slow_client, $slow_connection) = rpc_client();
my ($worker_client, $worker_connection) = rpc_client();
$idle_connection->protocol->update_time = time() - (RPC_TIMEOUT - 2);
syswrite($slow_client, "POST / HTTP/1.1\r\n");
$worker_connection->protocol->in_worker = 1;
$worker_connection->protocol->update_time = time() - 2 * RPC_TIMEOUT;

my $network = Test::MockModule->new('QBitcoin::Network');
$network->mock($_ => sub { [] }) foreach qw(bind_addr bind_rpc_addr bind_rest_addr);
my $start = Time::HiRes::time();
my ($passes, $closed_after, $slow_closed, $passes_left);
# Called once per pass of the main loop, before select()
$network->mock(cleanup_peers => sub {
    if (defined $passes_left) {
        $passes_left-- or die "done\n";
    }
    elsif (++$passes && is_closed($idle_client)) {
        $closed_after = Time::HiRes::time() - $start;
        $slow_closed = is_closed($slow_client);
        # Leave only the client waiting for the worker and look at the timeout of select()
        # after the next pass over the connections; the loop is not to sleep in it meanwhile
        $slow_connection->disconnect();
        $no_wait = 1;
        $passes_left = 1;
    }
});

alarm(SELECT_TIMEOUT * 3);
eval { QBitcoin::Network->main_loop() };
is($@, "done\n", "main loop was running until the idle client is disconnected and for two passes more");
alarm(0);

cmp_ok($closed_after, '<', SELECT_TIMEOUT / 2, "idle client is disconnected by its own timeout, not by the next wake up of the loop");
cmp_ok($closed_after, '>', 0.5, "and not before this timeout");
ok(!$slow_closed, "the client with the later timeout is still connected");
cmp_ok($passes, '<', 10, "the loop does not spin waiting for the timeout");
ok(!is_closed($worker_client), "the client waiting for the response of a worker is not timed out");
is($select_timeout, SELECT_TIMEOUT, "and the loop does not wake up for it");

done_testing();
