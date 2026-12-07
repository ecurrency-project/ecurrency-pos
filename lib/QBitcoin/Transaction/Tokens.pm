package QBitcoin::Transaction::Tokens;
use strict;
use warnings;

use QBitcoin::Const;
use QBitcoin::Log;
use Role::Tiny;

sub token_hash_str {
    my $self = shift;
    return unpack("H*", substr($self->token_hash // "", 0, 4));
}

sub unpack_token_info {
    my ($self, $data) = @_;
    my %res;
    my $last_attr = 1;
    for (my $i = 0; $i < length($data);) {
        my $type = substr($data, $i, 1);
        my $attr = unpack("C", $type);
        if ($attr <= $last_attr) {
            Warningf("Incorrect token attribute order in transaction %s token %s", $self->hash_str, $self->token_hash_str);
            return undef;
        }
        $last_attr = $attr;
        if ($type eq TOKEN_TXO_TYPE_PERMISSIONS) {
            $i++;
            if (length($data) < $i + 1) {
                Warningf("Incorrect token permissions attribute length in transaction %s token %s", $self->hash_str, $self->token_hash_str);
                return undef;
            }
            $res{permissions} = unpack("C", substr($data, $i, 1));
            $i++;
            next;
        }
        if ($type eq TOKEN_TXO_TYPE_DECIMALS) {
            $i++;
            if (length($data) < $i + 1) {
                Warningf("Incorrect token decimal attribute length in transaction %s token %s", $self->hash_str, $self->token_hash_str);
                return undef;
            }
            my $decimal = unpack("C", substr($data, $i, 1));
            $i++;
            if ($decimal > 18) {
                Warningf("Incorrect token decimal value %u in transaction %s token %s", $decimal, $self->hash_str, $self->token_hash_str);
                return undef;
            }
            $res{decimals} = $decimal;
            next;
        }
        if ($type eq TOKEN_TXO_TYPE_SYMBOL) {
            $i++;
            my $symbol_len = unpack("C", substr($data, $i, 1));
            $i++;
            if (length($data) < $i + $symbol_len) {
                Warningf("Incorrect token symbol attribute length in transaction %s token %s", $self->hash_str, $self->token_hash_str);
                return undef;
            }
            my $symbol = substr($data, $i, $symbol_len);
            $res{symbol} = $symbol;
            $i += $symbol_len;
            next;
        }
        if ($type eq TOKEN_TXO_TYPE_NAME) {
            $i++;
            my $name_len = unpack("C", substr($data, $i, 1));
            $i++;
            if (length($data) < $i + $name_len) {
                Warningf("Incorrect token name attribute length in transaction %s token %s", $self->hash_str, $self->token_hash_str);
                return undef;
            }
            my $name = substr($data, $i, $name_len);
            $res{name} = $name;
            $i += $name_len;
            next;
        }
        last; # Ignore unknown attributes
    }
    return \%res;
}

sub token_tx {
    my $self = shift;

    return undef unless $self->is_tokens;
    return $self unless length($self->token_hash // "");
    my $token_tx = (ref $self)->get_by_hash($self->token_hash)
        or die "No such token transaction " . $self->token_hash_str . " for transaction " . $self->hash_str;
    return $token_tx;
}

sub _load_token_info {
    my $self = shift;

    my $token_tx = $self->token_tx;
    my %res;
    foreach my $out (grep { length($_->data // "") && !$_->is_token_transfer } @{$token_tx->out}) {
        my $data = $self->unpack_token_info($out->data)
            or next;
        foreach my $key (qw(decimals symbol name)) {
            $res{$key} //= $data->{$key} if defined $data->{$key};
        }
    }
    return \%res;
}

sub token_info {
    my $self = shift;
    return $self->{token_info} //= $self->_load_token_info;
}

# An input of a clawback transaction without signatures is a clawed back output: it is spent
# without its script and is serialized without it. An input with signatures is an ordinary one.
sub is_clawback_input {
    my $self = shift;
    my ($in) = @_;
    return $self->is_clawback && !@{$in->{siglist} // []};
}

sub validate_tokens_tx {
    my $self = shift;

    my $permissions = 0;
    my $in_value = 0;
    if (my $length_token_hash = length($self->token_hash // "")) {
        if ($length_token_hash != 32) {
            Warningf("Incorrect token hash length %u in transaction %s", $length_token_hash, $self->hash_str);
            return -1;
        }
        my $correct_input = 0;
        foreach my $in (grep { ($_->{txo}->token_hash // "") eq $self->token_hash && length($_->{txo}->data // "") } @{$self->in}) {
            my $txo = $in->{txo};
            my $txo_type = substr($txo->data, 0, 1);
            if ($txo_type eq TOKEN_TXO_TYPE_TRANSFER) {
                if (length($txo->data) == 9) {
                    my $transfer_value = unpack("Q<", substr($txo->data, 1, 8));
                    if ($transfer_value == 0) {
                        next;
                    }
                    $correct_input = 1;
                    if ($transfer_value > MAX_UINT64 - $in_value) {
                        Warningf("Overflow in token transfer value in transaction %s token %s", $self->hash_str, $self->token_hash_str);
                        return -1;
                    }
                    $in_value += $transfer_value;
                }
                else {
                    # Allow but ignore incorrect token transfer inputs
                    Warningf("Incorect data length for token transfer input in transaction %s token %s", $self->hash_str, $self->token_hash_str);
                }
            }
            elsif ($txo_type eq TOKEN_TXO_TYPE_PERMISSIONS) {
                if (length($txo->data) >= 2) {
                    my $in_permissions = unpack("C", substr($txo->data, 1, 1));
                    $permissions |= $in_permissions;
                    $correct_input = 1;
                }
                else {
                    Warningf("Incorect data length for token permissions input in transaction %s token %s", $self->hash_str, $self->token_hash_str);
                }
            }
        }
        if (!$correct_input) {
            Warningf("No correct token inputs for token %s in transaction %s", $self->token_hash_str, $self->hash_str);
            return -1;
        }
    }
    if ($self->is_clawback and my $error = $self->clawback_error) {
        Warningf("Incorrect clawback transaction %s of token %s: %s", $self->hash_str, $self->token_hash_str, $error);
        return -1;
    }
    my $out_value = 0;
    foreach my $out (grep { length($_->data // "") } @{$self->out}) {
        my $txo_type = substr($out->data, 0, 1);
        if ($txo_type eq TOKEN_TXO_TYPE_TRANSFER) {
            if (length($out->data) == 1+8) {
                my $transfer_value = unpack("Q<", substr($out->data, 1, 8));
                if ($transfer_value > MAX_UINT64 - $out_value) {
                    Warningf("Overflow in token transfer value in transaction %s token %s", $self->hash_str, $self->token_hash_str);
                    return -1;
                }
                $out_value += $transfer_value;
            }
            else {
                Warningf("Incorect data length for token transfer output in transaction %s token %s", $self->hash_str, $self->token_hash_str);
                return -1;
            }
        }
        else {
            # Control attributes
            my $data = $self->unpack_token_info($out->data)
                or return -1;
            if (length($self->token_hash // "")) {
                if ($data->{permissions} && ($data->{permissions} & ~$permissions)) {
                    Warningf("Attempt to gain token %s permission in transaction %s", $self->token_hash_str, $self->hash_str);
                    return -1;
                }
                if ($data->{decimals} || $data->{symbol} || $data->{name}) {
                    Warningf("Attempt to change token %s attributes in transaction %s", $self->token_hash_str, $self->hash_str);
                    return -1;
                }
            }
        }
    }
    if (length($self->token_hash // "") && $out_value > $in_value && !($permissions & TOKEN_PERMISSION_MINT)) {
        Warningf("Token transfer output value %lu exceeds input value %lu in transaction %s token %s",
            $out_value, $in_value, $self->hash_str, $self->token_hash_str);
        return -1;
    }
    return 0;
}

# TX_TYPE_TOKENS_CLAWBACK: a tokens transaction which spends transfer outputs of its token without their
# scripts, by the clawback permission of the token. The permission is an input as the mint permission is:
# it is spent by its script, and its signatures sign the whole transaction (see sign_hash).
# A token has this permission only if it is created with it (a transaction can not gain a permission),
# so the outputs of the tokens created without it are never spent this way.
# A clawed back output may have a value in the base currency, and this value is not of the token:
# the transaction returns it to the same scripthash. Any output to the scripthash returns the value,
# so a part of the tokens may stay there with it in one output.
# Returns the reason the transaction is not a valid clawback, undef if it is valid.
sub clawback_error {
    my $self = shift;

    length($self->token_hash // "") == 32
        or return "no token";
    my $permissions = 0;
    my %value; # by scripthash
    foreach my $in (@{$self->in}) {
        my $txo = $in->{txo};
        my $own_token = ($txo->token_hash // "") eq $self->token_hash;
        if (!$self->is_clawback_input($in)) {
            # The permissions are of the inputs spent by their scripts: a permission output is never clawed back
            if ($own_token && length($txo->data // "") >= 2 && substr($txo->data, 0, 1) eq TOKEN_TXO_TYPE_PERMISSIONS) {
                $permissions |= unpack("C", substr($txo->data, 1, 1));
            }
            next;
        }
        # Only the tokens are clawed back: not a permission, not an output of another token or without tokens
        # (each output of a tokens transaction has its token hash, with token data or not)
        if (!$own_token || !$txo->is_token_transfer || unpack("Q<", substr($txo->data, 1, 8)) == 0) {
            return sprintf("input %s:%u is not a transfer of the token", $txo->tx_in_str, $txo->num);
        }
        $value{$txo->scripthash} //= 0;
        $value{$txo->scripthash} += $txo->value;
    }
    $permissions & TOKEN_PERMISSION_CLAWBACK
        or return "no clawback permission";
    %value
        or return "no clawed back inputs";
    foreach my $out (grep { exists $value{$_->scripthash} } @{$self->out}) {
        $value{$out->scripthash} -= $out->value;
    }
    if (my ($scripthash) = grep { $value{$_} > 0 } sort keys %value) {
        return sprintf("%lu is not returned to %s", $value{$scripthash}, unpack("H*", $scripthash));
    }
    return undef;
}

sub token_output_as_hashref {
    my $self = shift;
    my ($out) = @_;
    my $res = { token_id => unpack("H*", $self->token_hash || $self->hash) };
    if (length($out->data // "")) {
        if ($out->is_token_transfer) {
            $res->{token_amount} = unpack("Q<", substr($out->data, 1, 8));
            my $decimals;
            if (my $token_info = $self->token_info) {
                $decimals = $token_info->{decimals};
            }
            $res->{token_decimals} = $decimals // TOKEN_DEFAULT_DECIMALS;
        }
        elsif (my $token_info = $self->unpack_token_info($out->data)) {
            if ($token_info->{permissions}) {
                $res->{token_permissions} = "0x" . unpack("H2", substr($out->data, 1, 1));
            }
            foreach my $key (qw(decimals symbol name)) {
                $res->{"token_$key"} = $token_info->{$key} if defined $token_info->{$key};
            }
        }
    }
    return $res;
}

1;
