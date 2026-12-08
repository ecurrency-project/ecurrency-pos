#!/usr/bin/env perl
use warnings;
use strict;

# A snapshot worker (QBitcoin::Fork) answers from the memory of the master as it was at
# the fork and from the database. The master goes on writing to the database while the
# worker is busy: it stores blocks which the worker still has in its memory, it deletes
# stored blocks of a branch which is the best one for the worker. The worker must read
# the database as it was at the fork, otherwise it counts such blocks twice or not at all.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use File::Temp ();
use QBitcoin::Config;
my $DB_DIR;
BEGIN {
    # The workers open their own connections, so the database is a file. With a dsn given
    # from outside (a database server) the test runs on it
    if (!$config->{dsn}) {
        $DB_DIR = File::Temp->newdir();
        $config->{dsn} = "DBI:SQLite:$DB_DIR/qbitcoin.sqlite";
    }
}

use Test::More;
use Test::MockModule;
use HTTP::Response;
use Cpanel::JSON::XS;
use Time::HiRes ();
use List::Util qw(sum0);
use Socket qw(AF_UNIX SOCK_STREAM PF_UNSPEC);
use QBitcoin::Test::ORM;
use QBitcoin::Test::BlockSerialize;
use QBitcoin::Test::Send qw(send_block send_tx);
use QBitcoin::Const;
use QBitcoin::Connection qw(socket_set_blocking);
use QBitcoin::ConnectionList;
use QBitcoin::Block;
use QBitcoin::Network;
use QBitcoin::Fork;
use QBitcoin::ProtocolState qw(blockchain_synced mempool_synced);
use QBitcoin::Script::OpCodes qw(:OPCODES);
use QBitcoin::Script qw(op_pushdata);
use QBitcoin::Crypto qw(hash160);
use QBitcoin::Address qw(address_by_hash);
use QBitcoin::Utils qw(address_balance);
use QBitcoin::ORM qw(dbh wal_checkpoint_truncate);

$config->{regtest} = 1;
$config->{snapshot_max_age} = 60;
$SIG{PIPE} = 'IGNORE'; # as in the main loop

my $JSON = Cpanel::JSON::XS->new;

my $protocol_module = Test::MockModule->new('QBitcoin::Protocol');
$protocol_module->mock('send_message', sub { 1 });
my $transaction_module = Test::MockModule->new('QBitcoin::Transaction');
$transaction_module->mock('validate_coinbase', sub { 0 });
my $block_module = Test::MockModule->new('QBitcoin::Block');
$block_module->mock('static_reward', sub { 0 });

# The worker stops here in the middle of a request, before it reads the database,
# until the test lets it go
pipe(my $gate_r, my $gate_w)
    or die "pipe: $!";
my $cmd_getaddressbalance = QBitcoin::RPC->can('cmd_getaddressbalance');
my $rpc_mock = Test::MockModule->new('QBitcoin::RPC');
$rpc_mock->mock('cmd_getaddressbalance', sub {
    sysread($gate_r, my $go, 1);
    $cmd_getaddressbalance->(@_);
});

QBitcoin::Fork->state_signature(\&QBitcoin::Network::state_signature);

my $next_port = 40000;

sub balance_request {
    my ($address) = @_;
    my $body = $JSON->encode({ method => "getaddressbalance", params => [ $address ] });
    socketpair(my $client, my $server, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
        or die "socketpair: $!";
    socket_set_blocking($server, 0);
    my $connection = QBitcoin::Connection->new(
        type_id   => PROTOCOL_RPC,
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
    $connection->recvbuf = "POST / HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: " . length($body) . "\r\n\r\n$body";
    $connection->protocol->receive();
    return { connection => $connection, client => $client };
}

# What the main loop does for the workers
sub pump {
    my ($rin, $win) = ("", "");
    QBitcoin::Fork->maintain_db_pool();
    QBitcoin::Fork->prepare_select(\$rin, \$win);
    select($rin, $win, undef, 0.05);
    QBitcoin::Fork->reap();
    QBitcoin::Fork->process_io($rin, $win);
}

# Let the worker go, wait for its response and return the balance in it
sub balance_response {
    my ($req) = @_;
    syswrite($gate_w, "g");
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
    my $content = eval { $JSON->decode(HTTP::Response->parse($data)->content) };
    return ref($content) && defined($content->{result}) ? int($content->{result} * DENOMINATOR + 0.5) : undef;
}

# Each block pays to the address, and the block 7 spends what the block 1 paid
my $script = op_pushdata("snapshot") . OP_DROP . OP_1;
my $address = address_by_hash(hash160($script));
my @paid;
my $weight = 0;
sub pay_block {
    my ($height, $hash, $prev_hash, @tx) = @_;
    push @tx, $paid[$height] = send_tx(0, undef, $script);
    send_block($height, $hash, $prev_hash, $weight += 10, @tx);
}

pay_block(0, "a0", undef);
pay_block($_, "a$_", "a" . ($_ - 1)) foreach 1 .. 6;
pay_block(7, "a7", "a6", send_tx(0, $paid[1]));
pay_block($_, "a$_", "a" . ($_ - 1)) foreach 8 .. 10;
blockchain_synced(1);
mempool_synced(1);
is(QBitcoin::Block->blockchain_height, 10, "the blocks are received");

QBitcoin::Block->best_block($_)->store() foreach 0 .. 5;
is(QBitcoin::Block->max_db_height, 5, "a part of them is stored");

my $expected = sum0(map { $_->out->[0]->value } @paid) - $paid[1]->out->[0]->value;
is(address_balance($address, 1), $expected, "balance by the master");

# --- The master stores blocks while a worker is busy ---

my $request = balance_request($address);
ok($request->{connection}->protocol->in_worker, "the request is given to a worker");
QBitcoin::Block->store_blocks();
is(QBitcoin::Block->max_db_height, 10, "the master has stored the rest of the blocks meanwhile");
is(balance_response($request), $expected, "the worker does not count the blocks stored after its fork twice");

$request = balance_request($address);
ok($request->{connection}->protocol->in_worker, "the next request is given to a worker");
is(balance_response($request), $expected, "balance by a worker forked after that");

# --- The master replaces stored blocks while a worker is busy ---

$request = balance_request($address);
ok($request->{connection}->protocol->in_worker, "the request is given to a worker");
$weight += 100;
send_block(9, "b9", "a8", $weight += 10, send_tx(0, undef));
send_block(10, "b10", "b9", $weight += 10, send_tx(0, undef));
is(QBitcoin::Block->best_block(10)->hash, "b10", "the master has switched to another branch meanwhile");
is(QBitcoin::Block->max_db_height, 8, "and has deleted the stored blocks of the old one");
is(balance_response($request), $expected, "the worker still has the blocks of its branch");

$expected -= $paid[9]->out->[0]->value + $paid[10]->out->[0]->value;
$request = balance_request($address);
is(balance_response($request), $expected, "balance by a worker forked after that");

# --- The snapshot lives as long as the worker, and no longer ---

my ($worker_pid) = QBitcoin::Fork->workers;
SKIP: {
    skip "not SQLite", 3 if dbh->get_info(17) ne "SQLite";
    my $orm_mock = Test::MockModule->new('QBitcoin::ORM');
    $orm_mock->mock('Warningf', sub {});
    ok(!wal_checkpoint_truncate(), "an idle worker keeps its snapshot of the database between the requests");
    QBitcoin::Fork->state_changed;
    for (1 .. 200) {
        pump();
        last unless kill(0, $worker_pid);
    }
    ok(!kill(0, $worker_pid), "the worker exits as soon as the master has changed something by itself");
    ok(wal_checkpoint_truncate(), "and the replaced data can be purged from the WAL file at once");
}

QBitcoin::Fork->close_workers();

done_testing();
