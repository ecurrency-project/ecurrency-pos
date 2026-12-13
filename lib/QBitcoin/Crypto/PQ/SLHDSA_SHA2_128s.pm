package QBitcoin::Crypto::PQ::SLHDSA_SHA2_128s;
use warnings;
use strict;

# SLH-DSA-SHA2-128s (FIPS 205), the pure variant with an empty context string

use Crypt::Liboqs::Sign qw(slh_dsa_pure_sha2_128s_keypair slh_dsa_pure_sha2_128s_sign slh_dsa_pure_sha2_128s_verify);
use Crypt::PRNG qw(random_bytes);
use QBitcoin::Const;

use constant PRIVATE_KEY_LENGTH => 64; # SK.seed, SK.prf, PK.seed, PK.root: the last two are the public key
use constant RAW_PUBKEY_LENGTH  => 32;
# The raw public key is as long as a schnorr one, and the algorithm is chosen by the signature,
# so the key itself names its algorithm by the first byte: no other algorithm accepts such a key
use constant PUBKEY_PREFIX      => chr(CRYPT_ALGO_SLHDSA);
use constant PUBLIC_KEY_LENGTH  => length(PUBKEY_PREFIX) + RAW_PUBKEY_LENGTH;

sub generate_keypair {
    my $class = shift;
    my ($pk, $sk) = slh_dsa_pure_sha2_128s_keypair();
    return $class->new($sk);
}

sub verify_signature {
    my $class = shift;
    my ($data, $signature, $pubkey) = @_;
    $class->is_valid_pubkey($pubkey)
        or return 0;
    return slh_dsa_pure_sha2_128s_verify($signature, $data, substr($pubkey, length(PUBKEY_PREFIX)));
}

sub signature {
    my $self = shift;
    my ($data) = @_;
    return slh_dsa_pure_sha2_128s_sign($data, $self->[0]);
}

sub new {
    my $class = shift;
    my ($private_key) = @_;
    return bless [ $private_key ], $class;
}

sub pk_serialize {
    my $self = shift;
    return $self->[0];
}

sub pubkey_by_privkey {
    my $self = shift;
    return PUBKEY_PREFIX . substr($self->[0], -RAW_PUBKEY_LENGTH);
}

sub is_valid_pk {
    my $class = shift;
    my ($private_key) = @_;
    return length($private_key) == PRIVATE_KEY_LENGTH;
}

sub is_valid_pubkey {
    my $class = shift;
    my ($public_key) = @_;
    return length($public_key) == PUBLIC_KEY_LENGTH && substr($public_key, 0, length(PUBKEY_PREFIX)) eq PUBKEY_PREFIX;
}

sub import_private_key {
    my $class = shift;
    my ($pk, $algo) = @_;
    $class->is_valid_pk($pk)
        or return undef;
    my $self = $class->new($pk);
    # The public key is a part of the private one, but its root is not checked against the seeds there;
    # prove they match by a sign/verify roundtrip
    my $message = random_bytes(32);
    my $signature = eval { $self->signature($message) }
        or die "Invalid slhdsa private key\n";
    $class->verify_signature($message, $signature, $self->pubkey_by_privkey)
        or die "SLH-DSA private key does not match its public key\n";
    return $self;
}

1;
