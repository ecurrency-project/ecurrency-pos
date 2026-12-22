#! /usr/bin/env perl
use warnings;
use strict;

# A synced node which got no block of a peer into its best branch for 2 * FORCE_BLOCKS slots
# asks a peer for the blocks above its locators (QBitcoin::Network::check_peer_blocks).
# The node of this test builds its own branch and does not see the announces of the peer,
# as a node with the clock behind does: the weight of the peer it knows is stale.
# - no request before the period is over, and no request while the blockchain is not synced;
# - the request is a batch one ("getblks" with locators), the blockchain remains synced;
# - the branch of the peer comes as the answer and replaces our own blocks without the reorg
#   penalty, however deep the fork is;
# - the peer which has nothing above our locators answers by the announce of its best block:
#   nothing is requested then, and the next request is after the same period.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use List::Util qw(min);
use QBitcoin::Test::ORM;
use QBitcoin::Test::BlockSerialize;
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::BlockchainParams;
use QBitcoin::Peer;
use QBitcoin::Connection;
use QBitcoin::ProtocolState qw(blockchain_synced last_peer_block_time);
use QBitcoin::Block;
use QBitcoin::Network;

$config->{regtest} = 1;

my @queue; # requests to the peer which are not answered yet: [ command, data ]
my $protocol_module = Test::MockModule->new('QBitcoin::Protocol');
$protocol_module->mock('send_message', sub { push @queue, [ $_[1], $_[2] ] if $_[1] eq "getblks" || $_[1] eq "sendblock"; 1 });

my $block_module = Test::MockModule->new('QBitcoin::Block');
$block_module->mock('static_reward', sub { 0 });

my $peer = QBitcoin::Peer->new(type_id => PROTOCOL_QBITCOIN, ip => '127.0.0.1');
my $connection = QBitcoin::Connection->new(peer => $peer, state => STATE_CONNECTED);
my $protocol = $connection->protocol;
$protocol->greeted = 1;

my $period = 2 * FORCE_BLOCKS * BLOCK_INTERVAL;

sub new_block {
    my ($height, $name, $prev) = @_;
    my $block = QBitcoin::Block->new(
        height       => $height,
        time         => GENESIS_TIME + $height * BLOCK_INTERVAL * FORCE_BLOCKS,
        hash         => sprintf("%s%031u", $name, $height), # 32 bytes, as locators are
        prev_hash    => $prev ? $prev->hash : undef,
        transactions => [],
        weight       => ($prev ? $prev->weight : 0) + 100,
    );
    $block->merkle_root = $block->calculate_merkle_root();
    return $block;
}

# The peer answers the oldest request: "getblks" as cmd_getblks does (the blocks after the highest
# known locator, the announce of its best block if there are none), "sendblock" by its best block
my @peer_chain;
my $blocks_sent = 0;
sub peer_answer {
    my ($command, $data) = @{shift @queue};
    if ($command eq "sendblock") {
        $protocol->cmd_block($peer_chain[-1]->serialize);
        return;
    }
    my ($low_time, $count) = unpack("Vv", substr($data, 0, 6));
    my %locators = map { substr($data, 6 + $_ * 32, 32) => 1 } 0 .. $count - 1;
    my ($match) = grep { $locators{$peer_chain[$_]->hash} } reverse 0 .. $#peer_chain;
    defined($match) or die "No common locator\n";
    my @blocks = @peer_chain[$match + 1 .. min($match + BLOCKS_IN_BATCH, $#peer_chain)];
    if (@blocks) {
        $blocks_sent += @blocks;
        $protocol->cmd_blocks(pack("C", scalar @blocks) . join("", map { $_->serialize } @blocks));
    }
    else {
        my $best = $peer_chain[-1];
        $protocol->cmd_ihave(pack("VQ<a32", $best->time, $best->weight, $best->hash));
    }
}

# The common part is received from the peer
push @peer_chain, new_block(0, "a");
push @peer_chain, new_block($_, "a", $peer_chain[-1]) foreach 1 .. 5;
$protocol->cmd_block($_->serialize) foreach @peer_chain;
is(QBitcoin::Block->best_block->hash, $peer_chain[-1]->hash, "common part of the blockchain");

QBitcoin::Network::check_peer_blocks();
is(scalar(@queue), 0, "no request while the blockchain is not synced");
blockchain_synced(1);
last_peer_block_time(time());

# Our own branch; the peer builds its one, a block longer, and we do not see its announces
my $our_best = $peer_chain[-1];
foreach my $height (6 .. 15) {
    QBitcoin::Block->store_blocks(); # as the main loop does: old levels are freed only when stored
    $our_best = new_block($height, "b", $our_best);
    $our_best->receive() == 0
        or die "Can't receive our block $height\n";
}
push @peer_chain, new_block($_, "c", $peer_chain[-1]) foreach 6 .. 16;
is(QBitcoin::Block->best_block->hash, $our_best->hash, "our own branch is the best one");
ok($protocol->has_weight < QBitcoin::Block->best_weight, "known weight of the peer is stale");

QBitcoin::Network::check_peer_blocks();
is(scalar(@queue), 0, "no request before the period is over");

last_peer_block_time(time() - $period - 1);
QBitcoin::Network::check_peer_blocks();
is(scalar(@queue), 1, "one request after the period without blocks of peers");
is($queue[0]->[0], "getblks", "blocks are requested by locators");
ok(blockchain_synced(), "blockchain remains synced");
ok($protocol->syncing, "the peer is syncing");
QBitcoin::Network::check_peer_blocks();
is(scalar(@queue), 1, "the request is not repeated");

peer_answer() while @queue;
is(QBitcoin::Block->best_block->hash, $peer_chain[-1]->hash, "switched to the branch of the peer");
ok($blocks_sent >= 11, "the peer sent its branch from a common block");
ok(blockchain_synced(), "blockchain is synced");
ok(!$protocol->syncing, "the peer is not syncing");
ok(time() - last_peer_block_time() < $period, "a block of the peer is in the best branch");

# The peer has nothing above our locators
$blocks_sent = 0;
last_peer_block_time(time() - $period - 1);
QBitcoin::Network::check_peer_blocks();
is(scalar(@queue), 1, "blocks are requested again after the period");
peer_answer();
is(scalar(@queue), 0, "nothing is requested by the announce of the known block");
is($blocks_sent, 0, "the peer has no blocks for us");
is(QBitcoin::Block->best_block->hash, $peer_chain[-1]->hash, "the best block is the same");
ok(blockchain_synced(), "blockchain is synced");
QBitcoin::Network::check_peer_blocks();
is(scalar(@queue), 0, "the next request is after the same period");

done_testing();
