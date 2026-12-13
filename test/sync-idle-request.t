#! /usr/bin/env perl
use warnings;
use strict;

# The peer replaces its best blocks while the node connects its branch: the node waits for the
# transactions of a block the peer does not have anymore, and the peer never answers this request.
# When the node detects it (the "pong" is received with nothing before it), it requests the best
# block of the peer at once, without waiting for the next announce. So the peer remains in the
# syncing state, and the connected part of its branch, which has less weight than our branch,
# is not dropped on our next block.
# The peer is simulated: it answers each "sendblock" and "sendtx" in the order of requests.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use List::Util qw(sum0);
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

my $block_module = Test::MockModule->new('QBitcoin::Block');
$block_module->mock('static_reward', sub { 0 });

my $peer = QBitcoin::Peer->new(type_id => PROTOCOL_QBITCOIN, ip => '127.0.0.1');
my $connection = QBitcoin::Connection->new(peer => $peer, state => STATE_CONNECTED);
my $protocol = $connection->protocol;

sub block_time { GENESIS_TIME + $_[0] * BLOCK_INTERVAL * FORCE_BLOCKS }
sub our_hash   { sprintf("a%031u", $_[0]) } # 32 bytes, as "ihave" has

# Our branch: empty blocks, every block adds 100 to the weight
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

# The branch of the peer: fork after our block 0, a transaction in each block
my (%peer_block, %peer_tx, @peer_chain);
my $tx_value = 10;
sub peer_generate_block {
    my ($letter, $add_weight) = @_;
    my $height = @peer_chain + 1;
    my $tx = QBitcoin::Transaction->new(
        out           => [ QBitcoin::TXO->new_txo( value => $tx_value, scripthash => hash160("txo_$tx_value"), data => "" ) ],
        in            => [],
        coins_created => $tx_value,
        tx_type       => TX_TYPE_COINBASE,
    );
    $tx_value += 10;
    $tx->calculate_hash;
    $peer_tx{$tx->hash} = $tx->serialize . "\x00" x 16;
    my $block = QBitcoin::Block->new(
        time         => block_time($height),
        hash         => sprintf("%s%031u", $letter, $height),
        prev_hash    => @peer_chain ? $peer_chain[-1]->hash : our_hash(0),
        transactions => [ $tx ],
        weight       => (@peer_chain ? $peer_chain[-1]->weight : 100) + $add_weight,
    );
    $block->merkle_root = $block->calculate_merkle_root();
    $peer_block{$block->hash} = $block;
    push @peer_chain, $block;
}

# The peer drops its best block with the transactions of the block
sub peer_drop_block {
    my $block = pop @peer_chain;
    delete $peer_block{$block->hash};
    delete $peer_tx{$_->hash} foreach @{$block->transactions};
}

sub peer_announce {
    my $best = $peer_chain[-1];
    $protocol->cmd_ihave(pack("VQ<a32", $best->time, $best->weight, $best->hash));
}

# The peer answers the oldest request; no answer if it has no such transaction
sub peer_answer {
    my ($command, $data) = @{shift @queue};
    if ($command eq "sendtx") {
        $protocol->cmd_tx($peer_tx{$data}) if $peer_tx{$data};
    }
    else {
        # as cmd_sendblock: the best block instead of an unknown one
        my $block = $peer_block{$data} // $peer_chain[-1];
        block_hash($block->hash);
        $protocol->cmd_block($block->serialize);
    }
}

sub idle_pong { # "pong" for our "ping" with nothing received between them
    $protocol->last_cmd_ping = 1;
    $protocol->cmd_pong(pack("Q", 1));
}

generate_block() foreach 0 .. 19;
blockchain_synced(1);
generate_block(); # frees the old levels: the fork block is now in the database only

# The first three blocks of the peer have less weight than our branch, its best block has more
peer_generate_block("c", 100) foreach 1 .. 3;
peer_generate_block("c", 5000);
peer_generate_block("c", 100);
my ($c3, $c4) = map { $_->hash } @peer_chain[2, 3];
peer_announce();
peer_answer() foreach 1 .. 5; # the walk down the branch to the fork
is_deeply([ map { $_->[0] } @queue ], [ "sendtx" ], "the branch is downloaded down to the fork");

# The peer replaces its two best blocks by the heavier ones (which outweigh the reorg penalty)
peer_drop_block() foreach 1 .. 2;
peer_generate_block("d", 100_000_000) foreach 1 .. 2;
my $d5 = $peer_chain[-1]->hash;
peer_announce();
peer_answer() while @queue;
ok(QBitcoin::Block->block_pool($c3), "the blocks the peer still has are connected");
ok(QBitcoin::Block->is_pending($c4), "the block replaced by the peer waits for its transaction");
ok($protocol->syncing, "the peer is in the syncing state");

generate_block();
ok(QBitcoin::Block->block_pool($c3), "connected part of the branch is kept while we wait for the peer");

idle_pong();
ok(!QBitcoin::Block->is_pending($c4), "the block the peer will not deliver is dropped");
is_deeply(\@queue, [ [ "sendblock", $d5 ] ], "best block of the peer is requested when the lost request is detected");
ok($protocol->syncing, "the peer remains in the syncing state");

generate_block();
ok(QBitcoin::Block->block_pool($c3), "connected part of the branch is kept on our next block");

peer_answer() while @queue;
ok(QBitcoin::Block->block_pool($d5), "branch of the peer is connected up to its new best block");
is(QBitcoin::Block->best_block->hash, $d5, "switched to the branch of the peer");
ok(!$protocol->syncing, "the download is finished");

done_testing();
