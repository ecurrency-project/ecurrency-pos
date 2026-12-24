#! /usr/bin/env perl
use warnings;
use strict;

use FindBin '$Bin';
use lib "$Bin/../lib";

use Test::More;
use Test::MockModule;

use QBitcoin::Config;
use QBitcoin::Const;
use QBitcoin::Script::OpCodes qw(:OPCODES);
use QBitcoin::Script qw(script_eval op_pushdata);
use QBitcoin::Crypto qw(signature hash256 generate_keypair pk_import check_sig);
use QBitcoin::Address qw(wallet_import_format wif_to_pk address_by_pubkey addresses_by_pubkey);
use QBitcoin::MyAddress;

# Test 1: Generate Schnorr keypair and check pubkey is 32 bytes (x-only, BIP-340)
my $pk = generate_keypair(CRYPT_ALGO_SCHNORR);
my $pubkey = $pk->pubkey_by_privkey;
is(length($pubkey), 32, "schnorr pubkey is 32 bytes (x-only)");

# Test 2: ECDSA pubkey remains 33 bytes
my $pk_ecdsa = generate_keypair(CRYPT_ALGO_ECDSA);
my $pubkey_ecdsa = $pk_ecdsa->pubkey_by_privkey;
is(length($pubkey_ecdsa), 33, "ecdsa pubkey is 33 bytes (compressed)");

# Test 3: Schnorr pubkey is valid
ok(QBitcoin::Crypto::Schnorr::secp256k1->is_valid_pubkey($pubkey), "schnorr pubkey passes validation");

# Test 4: ECDSA pubkey is not valid as Schnorr
ok(!QBitcoin::Crypto::Schnorr::secp256k1->is_valid_pubkey($pubkey_ecdsa), "ecdsa pubkey fails schnorr validation");

# Test 5: Schnorr signature is 64 bytes (BIP-340)
my $sign_data = "\x55\xaa" x 700;
my $raw_sig = $pk->signature(hash256($sign_data));
is(length($raw_sig), 64, "schnorr raw signature is 64 bytes");

# Test 6: Verify Schnorr signature via check_sig
my $algo_sig = pack("C", CRYPT_ALGO_SCHNORR) . $raw_sig;
ok(check_sig($sign_data, $algo_sig, $pubkey), "schnorr signature verification via check_sig");

# Test 7: Schnorr signature fails with wrong pubkey
my $pk2 = generate_keypair(CRYPT_ALGO_SCHNORR);
ok(!check_sig($sign_data, $algo_sig, $pk2->pubkey_by_privkey), "schnorr signature fails with wrong pubkey");

# Test 8: Schnorr signature fails with wrong data
ok(!check_sig("wrong data" x 100, $algo_sig, $pubkey), "schnorr signature fails with wrong data");

# Test 9: Private key serialize/import roundtrip
my $serialized = $pk->pk_serialize;
is(length($serialized), 32, "schnorr private key is 32 bytes");
my $pk_reimported = pk_import($serialized, CRYPT_ALGO_SCHNORR);
is($pk_reimported->pubkey_by_privkey, $pubkey, "schnorr key roundtrip preserves pubkey");

# Test 10: WIF roundtrip
my $wif = wallet_import_format($serialized);
my $raw_pk = wif_to_pk($wif);
is($raw_pk, $serialized, "WIF roundtrip preserves private key");

# Test 11: Schnorr address differs from ECDSA address (different pubkey format)
my $schnorr_addr = address_by_pubkey($pubkey, CRYPT_ALGO_SCHNORR);
my $pk_ecdsa_from_same = pk_import($serialized, CRYPT_ALGO_ECDSA);
my $ecdsa_addr = address_by_pubkey($pk_ecdsa_from_same->pubkey_by_privkey, CRYPT_ALGO_ECDSA);
isnt($schnorr_addr, $ecdsa_addr, "schnorr and ecdsa addresses differ for same private key");

# Test 12: Key normalization - compressed prefix is always \x02 (even y)
foreach my $i (1..20) {
    my $kp = generate_keypair(CRYPT_ALGO_SCHNORR);
    my $compressed = $kp->pk->export_key_raw('public_compressed');
    is(substr($compressed, 0, 1), "\x02", "keypair $i: normalized to even y (\\x02 prefix)");
}

# Test 13: Import normalization - even after importing a key that had odd y
{
    # Generate an ECDSA key (no normalization), find one with odd y
    my $odd_key;
    foreach (1..100) {
        my $kp = Crypt::PK::ECC::Schnorr->new;
        $kp->generate_key('secp256k1');
        if (substr($kp->export_key_raw('public_compressed'), 0, 1) eq "\x03") {
            $odd_key = $kp->export_key_raw('private');
            last;
        }
    }
    if ($odd_key) {
        my $imported = pk_import($odd_key, CRYPT_ALGO_SCHNORR);
        my $compressed = $imported->pk->export_key_raw('public_compressed');
        is(substr($compressed, 0, 1), "\x02", "imported odd-y key normalized to even y");
        # Verify sign/verify still works
        my $sig = $imported->signature(hash256("test"));
        my $full_sig = pack("C", CRYPT_ALGO_SCHNORR) . $sig;
        ok(check_sig("test", $full_sig, $imported->pubkey_by_privkey), "sign/verify works after normalization");
    }
    else {
        fail("could not generate odd-y key for normalization test");
    }
}

# Test 14: Script execution with Schnorr (OP_CHECKSIG)
my $myaddr = QBitcoin::MyAddress->new(
    private_key => $wif,
    algo        => CRYPT_ALGO_SCHNORR,
);
is(length($myaddr->pubkey), 32, "MyAddress with schnorr algo returns 32-byte pubkey");
my $redeem_script = OP_DUP . OP_HASH256 . op_pushdata(hash256($myaddr->pubkey)) . OP_EQUALVERIFY . OP_CHECKSIG;
my $sig_full = signature($sign_data, $myaddr, CRYPT_ALGO_SCHNORR, SIGHASH_ALL);
my $siglist = [ $sig_full, $myaddr->pubkey ];
my $tx = TestTx->new(sign_data => $sign_data);
my $res = script_eval($siglist, $redeem_script, $tx, 0);
ok($res, "schnorr checksig via script_eval");

# Test 15: Script execution fails with wrong key
my $myaddr2 = QBitcoin::MyAddress->new(
    private_key => wallet_import_format($pk2->pk_serialize),
    algo        => CRYPT_ALGO_SCHNORR,
);
my $siglist2 = [ $sig_full, $myaddr2->pubkey ];
$res = script_eval($siglist2, $redeem_script, $tx, 0);
ok(!$res, "schnorr checksig fails with wrong pubkey");

# Test 16: Multiple keypairs sign/verify
foreach my $i (1..10) {
    my $kp = generate_keypair(CRYPT_ALGO_SCHNORR);
    my $pub = $kp->pubkey_by_privkey;
    is(length($pub), 32, "keypair $i: pubkey is 32 bytes");
    my $sig = $kp->signature(hash256("test message $i"));
    my $full_sig = pack("C", CRYPT_ALGO_SCHNORR) . $sig;
    ok(check_sig("test message $i", $full_sig, $pub), "keypair $i: sign/verify works");
}

# Test 17: ECDSA signature is not accepted for a schnorr key.
# The x-only public key has the length of a private key, and the ECC library takes a raw key of this
# length for a private one: the signature would be checked against the public key of such a "private key",
# so anyone who has seen the public key of the owner could sign for them
my $forger = QBitcoin::MyAddress->new(
    private_key => wallet_import_format($myaddr->pubkey), # public key of the owner as an ECDSA private key
    algo        => CRYPT_ALGO_ECDSA,
);
my $forged_sig = signature($sign_data, $forger, CRYPT_ALGO_ECDSA, SIGHASH_ALL);
ok(!check_sig($sign_data, substr($forged_sig, 1), $myaddr->pubkey), "ecdsa signature by the schnorr pubkey as a private key is rejected");
ok(!eval { QBitcoin::Crypto::ECDSA::secp256k1->verify_signature(hash256($sign_data), substr($forged_sig, 2), $myaddr->pubkey) },
    "schnorr pubkey is not a key for ecdsa verification");
ok(!script_eval([ $forged_sig, $myaddr->pubkey ], $redeem_script, $tx, 0), "forged ecdsa signature fails checksig for the schnorr key");
my $multisig = OP_1 . op_pushdata($myaddr->pubkey) . OP_1 . OP_CHECKMULTISIG;
ok(script_eval([ $sig_full ], $multisig, $tx, 0), "schnorr checkmultisig");
ok(!script_eval([ $forged_sig ], $multisig, $tx, 0), "forged ecdsa signature fails checkmultisig for the schnorr key");
my $sigadd = op_pushdata("\x00") . op_pushdata($myaddr->pubkey) . OP_CHECKSIGADD;
ok(script_eval([ $sig_full ], $sigadd, $tx, 0), "schnorr checksigadd");
ok(!script_eval([ $forged_sig ], $sigadd, $tx, 0), "forged ecdsa signature fails checksigadd for the schnorr key");

# Test 18: The same with a 31-byte string as a schnorr key: with the prefix of the even y it has the length
# of a private key. It is not a key of any algorithm, but it is not a schnorr key either
my $short_key = substr($myaddr->pubkey, 1);
my $short_sig = pk_import("\x02" . $short_key, CRYPT_ALGO_SCHNORR)->signature(hash256($sign_data));
ok(!check_sig($sign_data, pack("C", CRYPT_ALGO_SCHNORR) . $short_sig, $short_key), "schnorr signature by a 31-byte key with the prefix as a private key is rejected");
ok(!eval { QBitcoin::Crypto::Schnorr::secp256k1->verify_signature(hash256($sign_data), $short_sig, $short_key) },
    "31-byte string is not a key for schnorr verification");

# Test 19: The signature names its algorithm (it is chosen by the one who spends), and the key must be
# a key of this algorithm, whatever the crypto library would make of a key of another one
{
    my %pubkey = map { $_ => generate_keypair($_)->pubkey_by_privkey } keys %{&CRYPT_ALGO_NAMES};
    my @mock = map { Test::MockModule->new(QBitcoin::Crypto::_crypto_module($_)) } keys %pubkey;
    $_->mock(verify_signature => sub { 1 }) foreach @mock;
    foreach my $sig_algo (sort { $a <=> $b } keys %pubkey) {
        foreach my $key_algo (sort { $a <=> $b } keys %pubkey) {
            my $accepted = check_sig($sign_data, pack("C", $sig_algo) . "signature", $pubkey{$key_algo});
            my $name = CRYPT_ALGO_NAMES->{$key_algo} . " key for " . CRYPT_ALGO_NAMES->{$sig_algo} . " signature";
            if ($sig_algo == $key_algo) {
                ok($accepted, "$name goes to the verification");
            }
            else {
                ok(!$accepted, "$name is rejected");
            }
        }
    }
}

# Test 20: The signature is r and s of 32 bytes each, no less and no more. The schnorr library reads 64 bytes
# whatever the length is: the missing bytes of a shorter signature were the memory after it (first the zero
# byte which ends the string, so a signature with zero last byte was valid without it, then anything),
# and a longer signature was valid by its first 64 bytes
{
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    my $algo = pack("C", CRYPT_ALGO_SCHNORR);
    my ($data_zero, $sig_zero);
    foreach my $n (1 .. 10000) {
        my $data = "signed data $n";
        my $sig = $pk->signature(hash256($data));
        ($data_zero, $sig_zero) = ($data, $sig), last if substr($sig, -1) eq "\x00";
    }
    SKIP: {
        skip "no schnorr signature with zero last byte found", 2 unless $sig_zero;
        ok(check_sig($data_zero, $algo . $sig_zero, $pubkey), "schnorr signature with zero last byte is valid");
        ok(!check_sig($data_zero, $algo . substr($sig_zero, 0, -1), $pubkey), "the same signature without its last byte is not valid");
    }
    my @valid = grep { check_sig($sign_data, $algo . substr($raw_sig, 0, $_), $pubkey) } 0 .. length($raw_sig) - 1;
    is("@valid", "", "schnorr signature cut to any length is not valid");
    ok(!check_sig($sign_data, $algo_sig . "\x00", $pubkey), "schnorr signature with a byte added is not valid");
    ok(!check_sig($sign_data, $algo_sig . ("\x55" x 64), $pubkey), "schnorr signature with 64 bytes added is not valid");
    ok(!script_eval([ $sig_full . "\x00", $myaddr->pubkey ], $redeem_script, $tx, 0), "schnorr signature with a byte added fails checksig");
    is("@warnings", "", "no warnings for schnorr signatures of other lengths");
}

done_testing();

package TestTx;
use warnings;
use strict;

use QBitcoin::Accessors qw(new);
use QBitcoin::Crypto qw(hash256);
sub sign_data { $_[0]->{sign_data} };
sub sign_hash { hash256($_[0]->{sign_data}) };

1;
