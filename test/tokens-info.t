#! /usr/bin/env perl
use warnings;
use strict;

# get_tokens_info: total_supply, mint_allowed and clawback_allowed of a token by the transaction
# which creates it and the transactions which spend its permissions, in in-memory blocks and
# in stored ones.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use List::Util qw(sum0);
use QBitcoin::Const;
BEGIN { no warnings 'redefine'; *QBitcoin::Const::MAX_EMPTY_TX_IN_BLOCK = sub () { 100 } };
use QBitcoin::Test::ORM;
use QBitcoin::Test::BlockSerialize;
use QBitcoin::Test::MakeTx;
use QBitcoin::Test::Send qw(send_block send_tx);
use QBitcoin::Test::Tokens qw(send_tokens_tx);
use QBitcoin::Config;
use QBitcoin::Block;
use QBitcoin::Transaction;
use QBitcoin::ProtocolState qw(blockchain_synced);
use QBitcoin::Utils qw(get_tokens_info);

$config->{regtest} = 1;

my $protocol_module = Test::MockModule->new('QBitcoin::Protocol');
$protocol_module->mock('send_message', sub { 1 });
my $transaction_module = Test::MockModule->new('QBitcoin::Transaction');
$transaction_module->mock('validate_coinbase', sub { $_[0]->{min_tx_time} = $_[0]->{min_tx_block_height} = -1; return 0; });
$transaction_module->mock('coins_created', sub { $_[0]->{coins_created} //= @{$_[0]->in} ? 0 : sum0(map { $_->value } @{$_[0]->out}) });
$transaction_module->mock('serialize_coinbase', sub { "\x00" });
$transaction_module->mock('deserialize_coinbase', sub { unpack("C", shift->get(1)) });
my $block_module = Test::MockModule->new('QBitcoin::Block');
$block_module->mock('static_reward', sub { 0 });

blockchain_synced(1);

use constant MINT     => TOKEN_PERMISSION_MINT;
use constant CLAWBACK => TOKEN_PERMISSION_CLAWBACK;
my $MAX_TXS = QBitcoin::Utils::TOKEN_INFO_MAX_TXS;

sub transfer { TOKEN_TXO_TYPE_TRANSFER . pack("Q<", $_[0]) }
sub permissions { TOKEN_TXO_TYPE_PERMISSIONS . pack("C", $_[0]) }

my @txs;
# A token created from its own coins with the given outputs
sub create_token {
    my $coinbase = send_tx(0, undef);
    my $create = send_tokens_tx(undef, [ @_ ], [ $coinbase->out->[0] ]);
    push @txs, $coinbase, $create;
    return $create;
}
# A transaction of the token which spends the given outputs
sub token_tx {
    my ($create, $inputs, @data) = @_;
    my $tx = send_tokens_tx($create->hash, [ @data ], $inputs);
    push @txs, $tx;
    return $tx;
}

send_block(0, "a0", undef, 50, send_tx());

my %expect; # by name: [ token hash, total_supply, mint_allowed, clawback_allowed ]

# No permissions: the supply is the created amount, the burned tokens are not subtracted
my $fixed = create_token(transfer(700), transfer(300));
ok($fixed, "fixed token created");
ok(token_tx($fixed, [ $fixed->out->[0] ], transfer(100)), "tokens burned");
$expect{"no permissions"} = [ $fixed->hash, 1000, 0, 0 ];

# The permissions of the creating transaction are not spent
my $kept = create_token(permissions(MINT | CLAWBACK), transfer(1000));
ok($kept, "token with permissions created");
$expect{"unspent permissions"} = [ $kept->hash, 1000, 1, 1 ];

# The mint permission is spent by a mint which keeps it
my $minted = create_token(permissions(MINT), transfer(1000));
ok(token_tx($minted, [ $minted->out->[0] ], permissions(MINT), transfer(500)), "minted");
$expect{"minted, the permission kept"} = [ $minted->hash, 1500, 1, 0 ];

# The mint permission is lost by the last mint, the clawback permission stays
my $lost = create_token(permissions(MINT | CLAWBACK), transfer(1000));
ok(token_tx($lost, [ $lost->out->[0] ], permissions(CLAWBACK), transfer(200)), "minted and the mint permission dropped");
$expect{"mint permission lost"} = [ $lost->hash, 1200, 0, 1 ];

# The permission is spent by a transaction which is not of the token
my $spent = create_token(permissions(MINT), transfer(10));
my $spend = send_tx(0, $spent);
ok($spend, "permission spent by a coins transaction");
push @txs, $spend;
$expect{"permission spent as coins"} = [ $spent->hash, 10, 0, 0 ];

# The permission is split into two outputs; one of them mints and is lost
my $split = create_token(permissions(MINT), transfer(1));
my $split_tx = token_tx($split, [ $split->out->[0] ], permissions(MINT), permissions(MINT));
ok($split_tx, "permission split");
ok(token_tx($split, [ $split_tx->out->[0] ], transfer(5)), "minted by the first part");
$expect{"split, one part unspent"} = [ $split->hash, 6, 1, 0 ];

# The same, both parts are lost
my $split2 = create_token(permissions(MINT), transfer(1));
my $split2_tx = token_tx($split2, [ $split2->out->[0] ], permissions(MINT), permissions(MINT));
ok(token_tx($split2, [ $split2_tx->out->[0] ], transfer(5)), "minted by the first part");
ok(token_tx($split2, [ $split2_tx->out->[1] ], transfer(7)), "minted by the second part");
$expect{"split, both parts lost"} = [ $split2->hash, 13, 0, 0 ];

# More mints than followed: the first ones are counted, the permission is reported as present
# even if it is lost by the last one
my $long = create_token(permissions(MINT), transfer(100));
my $prev = $long;
foreach my $n (1 .. $MAX_TXS + 2) {
    $prev = token_tx($long, [ $prev->out->[0] ], $n <= $MAX_TXS + 1 ? permissions(MINT) : (), transfer(10));
    ok($prev, "mint $n");
}
$expect{"more mints than followed"} = [ $long->hash, 100 + 10 * $MAX_TXS, 1, 0 ];

# As many mints as followed, the last one loses the permission: all of them are counted
my $exact = create_token(permissions(MINT), transfer(100));
$prev = $exact;
foreach my $n (1 .. $MAX_TXS) {
    $prev = token_tx($exact, [ $prev->out->[0] ], $n < $MAX_TXS ? permissions(MINT) : (), transfer(10));
    ok($prev, "mint $n");
}
$expect{"as many mints as followed"} = [ $exact->hash, 100 + 10 * $MAX_TXS, 0, 0 ];

# A token in the mempool
my $unconfirmed_txs = @txs;
my $mempool = create_token(permissions(MINT), transfer(42));
ok($mempool, "token in the mempool");
my @mempool_txs = splice(@txs, $unconfirmed_txs);

sub check {
    my ($where) = @_;
    foreach my $name (sort keys %expect) {
        my ($hash, $supply, $mint, $clawback) = @{$expect{$name}};
        my $info = get_tokens_info($hash);
        is_deeply(
            [ $info->{total_supply}, $info->{mint_allowed} ? 1 : 0, $info->{clawback_allowed} ? 1 : 0 ],
            [ $supply, $mint, $clawback ],
            "$where: $name");
    }
}

ok(send_block(1, "a1", "a0", 100, @txs), "block with the tokens");
check("in memory");
my $info = get_tokens_info($mempool->hash);
is_deeply([ $info->{total_supply}, $info->{mint_allowed} ? 1 : 0 ], [ 42, 1 ], "mempool token");

# Drop our references: the transactions are loaded from the database then
undef $_ foreach $fixed, $kept, $minted, $lost, $spent, $spend, $split, $split_tx, $split2, $split2_tx, $long, $exact, $prev;
@txs = ();
foreach my $height (2 .. 9) {
    ok(send_block($height, "a$height", "a" . ($height-1), 100 + $height*50, send_tx(0, undef)), "block $height");
}
QBitcoin::Block->store_blocks();
QBitcoin::Block->cleanup_old_blocks();
ok(QBitcoin::Block->max_db_height >= 1, "token transactions are stored");
ok(!QBitcoin::Transaction->get($expect{"no permissions"}->[0]), "token transaction is not in memory");
check("stored");

done_testing();
