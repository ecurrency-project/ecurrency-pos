package QBitcoin::RPC;
use warnings;
use strict;

use Cpanel::JSON::XS;
use Time::HiRes;
use HTTP::Headers;
use HTTP::Response;
use QBitcoin::Const;
use QBitcoin::RPC::Const;
use QBitcoin::Log;
use QBitcoin::Accessors qw(mk_accessors);
use QBitcoin::Password;
use QBitcoin::Password::Throttle qw(throttle_message);
use parent qw(QBitcoin::HTTP);

use Role::Tiny::With;
with 'QBitcoin::RPC::Validate';
with 'QBitcoin::RPC::Commands';

mk_accessors(qw( cmd args auth_password force hide_response ));

my $JSON = Cpanel::JSON::XS->new->allow_bignum;

sub type_id() { PROTOCOL_RPC }

sub timeout {
    my $self = shift;
    my $time = shift // time();
    return undef if $self->in_worker; # no time limit: it is not the client who is slow
    my $timeout = RPC_TIMEOUT + $self->update_time - $time;
    if ($timeout < 0) {
        Infof("RPC client timeout");
        $self->connection->disconnect;
        $timeout = 0;
    }
    return $timeout;
}

# Commands are forked only if explicitly marked as read-only in QBitcoin::RPC::Commands
sub request_is_read_only {
    my $self = shift;
    my ($http_request) = @_;
    my $body = eval { $JSON->decode($http_request->decoded_content) }
        or return 0;
    $body = $body->[0] if ref($body) eq "ARRAY";
    ref($body) eq "HASH" && $body->{method} && !ref($body->{method})
        or return 0;
    return $self->readonly($body->{method}) ? 1 : 0;
}

sub process_request {
    my $self = shift;
    my ($http_request) = @_;
    if ($http_request->headers->content_type && lc($http_request->headers->content_type) ne "application/json") {
        Warningf("Incorrect content-type: [%s]", $http_request->headers->content_type // "");
        return $self->response_error("Incorrect content-type", ERR_INVALID_REQUEST);
    }
    my $body = eval { $JSON->decode($http_request->decoded_content) };
    if (!$body) {
        Warningf("Can't decode json request: [%s]", $http_request->decoded_content // "");
        return $self->response_error("Incorrect request body", ERR_INVALID_REQUEST);
    }
    # {"jsonrpc":"2.0","id":1,"method":"getblockchaininfo","params":[]}';
    if (ref($body) eq "ARRAY") {
        $body = $body->[0]; # Some explorers send such requests
    }
    if (ref($body) ne "HASH") {
        Warningf("Incorrect json request, not hashref: [%s]", $http_request->decoded_content);
        return $self->response_error("Incorrect request body", ERR_INVALID_REQUEST);
    }
    if (!$body->{method} || !$body->{params} ||
        ref($body->{method}) || ref($body->{params}) ne 'ARRAY') {
        Warningf("Incorrect rpc request: [%s]", $http_request->decoded_content);
        return $self->response_error("Incorrect request", ERR_INVALID_REQUEST);
    }
    my $func = "cmd_" . $body->{method};
    if (!$self->can($func)) {
        Warningf("Incorrect rpc method [%s]", $body->{method});
        return $self->response_error("Unknown method", ERR_UNKNOWN_METHOD);
    }
    # Workaround: boolean values does not encode without "allow_nonref" by Cpanel::JSON::XS version before 4.42
    Debugf("RPC request %s %s from %s:%u", $body->{method},
        $self->sensitive($body->{method}) ? "***"
            : join(" ", map { ref($_) ? $JSON->allow_nonref->encode($_) : $_ } @{$body->{params}}),
        $self->connection->ip, $self->connection->port);
    $self->args = $body->{params};
    $self->cmd  = $body->{method};
    $self->hide_response = 0;
    # Optional top-level request fields (never logged), set by qbitcoin-cli on a
    # retry after ERR_WALLET_PASSWORD_REQUIRED / ERR_CONFIRMATION_REQUIRED
    $self->auth_password = ref($body->{password}) ? undef : $body->{password};
    $self->force         = $body->{force} ? 1 : 0;
    # Commands listed in %REQUIRE_PASSWORD are gated by the wallet password when
    # one is set; commands with more complex flows (setwalletpassword) verify the
    # password themselves
    if ($self->requires_password($self->cmd) && QBitcoin::Password->is_set) {
        if (!defined $self->auth_password) {
            return $self->response_error("This command requires the wallet password", ERR_WALLET_PASSWORD_REQUIRED);
        }
        # Brute-force limit: while the client is locked out, reject before the
        # expensive password check, without disclosing whether the password matches
        if (my $delay = $self->auth_throttle_delay) {
            return $self->response_error(throttle_message($delay), ERR_WALLET_PASSWORD_INCORRECT);
        }
        if (!QBitcoin::Password->check_password($self->auth_password)) {
            $self->register_auth_failure;
            return $self->response_error("Incorrect wallet password", ERR_WALLET_PASSWORD_INCORRECT);
        }
        $self->register_auth_success;
    }
    $self->validate_args == 0
        or return -1;
    return $self->$func(@{$self->{params}});
}

sub validate_args {
    my $self = shift;
    if (defined(my $spec = $self->params($self->cmd))) {
        if ($self->validate($spec) != 0) {
            return -1;
        }
    }
    else {
        Warningf("No params specification for RPC command [%s]", $self->cmd);
    }
    return 0;
}

sub response_error {
    my $self = shift;
    my ($message, $code, $result) = @_;
    my $http_code = $code == ERR_INTERNAL_ERROR ? 500 : $code == ERR_UNKNOWN_METHOD ? 404 : 400;
    return $self->http_response($http_code, $message, { error => { code => $code, message => $message }, result => $result });
}

# The http status bitcoind gives when its work queue is full
sub response_overloaded {
    my $self = shift;
    my $message = "Server is overloaded";
    return $self->http_response(503, "Service Unavailable", { error => { code => ERR_MISC, message => $message }, result => undef });
}

sub response_ok {
    my $self = shift;
    my ($result, $warning) = @_; # both optional, undef by default
    return $self->http_response(200, "OK", {
        result => $result,
        error  => undef,
        defined($warning) ? (warning => $warning) : (),
    });
}

sub http_response {
    my $self = shift;
    my ($code, $message, $content) = @_;
    my $body = $JSON->encode($content);
    Debugf("RPC response to %s:%u: %s", $self->connection->ip, $self->connection->port, $self->hide_response ? "***" : $body);
    my $headers = HTTP::Headers->new(
        Content_Type   => 'application/json',
        Content_Length => length($body),
        #Connection     => 'close',
    );
    my $response = HTTP::Response->new($code, $message, $headers, $body);
    $response->protocol("HTTP/1.1");
    return $self->send($response->as_string("\r\n"));
}

1;
