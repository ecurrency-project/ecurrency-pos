#! /usr/bin/env perl
use warnings;
use strict;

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
use QBitcoin::Test::Send qw(send_block send_tx send_raw_tx $connection $last_tx);
use QBitcoin::Config;
use QBitcoin::Address qw(address_by_hash scripthash_by_address wallet_import_format addresses_by_pubkey);
use QBitcoin::Protocol;
use QBitcoin::Block;
use QBitcoin::TXO;
use QBitcoin::Transaction;
use QBitcoin::ProtocolState qw(blockchain_synced);
use QBitcoin::Script::OpCodes qw(:OPCODES);
use QBitcoin::Script qw(op_pushdata);
use QBitcoin::Crypto qw(hash160 generate_keypair);
use QBitcoin::MyAddress;
use QBitcoin::Utils qw(tokens_balance);
use Bitcoin::Serialized;

#$config->{debug} = 1;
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

# Minimal RPC handler for testing cmd_* without the HTTP layer
{
    package TestRPC;
    use warnings;
    use strict;
    use QBitcoin::Accessors qw(mk_accessors);
    use Role::Tiny::With;
    with 'QBitcoin::RPC::Commands';
    mk_accessors(qw(cmd args _rpc_result _rpc_error));
    sub new { bless {}, shift }
    sub response_ok    { $_[0]->_rpc_result($_[1]); 0 }
    sub response_error { $_[0]->_rpc_error($_[1]); -1 }
}

sub rpc {
    my ($cmd, $args) = @_;
    my $rpc = TestRPC->new;
    $rpc->cmd($cmd);
    $rpc->args($args);
    my $func = "cmd_$cmd";
    $rpc->$func;
    return $rpc;
}

# A script spent with an empty siglist, as the scripts of QBitcoin::Test::MakeTx
sub script_nosig {
    my ($n) = @_;
    my $script = op_pushdata(pack("v", 10000 + $n)) . OP_DROP . OP_1;
    $SCRIPT{hash160($script)} = $script;
    return hash160($script);
}

# A script spent with one element in its siglist: an input of a clawback without signatures is a clawed back one
sub script_sig {
    my ($n) = @_;
    my $script = OP_DROP . op_pushdata(pack("v", 20000 + $n)) . OP_DROP . OP_1;
    $SCRIPT{hash160($script)} = $script;
    return hash160($script);
}
my $SIG = [ "\x01" ];

sub transfer    { TOKEN_TXO_TYPE_TRANSFER . pack("Q<", $_[0]) }
sub permissions { TOKEN_TXO_TYPE_PERMISSIONS . pack("C", $_[0]) }

# inputs: [ txo, siglist ] (no siglist: the input is not spent by its script); outputs: [ scripthash, value, data ]
sub tokens_tx {
    my ($tx_type, $token_hash, $inputs, $outputs) = @_;
    my @in;
    foreach my $input (@$inputs) {
        my ($txo, $siglist) = @$input;
        $txo->{redeem_script} = ($SCRIPT{$txo->scripthash} // die "Unknown redeem script\n") if $siglist;
        push @in, { txo => $txo, siglist => $siglist // [] };
    }
    my $tx = QBitcoin::Transaction->new(
        in         => \@in,
        out        => [ map { QBitcoin::TXO->new_txo(scripthash => $_->[0], value => $_->[1], data => $_->[2] // "", num => 0) } @$outputs ],
        fee        => 0,
        tx_type    => $tx_type,
        token_hash => $token_hash,
    );
    $tx->calculate_hash;
    my $num = 0;
    foreach my $out (@{$tx->out}) {
        $out->tx_in = $tx->hash;
        $out->num = $num++;
        $out->token_hash = $token_hash || $tx->hash;
    }
    return $tx;
}

sub clawback {
    my ($token_tx, $inputs, $outputs) = @_;
    return tokens_tx(TX_TYPE_TOKENS_CLAWBACK, $token_tx->hash, $inputs, $outputs);
}

# height, hash, prev_hash, weight, $tx
send_block(0, "a0", undef, 50, send_tx());
send_block(1, "a1", "a0", 100, send_tx());
my $coins1 = $last_tx;
send_block(2, "a2", "a1", 150, send_tx(0, undef));
my $coins2 = $last_tx;

my ($issuer, $escrow) = map { script_sig($_) } 1, 2;
my ($owner1, $owner2) = map { script_nosig($_) } 1, 2;
my $all = TOKEN_PERMISSION_MINT | TOKEN_PERMISSION_CLAWBACK;

# The token with the clawback permission. Outputs:
# 0: the permissions of the issuer; 1: 1000 tokens of owner1 with 30 coins; 2: 500 tokens of owner2 without coins;
# 3: the mint permission of owner2; 4: coins of owner1 without tokens; 5: the rest of the coins to the issuer
my $coins1_value = $coins1->out->[0]->value;
my $token = tokens_tx(TX_TYPE_TOKENS, "", [ [ $coins1->out->[0], [] ] ], [
    [ $issuer, 10, permissions($all) ],
    [ $owner1, 30, transfer(1000) ],
    [ $owner2, 0,  transfer(500) ],
    [ $owner2, 0,  permissions(TOKEN_PERMISSION_MINT) ],
    [ $owner1, 20, "" ],
    [ $issuer, $coins1_value - 60, "" ],
]);
ok(send_raw_tx($token), "Token with the clawback permission created");

# The token without the clawback permission
my $token2 = tokens_tx(TX_TYPE_TOKENS, "", [ [ $coins2->out->[0], [] ] ], [
    [ $issuer, $coins2->out->[0]->value - 5, permissions(TOKEN_PERMISSION_MINT) ],
    [ $owner1, 5, transfer(100) ],
]);
ok(send_raw_tx($token2), "Token without the clawback permission created");

my @permission = ( $token->out->[0], $SIG );
my @return_issuer = ( [ $issuer, 10, permissions($all) ] );

sub rejected {
    my ($tx, $reason, $name) = @_;
    like($tx->clawback_error // "", $reason, "$name: the reason");
    ok(!send_raw_tx($tx), "$name: rejected");
}

# The permission is only of a token created with it
my $no_permission = clawback($token2, [ [ $token2->out->[0], $SIG ], [ $token2->out->[1] ] ], [
    [ $issuer, $token2->out->[0]->value, permissions(TOKEN_PERMISSION_MINT) ],
    [ $owner1, 5, "" ],
    [ $escrow, 0, transfer(100) ],
]);
rejected($no_permission, qr/no clawback permission/, "Token without the permission");
my $gain = tokens_tx(TX_TYPE_TOKENS, $token2->hash, [ [ $token2->out->[0], $SIG ] ], [
    [ $issuer, $token2->out->[0]->value, permissions($all) ],
]);
ok(!send_raw_tx($gain), "The clawback permission can not be gained");

# Only the tokens are clawed back
rejected(clawback($token, [ \@permission, [ $token->out->[3] ] ], [ @return_issuer ]),
    qr/is not a transfer of the token/, "Clawback of a permission");
rejected(clawback($token, [ \@permission, [ $token->out->[4] ] ], [ @return_issuer, [ $owner1, 20, "" ] ]),
    qr/is not a transfer of the token/, "Clawback of coins without tokens");
rejected(clawback($token, [ \@permission, [ $token2->out->[1] ] ], [ @return_issuer, [ $owner1, 5, "" ] ]),
    qr/is not a transfer of the token/, "Clawback of another token");
rejected(clawback($token, [ \@permission, [ $coins2->out->[0] ] ], [ @return_issuer, [ $coins2->out->[0]->scripthash, $coins2->out->[0]->value, "" ] ]),
    qr/is not a transfer of the token/, "Clawback of a standard output");

# The coins of a clawed back output return to its scripthash
rejected(clawback($token, [ \@permission, [ $token->out->[1] ] ], [ [ $issuer, 40, permissions($all) ], [ $escrow, 0, transfer(1000) ] ]),
    qr/^30 is not returned/, "Coins taken with the tokens");
rejected(clawback($token, [ \@permission, [ $token->out->[1] ] ], [ @return_issuer, [ $owner2, 30, "" ], [ $escrow, 0, transfer(1000) ] ]),
    qr/^30 is not returned/, "Coins returned to another scripthash");
rejected(clawback($token, [ \@permission, [ $token->out->[1] ] ], [ @return_issuer, [ $owner1, 29, "" ], [ $escrow, 1, transfer(1000) ] ]),
    qr/^1 is not returned/, "Coins returned in part");

# The form of the transaction
rejected(clawback($token, [ \@permission ], [ @return_issuer ]), qr/no clawed back inputs/, "No clawed back inputs");
rejected(tokens_tx(TX_TYPE_TOKENS_CLAWBACK, "", [ \@permission, [ $token->out->[1] ] ], [ @return_issuer, [ $owner1, 30, "" ] ]),
    qr/no token/, "Clawback without a token");

# A part of the tokens stays with the coins in one output
my $partial = clawback($token, [ \@permission, [ $token->out->[1] ] ], [
    @return_issuer,
    [ $owner1, 30, transfer(400) ],
    [ $escrow, 0,  transfer(600) ],
]);
is($partial->clawback_error, undef, "Clawback of a part of the tokens: no error");

# The serialized form: a clawed back input has no redeem script, and an input with signatures has it
{
    my $serialize = sub {
        my ($tx, %script) = @_; # the redeem script by the number of the input
        my $data = pack("c", delete($script{tx_type}) // $tx->tx_type) . varstr($tx->token_hash) . varint(scalar @{$tx->in});
        foreach my $num (0 .. $#{$tx->in}) {
            my $in = $tx->in->[$num];
            $data .= $in->{txo}->tx_in . varint($in->{txo}->num) . QBitcoin::Transaction::serialize_siglist($in->{siglist}) . varstr($script{$num});
        }
        $data .= varint(scalar @{$tx->out}) . join("", map { QBitcoin::Transaction::serialize_output($_) } @{$tx->out});
        return $data;
    };
    my %script = map { $_ => @{$partial->in->[$_]->{siglist}} ? $SCRIPT{$partial->in->[$_]->{txo}->scripthash} : "" } 0 .. $#{$partial->in};
    is($serialize->($partial, %script), $partial->serialize, "Serialized without the script of the clawed back input");
    my ($clawed) = grep { !@{$partial->in->[$_]->{siglist}} } 0 .. $#{$partial->in};
    my ($signed) = grep {  @{$partial->in->[$_]->{siglist}} } 0 .. $#{$partial->in};
    my $accepted = sub {
        my ($data) = @_;
        $connection->protocol->command("tx");
        $connection->protocol->cmd_tx($data . "\x00"x16);
        return QBitcoin::Transaction->get(QBitcoin::Transaction::tx_data_hash($data));
    };
    ok(!$accepted->($serialize->($partial, %script, $clawed => $SCRIPT{$owner1})), "Clawed back input with its redeem script rejected");
    ok(!$accepted->($serialize->($partial, %script, $signed => "")), "Input with signatures and without its redeem script rejected");
    ok(!$accepted->($serialize->($partial, %script, tx_type => TX_TYPE_TOKENS)), "Tokens transaction with an input without its script rejected");
    ok($accepted->($serialize->($partial, %script)), "Clawback of a part of the tokens");
}

is(tokens_balance(address_by_hash($owner1), $token->hash, 0), 400, "The owner keeps the rest of the tokens");
is(tokens_balance(address_by_hash($escrow), $token->hash, 0), 600, "The tokens are clawed back");

# The permission goes on with the transaction; an output without coins returns nothing
my $full = clawback($token, [ [ $partial->out->[0], $SIG ], [ $token->out->[2] ] ], [
    @return_issuer,
    [ $escrow, 0, transfer(500) ],
]);
ok(send_raw_tx($full), "Clawback of an output without coins");
is(tokens_balance(address_by_hash($owner2), $token->hash, 0), 0, "All the tokens of the output are clawed back");
is(tokens_balance(address_by_hash($escrow), $token->hash, 0), 1100, "The tokens of both clawbacks");

# The owner spends the rest by the script as before
my $spend = tokens_tx(TX_TYPE_TOKENS, $token->hash, [ [ $partial->out->[1], [] ] ], [ [ $owner2, 30, transfer(400) ] ]);
ok(send_raw_tx($spend), "The rest of the tokens is spent by its owner");
my @confirm = ($token, $token2, $partial, $full, $spend);

# The RPC way: createrawtransaction with the clawback flag, signrawtransactionwithkey signs the inputs
# of the given keys and leaves the other ones as the clawed back
{
    my $pk = generate_keypair(CRYPT_ALGO_ECDSA);
    my ($key_address) = addresses_by_pubkey($pk->pubkey_by_privkey, CRYPT_ALGO_ECDSA);
    my $wif = wallet_import_format($pk->pk_serialize);
    my $to_key = tokens_tx(TX_TYPE_TOKENS, $token->hash, [ [ $full->out->[0], $SIG ] ], [
        [ scripthash_by_address($key_address), 10, permissions($all) ],
    ]);
    ok(send_raw_tx($to_key), "The permissions sent to an address of a key");
    my @inputs = map { { txid => unpack("H*", $_->tx_in), vout => $_->num } } $to_key->out->[0], $spend->out->[0];
    my $token_id = unpack("H*", $token->hash);
    my @outputs = (
        { $key_address => 10, token_id => $token_id, token_permissions => [ "mint", "clawback" ] },
        { address_by_hash($escrow) => 0, token_id => $token_id, token_amount => 400 },
    );
    my @return = ( { address_by_hash($owner2) => 30 } );

    my $raw = rpc("createrawtransaction", [ \@inputs, [ @outputs, @return ] ]);
    my $signed = rpc("signrawtransactionwithkey", [ $raw->_rpc_result, [ $wif ] ]);
    ok(!$signed->_rpc_result->{complete}, "A tokens transaction needs the key of each input");

    $raw = rpc("createrawtransaction", [ \@inputs, \@outputs, 1 ]);
    is(unpack("c", pack("H2", $raw->_rpc_result)), TX_TYPE_TOKENS_CLAWBACK, "The raw transaction is a clawback");
    $signed = rpc("signrawtransactionwithkey", [ $raw->_rpc_result, [ $wif ] ]);
    like($signed->_rpc_error // "", qr/^Clawback check failed: 30 is not returned/, "A clawback which does not return the coins is not signed");

    $raw = rpc("createrawtransaction", [ \@inputs, [ @outputs, @return ], 1 ]);
    $signed = rpc("signrawtransactionwithkey", [ $raw->_rpc_result, [ $wif ] ]);
    ok($signed->_rpc_result && $signed->_rpc_result->{complete}, "Clawback signed with the key of the permission only")
        or diag($signed->_rpc_error);
    $connection->protocol->command("tx");
    is($connection->protocol->cmd_tx(pack("H*", $signed->_rpc_result->{hex}) . "\x00"x16), 0, "The signed clawback is accepted");
    my $by_rpc = QBitcoin::Transaction->get_by_hash(pack("H*", $signed->_rpc_result->{hash}));
    ok($by_rpc && $by_rpc->is_clawback, "The signed clawback is in the mempool");
    is(tokens_balance(address_by_hash($owner2), $token->hash, 0), 0, "The tokens are clawed back by the signed transaction");
    is(tokens_balance(address_by_hash($escrow), $token->hash, 0), 1500, "The tokens of three clawbacks");
    push @confirm, $to_key, $by_rpc;
}

# Confirmed, stored and loaded back
ok(send_block(3, "a3", "a2", 200, @confirm), "Clawbacks confirmed");
send_block($_, "a$_", "a" . ($_ - 1), 50 + $_ * 50, send_tx(0, undef)) foreach 4 .. 10;
QBitcoin::Block->store_blocks();
QBitcoin::Block->cleanup_old_blocks();
ok(QBitcoin::Block->min_incore_height > 3, "Clawbacks stored in the database");
is(tokens_balance(address_by_hash($escrow), $token->hash, 0), 1500, "The balance of the escrow by the database");
is(tokens_balance(address_by_hash($owner1), $token->hash, 0), 0, "The balance of the first owner by the database");
is(tokens_balance(address_by_hash($owner2), $token->hash, 0), 0, "The balance of the second owner by the database");
foreach my $tx ($partial, $full, $confirm[-1]) {
    my $stored = QBitcoin::Transaction->get_by_hash($tx->hash);
    ok($stored && $stored->is_clawback, "Clawback loaded from the database");
    is($stored && $stored->serialize, $tx->serialize, "The loaded clawback is serialized the same way");
}

done_testing();
