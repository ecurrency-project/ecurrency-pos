#! /usr/bin/env perl
use warnings;
use strict;

# Synchronization of a fork deeper than the locators of a batch request reach, in batch mode
# (the blockchain is not synced): the branch of the peer is heavier than ours, but no its part
# below our height is. The peer is simulated: it answers "getblks" as cmd_getblks does and
# "sendtx", each in the order of the requests, as a tcp connection does.
# - the way down to the fork point is made once: after the first batch of the branch the next
#   batches are requested from the top of the received part of the branch, so no request goes
#   without a matching locator and no block is sent twice;
# - the node never has two batch requests to the peer at the same time, also when the peer
#   announces new blocks while a batch waits for its transactions;
# - the branch is connected up to the best block of the peer, and then the choice of the
#   branch is made by the usual check in receive(), with the reorg penalty.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use List::Util qw(sum0 min max);
use QBitcoin::Test::ORM;
use QBitcoin::Test::BlockSerialize;
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::BlockchainParams;
use QBitcoin::Peer;
use QBitcoin::Connection;
use QBitcoin::ProtocolState qw(blockchain_synced);
use QBitcoin::Block;
use QBitcoin::Transaction;
use QBitcoin::TXO;
use QBitcoin::Crypto qw(hash160);

$config->{regtest} = 1;

my @queue; # requests to the peer which are not answered yet: [ command, data ]
my $protocol_module = Test::MockModule->new('QBitcoin::Protocol');
$protocol_module->mock('send_message', sub { push @queue, [ $_[1], $_[2] ] if $_[1] eq "getblks" || $_[1] eq "sendtx"; 1 });

my $transaction_module = Test::MockModule->new('QBitcoin::Transaction');
$transaction_module->mock('validate_coinbase', sub { 0 });
$transaction_module->mock('coins_created', sub { $_[0]->{coins_created} //= @{$_[0]->in} ? 0 : sum0(map { $_->value } @{$_[0]->out}) });
$transaction_module->mock('serialize_coinbase', sub { "\x00" });
$transaction_module->mock('deserialize_coinbase', sub { unpack("C", shift->get(1)) });

my $penalty_checks = 0;
my $block_module = Test::MockModule->new('QBitcoin::Block');
$block_module->mock('static_reward', sub { 0 });
$block_module->mock('reorg_penalty', sub { $penalty_checks++; $block_module->original('reorg_penalty')->(@_) });

my $peer = QBitcoin::Peer->new(type_id => PROTOCOL_QBITCOIN, ip => '127.0.0.1');
my $connection = QBitcoin::Connection->new(peer => $peer, state => STATE_CONNECTED);
my $protocol = $connection->protocol;

sub block_time { GENESIS_TIME + $_[0] * BLOCK_INTERVAL * FORCE_BLOCKS }
sub our_hash   { sprintf("a%031u", $_[0]) } # 32 bytes, as locators are
sub peer_hash  { sprintf("c%031u", $_[0]) }

# Our branch: empty blocks (each is in a slot of a forced block), every block adds 100 to the weight
my $our_height = -1;
my @peer_chain; # blocks of the peer by height, the common part included
sub generate_block {
    QBitcoin::Block->store_blocks(); # as the main loop does: old levels are freed only when stored
    my $height = ++$our_height;
    my %args = (
        height       => $height,
        time         => block_time($height),
        hash         => our_hash($height),
        prev_hash    => $height ? our_hash($height - 1) : undef,
        transactions => [],
        weight       => ($height + 1) * 100,
    );
    my $block = QBitcoin::Block->new(%args);
    $block->merkle_root = $block->calculate_merkle_root();
    $block->receive() == 0
        or die "Can't receive our block $height\n";
    QBitcoin::Block->best_block->hash eq $block->hash
        or die "Our block $height is not the best one\n";
    return $block;
}

# The branch of the peer: a transaction in each block, every block adds 100 too
my %peer_tx;
my $tx_value = 10;
sub peer_generate_block {
    my ($add_weight) = @_;
    my $height = @peer_chain;
    my $tx = QBitcoin::Transaction->new(
        out           => [ QBitcoin::TXO->new_txo( value => $tx_value, scripthash => hash160("txo_$height"), data => "" ) ],
        in            => [],
        coins_created => $tx_value,
        tx_type       => TX_TYPE_COINBASE,
    );
    $tx_value += 10;
    $tx->calculate_hash;
    $peer_tx{$tx->hash} = $tx->serialize . "\x00" x 16;
    my $block = QBitcoin::Block->new(
        time         => block_time($height),
        hash         => peer_hash($height),
        prev_hash    => $peer_chain[-1]->hash,
        transactions => [ $tx ],
        weight       => $peer_chain[-1]->weight + ($add_weight // 100),
    );
    $block->merkle_root = $block->calculate_merkle_root();
    push @peer_chain, $block;
}

sub peer_announce {
    my $best = $peer_chain[-1];
    $protocol->cmd_ihave(pack("VQ<a32", $best->time, $best->weight, $best->hash));
}

my $max_batch_requests = 0; # the most batch requests to the peer at the same time
my %block_sent;             # how many times the peer sent each block in a batch after a matched locator
my @requests;               # for each batch request: the height of the matched locator, undef if none
my $batches_sent = 0;       # how many batches of blocks of the branch the peer sent

# The peer answers the oldest request
sub peer_answer {
    $max_batch_requests = max($max_batch_requests, scalar grep { $_->[0] eq "getblks" } @queue);
    my ($command, $data) = @{shift @queue};
    if ($command eq "sendtx") {
        $protocol->cmd_tx($peer_tx{$data}) if $peer_tx{$data};
        return;
    }
    # as cmd_getblks: the blocks after the highest known locator, otherwise
    # the blocks just before and just after $low_time
    my ($low_time, $count) = unpack("Vv", substr($data, 0, 6));
    my %locators = map { substr($data, 6 + $_ * 32, 32) => 1 } 0 .. $count - 1;
    my ($match) = grep { $locators{$peer_chain[$_]->hash} } reverse 0 .. $#peer_chain;
    push @requests, $match;
    my @blocks;
    if (defined $match) {
        @blocks = @peer_chain[$match + 1 .. min($match + BLOCKS_IN_BATCH, $#peer_chain)];
    }
    else {
        my ($before) = grep { $peer_chain[$_]->time <= $low_time } reverse 0 .. $#peer_chain;
        @blocks = @peer_chain[$before .. min($before + 1, $#peer_chain)];
    }
    @blocks or return;
    if (defined $match) {
        $block_sent{$_->hash}++ foreach @blocks;
        $batches_sent++;
    }
    $protocol->cmd_blocks(pack("C", scalar @blocks) . join("", map { $_->serialize } @blocks));
    # The peer announces its best block while the batch waits for its transactions
    peer_announce() if defined $match;
}

sub connected { # is the block of the peer branch connected (received with all its ancestors)?
    return QBitcoin::Block->block_pool($peer_chain[$_[0]]->hash);
}

# Common part of the branches
my $fork_height = 50;
push @peer_chain, generate_block() foreach 0 .. $fork_height;
# Our branch is deeper than the locators of a batch request reach: 10 last blocks and 32 steps
my $our_depth = 3000;
generate_block() foreach 1 .. $our_depth;
QBitcoin::Block->store_blocks();
ok(!blockchain_synced(), "blockchain is not synced");
ok(!QBitcoin::Block->block_pool(our_hash($fork_height)), "fork block is not in memory");

# The branch of the peer is heavier than ours only at its top
peer_generate_block() foreach 1 .. $our_depth + 5;
peer_announce();
is(scalar(grep { $_->[0] eq "getblks" } @queue), 1, "batch of blocks requested");

my $steps = 0;
my $first_batch; # index of the request which got the first batch of the branch
while (@queue && !connected($#peer_chain)) {
    peer_answer();
    $first_batch //= $#requests if $batches_sent;
    # The peer announces new blocks while the node downloads its branch
    if (++$steps % 50 == 0) {
        peer_generate_block();
        peer_announce();
    }
    last if $steps > 10 * @peer_chain; # the download does not converge
}

ok(connected($#peer_chain), "branch of the peer is connected up to its best block")
    or diag("$steps steps, " . scalar(@queue) . " requests are not answered");
ok(defined($first_batch), "the branch is found");
ok((grep { !defined } @requests[0 .. $first_batch]) > 0, "the way down to the fork point needs requests without a matching locator");
is(scalar(grep { !defined } @requests[$first_batch .. $#requests]), 0, "no request without a matching locator after the first batch");
is(scalar(grep { $_ > 1 } values %block_sent), 0, "no block was sent twice in the batches");
is($max_batch_requests, 1, "single batch request to the peer at a time");
ok($penalty_checks > 0, "reorg penalty was checked for the connected branch");
is(QBitcoin::Block->best_block->hash, our_hash($our_height), "the penalized branch is not the best one");

# One more block of the peer outweighs the penalty: the connected branch becomes the best one
peer_generate_block(100_000_000);
peer_announce();
peer_answer() while @queue;
is(QBitcoin::Block->best_block->hash, $peer_chain[-1]->hash, "switched to the branch of the peer");
is(QBitcoin::Block->blockchain_height, $#peer_chain, "height of the branch of the peer");

done_testing();
