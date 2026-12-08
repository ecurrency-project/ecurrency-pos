#!/usr/bin/env perl
use warnings;
use strict;

# Read-only RPC/REST requests are processed by forked snapshot workers (QBitcoin::Fork):
# a worker serves requests one by one while its snapshot is the current state of the
# master, the master relays the request to it and the response back to the client.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use HTTP::Response;
use Cpanel::JSON::XS;
use Time::HiRes ();
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use QBitcoin::Test::ORM;
use QBitcoin::Const;
use QBitcoin::RPC::Const;
use QBitcoin::Config;
use QBitcoin::Connection qw(socket_set_blocking);
use QBitcoin::REST; # not loaded by QBitcoin::Connection itself
use QBitcoin::ConnectionList;
use QBitcoin::Password::Throttle qw(throttle_key throttle_delay);
use QBitcoin::Fork;

$config->{regtest} = 1;
$SIG{PIPE} = 'IGNORE'; # as in the main loop

my $JSON = Cpanel::JSON::XS->new;

# The state of the "node": $VALUE is what the requests answer, $STATE is what the
# master reports as changed
our $VALUE = 1;
our $STATE = "a";
QBitcoin::Fork->state_signature(sub { $STATE });

my $rpc_mock = Test::MockModule->new('QBitcoin::RPC');
$rpc_mock->mock('cmd_ping', sub { $_[0]->response_ok({ pid => $$, value => $VALUE }) });
$rpc_mock->mock('cmd_getblockcount', sub { Time::HiRes::sleep(1); $_[0]->response_ok({ pid => $$ }) });
$rpc_mock->mock('cmd_getmempoolinfo', sub { die "test exception\n" });
$rpc_mock->mock('cmd_getindexinfo', sub { kill('KILL', $$); sleep 10 });
$rpc_mock->mock('cmd_getbestblockhash', sub {
    $_[0]->register_auth_failure;
    $_[0]->response_error("Incorrect wallet password", ERR_WALLET_PASSWORD_INCORRECT);
});
# Not read-only: processed in the master
$rpc_mock->mock('cmd_walletlock', sub { $_[0]->response_ok({ pid => $$ }) });
$rpc_mock->mock('Warningf', sub {});
my $throttle_mock = Test::MockModule->new('QBitcoin::Password::Throttle');
$throttle_mock->mock('Warningf', sub {});

my $next_port = 40000;
my $CLIENT_IP = "10.0.0.7";
my $CLIENT_ADDR = IPV6_V4_PREFIX . pack("C4", 10, 0, 0, 7);

# A client connection as the main loop creates it, with the request already received.
# Returns the connection and the client's end of the socket
sub send_request {
    my ($request, $type_id) = @_;
    socketpair(my $client, my $server, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
        or die "socketpair: $!";
    socket_set_blocking($server, 0);
    my $connection = QBitcoin::Connection->new(
        type_id   => $type_id // PROTOCOL_RPC,
        socket    => $server,
        state     => STATE_CONNECTED,
        host      => $CLIENT_IP,
        ip        => $CLIENT_IP,
        addr      => $CLIENT_ADDR,
        port      => $next_port++,
        my_ip     => "127.0.0.1",
        my_port   => 1234,
        my_addr   => IPV6_V4_PREFIX . pack("C4", 127, 0, 0, 1),
        direction => DIR_IN,
    );
    $connection->recvbuf = $request;
    $connection->protocol->receive();
    return { connection => $connection, client => $client };
}

sub rpc_request {
    my ($method) = @_;
    my $body = $JSON->encode({ method => $method, params => [] });
    return send_request("POST / HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: " . length($body) . "\r\n\r\n$body");
}

# What the main loop does for the workers
sub pump {
    my ($timeout) = @_;
    my ($rin, $win) = ("", "");
    QBitcoin::Fork->prepare_select(\$rin, \$win);
    select($rin, $win, undef, $timeout // 0.05);
    QBitcoin::Fork->reap();
    QBitcoin::Fork->process_io($rin, $win);
}

# Wait for the response to the request; the connection is closed after it
sub response {
    my ($req) = @_;
    my $data = "";
    my $deadline = Time::HiRes::time() + 10;
    while (Time::HiRes::time() < $deadline) {
        my $rin = "";
        vec($rin, fileno($req->{client}), 1) = 1;
        if (select($rin, undef, undef, 0)) {
            sysread($req->{client}, $data, 65536, length($data))
                or last;
            next;
        }
        pump();
    }
    close($req->{client});
    length($data)
        or return undef;
    my $http_response = HTTP::Response->parse($data);
    my $content = eval { $JSON->decode($http_response->content) };
    return { code => $http_response->code, content => $content, result => ref($content) ? $content->{result} : undef };
}

sub rpc {
    my ($method) = @_;
    return response(rpc_request($method));
}

sub wait_exit {
    my (@pids) = @_;
    for (1 .. 500) {
        QBitcoin::Fork->reap();
        return 1 unless grep { kill(0, $_) } @pids;
        Time::HiRes::sleep(0.01);
    }
    return 0;
}

$config->{snapshot_max_age} = 60; # the age limit has its own test below

# --- One worker serves the requests while the state is the same ---

my $res = rpc("ping");
my $pid1 = $res->{result}->{pid};
ok($pid1 && $pid1 != $$, "read-only request is processed in a forked worker");
is($res->{result}->{value}, 1, "with the state of the master");
is(scalar(QBitcoin::Fork->workers), 1, "the worker stays alive after the request");
is(scalar(grep { $_->type_id == PROTOCOL_RPC } QBitcoin::ConnectionList->list()), 0, "the client connection is closed after the response");

$VALUE = 2;
$res = rpc("ping");
is($res->{result}->{pid}, $pid1, "the next request is processed by the same worker");
is($res->{result}->{value}, 1, "which answers from its snapshot");

# --- A changed state retires the worker ---

$STATE = "b";
$res = rpc("ping");
my $pid2 = $res->{result}->{pid};
ok($pid2 != $pid1 && $pid2 != $$, "new worker after the state change");
is($res->{result}->{value}, 2, "it has the new state");
is(scalar(QBitcoin::Fork->workers), 1, "the old worker is not kept");
ok(wait_exit($pid1), "and it has exited");

# --- A request processed in the master retires the worker too ---

$res = rpc("walletlock");
is($res->{result}->{pid}, $$, "not read-only request is processed in the master");
$res = rpc("ping");
my $pid3 = $res->{result}->{pid};
ok($pid3 != $pid2 && $pid3 != $$, "new worker after a request processed in the master");
ok(wait_exit($pid2), "the previous one has exited");

# --- A REST request is processed by the same worker as an RPC one ---

my $rest = send_request("GET /api/no-such-request HTTP/1.1\r\n\r\n", PROTOCOL_REST);
ok($rest->{connection}->protocol->in_worker, "rest request is given to a worker");
is(scalar(QBitcoin::Fork->workers), 1, "to the same one");
is(response($rest)->{code}, 404, "and is processed as a rest request");
is(rpc("ping")->{result}->{pid}, $pid3, "the worker serves rpc requests after it");

# --- The age limit ---

$config->{snapshot_max_age} = 0.3;
$STATE = "c";
my $pid4 = rpc("ping")->{result}->{pid};
is(rpc("ping")->{result}->{pid}, $pid4, "a fresh snapshot is used again");
my ($rin, $win) = ("", "");
my $timeout = QBitcoin::Fork->prepare_select(\$rin, \$win);
ok(defined($timeout) && $timeout > 0 && $timeout <= 0.3, "the main loop is asked to wake up when the snapshot expires");
Time::HiRes::sleep(0.35);
($rin, $win) = ("", "");
is(QBitcoin::Fork->prepare_select(\$rin, \$win), undef, "no wake up needed after that");
is(scalar(QBitcoin::Fork->workers), 0, "an old snapshot is retired without any request");
ok(kill(0, $pid4), "its worker is not reaped yet");
my $select_start = Time::HiRes::time();
my $nfound = select($rin, undef, undef, 5);
ok($nfound > 0 && Time::HiRes::time() - $select_start < 2, "the exit of the retired worker wakes up select()");
QBitcoin::Fork->process_io($rin, $win);
ok(!kill(0, $pid4), "and it is reaped at once, without reap()");
($rin, $win) = ("", "");
QBitcoin::Fork->prepare_select(\$rin, \$win);
is($rin, "", "nothing to wait for after that");
my $pid5 = rpc("ping")->{result}->{pid};
ok($pid5 != $pid4 && $pid5 != $$, "new worker after the snapshot expired");
$config->{snapshot_max_age} = 60;

# --- A busy worker does not delay the other requests ---

my $slow = rpc_request("getblockcount");
ok($slow->{connection}->protocol->in_worker, "the client of a long request waits for the worker");
ok($slow->{connection}->protocol->timeout(time() + 3600), "and is not timed out meanwhile");
my $started = Time::HiRes::time();
$res = rpc("ping");
ok($res->{result}->{pid} != $pid5 && $res->{result}->{pid} != $$, "another worker is forked while the first one is busy");
cmp_ok(Time::HiRes::time() - $started, "<", 0.9, "and it does not wait for the long request");
is(scalar(QBitcoin::Fork->workers), 2, "two workers now");
$config->{max_fork_children} = 2;
my $slow2 = rpc_request("getblockcount");
is(scalar(QBitcoin::Fork->workers), 2, "the idle worker took the second long request");
$res = rpc("ping");
is($res->{result}->{pid}, $$, "request is processed inline when all the workers are busy");
is(response($slow)->{result}->{pid}, $pid5, "the long request is answered by its worker");
ok(response($slow2)->{result}->{pid}, "and the second one");
delete $config->{max_fork_children};

# --- The client does not wait for the response ---

$STATE = "d";
my $pid6 = rpc("ping")->{result}->{pid};
my $gone = rpc_request("getblockcount");
close($gone->{client});
$gone->{connection}->disconnect(); # as the main loop does on EOF from the client
pump(0.2) for 1 .. 10;
is(rpc("ping")->{result}->{pid}, $pid6, "the worker is used again after its client has gone");

# --- A failed wallet-password check ---

my $key = throttle_key($CLIENT_ADDR);
is(throttle_delay($key), 0, "no lockout before the failure");
$res = rpc("getbestblockhash");
is($res->{content}->{error}->{code}, ERR_WALLET_PASSWORD_INCORRECT, "the worker rejected the password");
cmp_ok(throttle_delay($key), ">", 0, "the failure is recorded by the master");
my $pid7 = rpc("ping")->{result}->{pid};
ok($pid7 != $pid6 && $pid7 != $$, "and the workers without it are retired");

# --- An exception in the request ---

$res = rpc("getmempoolinfo");
is($res->{code}, 500, "error response on an exception in the worker");
is(scalar(QBitcoin::Fork->workers), 0, "the worker is not used after an exception");
my $pid8 = rpc("ping")->{result}->{pid};
ok($pid8 != $pid7 && $pid8 != $$, "the next request gets a new worker");
ok(wait_exit($pid7), "the failed one has exited");

# --- The worker dies in the middle of a request ---

$res = rpc("getindexinfo");
is($res->{code}, 500, "error response when the worker died");
is(scalar(QBitcoin::Fork->workers), 0, "the dead worker is forgotten");
my $pid9 = rpc("ping")->{result}->{pid};
ok($pid9 != $pid8 && $pid9 != $$, "the next request gets a new worker");

# --- The worker cannot open its database snapshot ---

{
    my $fork_mock = Test::MockModule->new('QBitcoin::Fork');
    $fork_mock->mock('db_snapshot_begin', sub { die "test database error\n" });
    $fork_mock->mock($_, sub {}) foreach qw(Errf Warningf);
    $STATE = "e";
    is(rpc("ping")->{result}->{pid}, $$, "request is processed inline when the worker failed to open the database snapshot");
    is(scalar(QBitcoin::Fork->workers), 0, "there is no such worker");
}
my $pid10 = rpc("ping")->{result}->{pid};
ok($pid10 != $pid9 && $pid10 != $$, "the next request gets a worker");

# --- Fork is disabled ---

$config->{fork_requests} = 0;
is(rpc("ping")->{result}->{pid}, $$, "request is processed inline when fork is disabled");
delete $config->{fork_requests};

# --- Shutdown ---

my @pids = QBitcoin::Fork->workers;
QBitcoin::Fork->close_workers();
ok(@pids && !grep({ kill(0, $_) } @pids), "the idle workers have exited and are reaped when the master has closed them");

done_testing();
