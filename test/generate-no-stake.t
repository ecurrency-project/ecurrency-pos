#! /usr/bin/env perl
use warnings;
use strict;

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use QBitcoin::Test::ORM;
use QBitcoin::Test::BlockSerialize qw(block_hash);
use QBitcoin::Test::MakeTx;
use QBitcoin::Test::Send qw(send_tx send_block);
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::BlockchainParams;
use QBitcoin::Transaction;
use QBitcoin::Block;
use QBitcoin::Generate;
use QBitcoin::Generate::Control;

# A node with block generation enabled and no coins to stake (2026-12-11, qecr01): a
# transaction which pays a fee gives a reward, and a reward needs a stake, so such a
# node builds no block while a paid transaction is in the mempool. A block with the
# free transactions only is not built either: any node with a stake builds a better
# one in this slot. The node chose the transactions, found that it had nothing to
# stake and returned with the generation gate open, so it did the same on every pass
# of the main loop.

#$config->{debug} = 1;
$config->{regtest} = 1;

my $protocol_module = Test::MockModule->new('QBitcoin::Protocol');
$protocol_module->mock('send_message', sub { 1 });
my $transaction_module = Test::MockModule->new('QBitcoin::Transaction');
$transaction_module->mock('validate_coinbase', sub { 0 });
my $block_module = Test::MockModule->new('QBitcoin::Block');
$block_module->mock('static_reward', sub { 0 });

my $coins1 = send_tx(0, undef);
my $coins2 = send_tx(0, undef);
send_block(0, "a0", undef, 50, $coins1, $coins2);
is(QBitcoin::Block->blockchain_height, 0, "Block a0 received");

my $free = send_tx(0, $coins1);
my $paid = send_tx(10, $coins2);
ok($free && $paid, "Free and paid transactions are in the mempool");

my $slot = GENESIS_TIME + BLOCK_INTERVAL;
QBitcoin::Generate::Control->generate_new();
block_hash("b1");
is(QBitcoin::Generate->generate($slot), undef, "No block for a paid transaction without a stake");
is(QBitcoin::Generate::Control->generated_time, $slot, "...and the gate is closed for the slot");
is(QBitcoin::Block->best_block->hash, "a0", "The best block is the same");
ok(QBitcoin::Transaction->get($free->hash) && QBitcoin::Transaction->get($paid->hash),
    "Both transactions wait in the mempool");

done_testing();
