#! /usr/bin/env perl
use warnings;
use strict;

# A signature in a siglist is any string its sender likes: empty, the sighash byte alone, the sighash and
# the algorithm bytes without the signature itself, a signature cut at any byte or with bytes added.
# Each of them is just not valid for the key: it is rejected by its length before anything is read from it,
# so the check gives no perl warnings and its result does not depend on what the memory has after the string.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use QBitcoin::Test::ORM;
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::Crypto qw(hash256 generate_keypair);
use QBitcoin::Script qw(script_eval op_pushdata);
use QBitcoin::Script::OpCodes qw(:OPCODES);
use QBitcoin::TXO;
use QBitcoin::Transaction;

$config->{regtest} = 1;

my @warnings;
local $SIG{__WARN__} = sub { push @warnings, @_ };

my $coin = QBitcoin::TXO->new_txo({ tx_in => "\x11" x 32, num => 0, value => 1000, scripthash => hash256("coin") });
my $tx = QBitcoin::Transaction->new(
    in      => [ { txo => $coin, siglist => [] } ],
    out     => [ QBitcoin::TXO->new_txo({ value => 100, scripthash => hash256("address") }) ],
    fee     => 0,
    tx_type => TX_TYPE_STANDARD,
    hash    => hash256("transaction"),
);
my $sign_hash = $tx->sign_hash(0, SIGHASH_ALL);

sub scripts {
    my ($pubkey) = @_;
    return (
        "checksig"       => op_pushdata($pubkey) . OP_CHECKSIG,
        "checksigverify" => op_pushdata($pubkey) . OP_CHECKSIGVERIFY . OP_1,
        "checkmultisig"  => OP_1 . op_pushdata($pubkey) . OP_1 . OP_CHECKMULTISIG,
        "checksigadd"    => op_pushdata("\x00") . op_pushdata($pubkey) . OP_CHECKSIGADD,
    );
}

# The names of the scripts which the signature spends
sub spends {
    my ($signature, $pubkey) = @_;
    my %script = scripts($pubkey);
    return join(" ", grep { script_eval([ $signature ], $script{$_}, $tx, 0) } sort keys %script);
}

my $all = join(" ", sort { $a cmp $b } keys %{{ scripts("") }});

foreach my $algo (sort { $a <=> $b } keys %{&CRYPT_ALGO_NAMES}) {
    my $name = CRYPT_ALGO_NAMES->{$algo};
    my $keypair = generate_keypair($algo);
    my $pubkey = $keypair->pubkey_by_privkey;
    my $signature = pack("CC", SIGHASH_ALL, $algo) . $keypair->signature($sign_hash);
    is(spends($signature, $pubkey), $all, "$name: the signature is valid");
    # Each cut of the signature: all of them for the short ones, the first bytes and the last ones for the long
    my @cut = length($signature) <= 80 ? (0 .. length($signature) - 1) : (0 .. 70, length($signature) - 2, length($signature) - 1);
    @warnings = ();
    my @spent = grep { spends(substr($signature, 0, $_), $pubkey) ne "" } @cut;
    is("@spent", "", "$name: the signature cut to any length is not valid");
    is("@warnings", "", "$name: no warnings for a signature of any length");
}

# A key of no known algorithm is a key of some future one, the signature for it is not checked. A signature
# without the algorithm byte is the same for such a key as a signature of an unknown algorithm, but an empty
# signature is no signature for any key
{
    my $pubkey = "\x77" x 40;
    @warnings = ();
    is(spends("", $pubkey), "", "empty signature is not valid for a key of an unknown algorithm");
    is(spends(pack("C", SIGHASH_ALL), $pubkey), spends(pack("CC", SIGHASH_ALL, 0xfe), $pubkey),
        "signature without the algorithm byte is checked as a signature of an unknown algorithm");
    is("@warnings", "", "no warnings for a signature without the algorithm");
}

done_testing();
