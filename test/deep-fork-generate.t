#! /usr/bin/env perl
use warnings;
use strict;

# Synchronization of a fork deeper than MAX_PENDING_BLOCKS in "synced" (non-batch) mode
# while the node goes on generating its own blocks, as the staking nodes did after the
# split of 2026-12-11. The branch of the peer is heavier than ours, but no connected
# part of it is: the branches grow at the same rate, and the reorg is penalized.
# The peer is simulated: it answers each "sendblock" and "sendtx" in the order of requests,
# as a tcp connection does.
# - the branch is downloaded by a single walk: the node never has two block requests
#   to the peer at the same time, and requests no block twice during a pass;
# - the connected part of the branch survives the cleanup of old blocks, which runs on
#   each our new block, during the whole download: while the node waits for a block,
#   and while it waits for the transactions of the next pending block;
# - the branch is connected up to the best block of the peer, and then the choice of the
#   branch is made by the usual check in receive(), with the reorg penalty.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use List::Util qw(sum0 max);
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
use Bitcoin::Serialized;

$config->{regtest} = 1;

my @queue; # requests to the peer which are not answered yet: [ command, data ]
my $protocol_module = Test::MockModule->new('QBitcoin::Protocol');
$protocol_module->mock('send_message', sub { push @queue, [ $_[1], $_[2] ] if $_[1] eq "sendblock" || $_[1] eq "sendtx"; 1 });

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
sub our_hash   { sprintf("a%031u", $_[0]) } # 32 bytes, as "ihave" has
sub peer_hash  { sprintf("c%031u", $_[0]) }

# Our branch: empty blocks (each is in a slot of a forced block), every block adds 100 to the weight
my $our_height = -1;
sub generate_block {
    QBitcoin::Block->store_blocks(); # as the main loop does: old levels are freed only when stored
    my $height = ++$our_height;
    my $block = QBitcoin::Block->new(
        height       => $height,
        time         => block_time($height),
        hash         => our_hash($height),
        prev_hash    => $height ? our_hash($height - 1) : undef,
        transactions => [],
        weight       => ($height + 1) * 100,
    );
    $block->merkle_root = $block->calculate_merkle_root();
    $block->receive() == 0
        or die "Can't receive our block $height\n";
    QBitcoin::Block->best_block->hash eq $block->hash
        or die "Our block $height is not the best one\n";
}

# The branch of the peer: fork after our block 0, a transaction in each block, every block adds 100 too
my (%peer_block, %peer_tx);
my $peer_height = 0;
my $tx_value = 10;
sub peer_generate_block {
    my ($add_weight) = @_;
    my $height = ++$peer_height;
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
        prev_hash    => $height > 1 ? peer_hash($height - 1) : our_hash(0),
        transactions => [ $tx ],
        weight       => ($height > 1 ? $peer_block{peer_hash($height - 1)}->weight : 100) + ($add_weight // 100),
    );
    $block->merkle_root = $block->calculate_merkle_root();
    $peer_block{$block->hash} = $block;
    return $block;
}

sub peer_announce {
    my $best = $peer_block{peer_hash($peer_height)};
    $protocol->cmd_ihave(pack("VQ<a32", $best->time, $best->weight, $best->hash));
}

my $max_block_requests = 0; # the most block requests to the peer at the same time
my %block_sent;             # how many times the peer sent each block since the walk started
my $walks = 0;              # how many times the peer was asked for its best block
my $answered = 0;

# The peer answers the oldest request
sub peer_answer {
    $max_block_requests = max($max_block_requests, scalar grep { $_->[0] eq "sendblock" } @queue);
    my ($command, $data) = @{shift @queue};
    $answered++;
    if ($command eq "sendtx") {
        $protocol->cmd_tx($peer_tx{$data}) if $peer_tx{$data};
    }
    else {
        # as cmd_sendblock: the best block instead of an unknown one
        my $block = $peer_block{$data} // $peer_block{peer_hash($peer_height)};
        if ($block->hash eq peer_hash($peer_height)) {
            # a pass starts from the best block of the peer
            $walks++;
            %block_sent = ();
        }
        $block_sent{$block->hash}++;
        block_hash($block->hash);
        $protocol->cmd_block($block->serialize);
    }
}

sub connected { # is the block of the peer branch connected (received with all its ancestors)?
    return QBitcoin::Block->block_pool(peer_hash($_[0]));
}

generate_block() foreach 0 .. 9;
blockchain_synced(1);
generate_block(); # frees the old levels: the fork block is now in the database only
ok(!QBitcoin::Block->block_pool(our_hash(0)), "fork block is not in memory");

my $depth = 2 * MAX_PENDING_BLOCKS + 44; # three passes of the walk
peer_generate_block() foreach 1 .. $depth;
peer_announce();
is(scalar(@queue), 1, "best block of the peer requested");

my $connected = 0;   # the height the branch of the peer is connected up to
my $lost;            # the connected part of the branch was dropped
my $dup_requests = 0;
my $steps = 0;
while (@queue && !connected($peer_height)) {
    peer_answer();
    $dup_requests += grep { $_ > 1 } values %block_sent;
    %block_sent = map { $_ => 1 } keys %block_sent;
    # Both branches grow while the node downloads the branch of the peer
    if (++$steps % 7 == 0) {
        generate_block();
    }
    if ($steps % 61 == 0) {
        peer_generate_block();
        peer_announce();
    }
    if ($steps == 100) {
        # The peer sends the block again while the walk goes on (a block of a repeated walk):
        # the request for the ancestor of the lowest pending block is not repeated
        my $requests = @queue;
        $protocol->syncing(0);
        block_hash(peer_hash($depth));
        $protocol->cmd_block($peer_block{peer_hash($depth)}->serialize);
        is(scalar(@queue), $requests, "pending block received again makes no new request");
        ok($protocol->syncing, "the peer which is asked for the ancestor of a pending block is syncing");
    }
    if ($connected && !connected($connected)) {
        $lost //= "block $connected at step $steps";
        $connected = 0;
    }
    $connected++ while connected($connected + 1);
    last if $steps > 20 * $depth; # the download does not converge
}

ok(connected($peer_height), "branch of the peer is connected up to its best block")
    or diag("connected up to $connected of $peer_height after $steps steps, " . scalar(@queue) . " requests are not answered");
is($lost, undef, "connected part of the branch was never dropped");
is($max_block_requests, 1, "single block request to the peer at a time");
is($dup_requests, 0, "no block was requested twice during a pass");
is($walks, 4, "three passes for the branch and one more for the blocks announced during the last one");
ok($our_height > 9 + $depth / 7, "our blocks were generated during the download ($our_height)");
ok($penalty_checks > 0, "reorg penalty was checked for the connected branch");
is(QBitcoin::Block->best_block->hash, our_hash($our_height), "the penalized branch is not the best one");
ok(!$protocol->syncing, "the download is finished");

# One more block of the peer outweighs the penalty: the connected branch becomes the best one
peer_generate_block(100_000_000);
peer_announce();
peer_answer() while @queue;
is(QBitcoin::Block->best_block->hash, peer_hash($peer_height), "switched to the branch of the peer");
is(QBitcoin::Block->blockchain_height, $peer_height, "height of the branch of the peer");

done_testing();
