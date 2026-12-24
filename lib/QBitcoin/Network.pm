package QBitcoin::Network;
use warnings;
use strict;
use feature 'state';

use Time::HiRes;
use Socket qw(:DEFAULT inet_pton pack_sockaddr_in6 AF_INET6 PF_INET6 IPPROTO_IPV6 IPV6_V6ONLY);
use POSIX qw(:errno_h);
use List::Util qw(min);
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::BlockchainParams;
use QBitcoin::Log;
use QBitcoin::IP qw(ip_str ip_port_str parse_addr_port sockaddr_to_ip_port pack_sockaddr_by_ip);
use QBitcoin::Peer;
use QBitcoin::Connection qw(socket_set_blocking);
use QBitcoin::ConnectionList;
use QBitcoin::ProtocolState qw(mempool_synced blockchain_synced btc_synced sync_peer last_qbt_data_time last_peer_block_time);
use QBitcoin::CheckPoints qw(max_checkpoint_height);
use QBitcoin::Generate;
use QBitcoin::Coins;
use QBitcoin::Produce;
use QBitcoin::MyAddress;
use QBitcoin::Password;
use QBitcoin::Wallet;
use QBitcoin::RPC;
use QBitcoin::REST;
use QBitcoin::Fork;
use QBitcoin::Resolver;

sub bind_addr {
    my $class = shift;

    # each "bind" entry (there may be several: several interfaces, but not all of them) is
    # listened on its own socket(s); the port of the first one is advertised to peers,
    # see QBitcoin::Protocol::listen_port()
    my @bind = $config->get_all('bind');
    @bind = (BIND_ADDR) unless @bind;
    return [ map { listen_sockets($_, QBitcoin::Protocol::default_port()) } @bind ];
}

sub bind_rpc_addr {
    my $class = shift;

    my @rpc = $config->get_all('rpc');
    @rpc = (RPC_ADDR) unless @rpc;
    return [ map { listen_sockets($_, $config->{rpc_port} // RPC_PORT) } @rpc ];
}

sub bind_rest_addr {
    my $class = shift;

    return [ map { listen_sockets($_, $config->{rest_port} // REST_PORT) } $config->get_all('rest') ];
}

# Listening socket(s) for the given "addr[:port]" specification, $default_port is
# used when it has no port; "*" means all addresses of both families, i.e. separate
# IPv4 and IPv6 sockets (IPv6 one is skipped with a warning on a host without IPv6 support)
sub listen_sockets {
    my ($spec, $default_port) = @_;
    my ($address, $port) = parse_addr_port($spec);
    $port //= $default_port;
    $address eq '*'
        or return listen_socket($address, $port);
    my @sockets = ( listen_socket("0.0.0.0", $port) );
    if (my $socket6 = eval { listen_socket("::", $port) }) {
        push @sockets, $socket6;
    }
    else {
        Warningf("Cannot listen on [::]:%u: %s", $port, $@ =~ s/\n\z//r);
    }
    return @sockets;
}

sub listen_socket {
    my ($address, $port) = @_;
    my ($family, $bind_addr);
    if (defined(my $addr6 = inet_pton(AF_INET6, $address))) {
        $family = PF_INET6;
        $bind_addr = pack_sockaddr_in6($port, $addr6);
    }
    elsif (defined(my $addr4 = inet_pton(AF_INET, $address))) {
        $family = PF_INET;
        $bind_addr = pack_sockaddr_in($port, $addr4);
    }
    else {
        die "Incorrect bind address $address\n";
    }
    my $proto = getprotobyname('tcp');
    socket(my $socket, $family, SOCK_STREAM, $proto)
        or die "Error creating socket: $!\n";
    setsockopt($socket, SOL_SOCKET, SO_REUSEADDR, 1)
        or die "setsockopt error: $!\n";
    if ($family == PF_INET6) {
        # do not intercept IPv4-mapped connections, IPv4 is served by its own socket
        setsockopt($socket, IPPROTO_IPV6, IPV6_V6ONLY, 1)
            or die "setsockopt IPV6_V6ONLY error: $!\n";
    }
    my $addr_str = $family == PF_INET6 ? "[$address]:$port" : "$address:$port";
    bind($socket, $bind_addr)
        or die "bind $addr_str error: $!\n";
    listen($socket, LISTEN_QUEUE)
        or die "Error listen: $!\n";
    # A blocking accept() may hang until the next connection arrives if the pending one was
    # reset by the client between select() and accept() (see accept(2)); for a rarely used
    # RPC/REST port that would stall the main loop for a long time
    socket_set_blocking($socket, 0);
    Infof("Accepting connections on %s", $addr_str);
    return $socket;
}

sub connect_to {
    my $peer = shift;
    my %opts = @_;
    my ($family, $paddr) = pack_sockaddr_by_ip($peer->port, $peer->ip);
    my $proto = getprotobyname('tcp');
    my $socket;
    unless (socket($socket, $family, SOCK_STREAM, $proto)) {
        # typically EAFNOSUPPORT: an IPv6 peer on a host without IPv6 support;
        # count as a failed connect so the backoff prevents retrying every loop
        Warningf("Error creating socket for peer %s: %s", $peer->id, $!);
        $peer->failed_connect();
        return undef;
    }
    socket_set_blocking($socket, 0);
    # A non-blocking connect normally returns EINPROGRESS and completes (or fails) later,
    # reported by select() and SO_ERROR. But it may also fail synchronously, typically with
    # ENETUNREACH/EHOSTUNREACH when the host has no route to the peer (e.g. an IPv6 peer on a
    # host that lost its IPv6 connectivity). Such a socket has SO_ERROR == 0 and is reported
    # writable at once, so it would be mistaken for a connected one; count the failure here so
    # the backoff (see QBitcoin::Peer::is_connect_allowed) prevents retrying every loop.
    unless (connect($socket, $paddr) || $!{EINPROGRESS}) {
        Warningf("Connect to %s peer %s error: %s", $peer->type, $peer->id, $!);
        close($socket);
        $peer->failed_connect();
        return undef;
    }
    my $connection = QBitcoin::Connection->new(
        peer       => $peer,
        addr       => $peer->ip,
        port       => $peer->port,
        socket     => $socket,
        state      => STATE_CONNECTING,
        direction  => DIR_OUT,
        bytes_sent => 0,
        bytes_recv => 0,
        obj_sent   => 0,
        obj_recv   => 0,
        $opts{probe} ? (probe => 1) : (),
    );
    Debugf("Connecting to %s peer %s:%u", $peer->type, $peer->id, $peer->port);
    # do not touch update_time here: it means "last activity of the peer" and anchors the
    # reputation decay; the attempt result is recorded in last_fail_time / last_success_time
    return $connection;
}

sub main_loop {
    my $class = shift;
    my ($peer_hosts, $btc_nodes) = @_;

    local $SIG{PIPE} = 'IGNORE'; # prevent exceptions on write to socket which was closed by remote

    if (UPGRADE_FINISHED) {
        btc_synced(1);
    }
    # Load last block from database
    my $height = -1;
    while (my ($block) = QBitcoin::Block->find(-sortby => "height DESC", -limit => 1)) {
        foreach my $tx (@{$block->transactions}) {
            $tx->add_to_cache();
            $tx->add_to_block($block);
        }
        QBitcoin::Block->max_db_height($block->height);
        $block->prev_block_load;
        if ($block->receive(1) != 0) {
            Errf("Incorrect stored block %s height %u, delete", $block->hash_str, $block->height);
            $block->delete();
            QBitcoin::Block->max_db_height($block->height - 1);
            next;
        }
        $height = $block->height;
        Debugf("Loaded block height %u", $height);
        last;
    }
    if ($config->{genesis} && $height >= max_checkpoint_height()) {
        mempool_synced(1);
        blockchain_synced(1);
        last_qbt_data_time(time());
        last_peer_block_time(time());
    }
    # Fill the pubkey column for wallet rows created before it existed (needs the
    # plaintext keys, so it only covers unencrypted rows)
    QBitcoin::MyAddress->backfill_pubkeys();
    # Load my UTXO for generate or rpc getbalance
    QBitcoin::Generate->load_utxo();
    # Compute the base of the emitted coins counter; afterwards it is maintained
    # incrementally on confirm/unconfirm of coinbase and stake transactions
    QBitcoin::Coins->init();

    my $generate = $config->{generate};
    $generate //= 1 if $config->{genesis};
    # By default validate blocks if there are any my staked coins
    $generate //= !!QBitcoin::TXO->staked_utxo;
    QBitcoin::Generate::Control->generate_enabled($generate);

    # Slashing self-guard: remember the slot we start in. Until the in-memory registry of
    # published stakes is repopulated, we must not (re)stake this slot or any earlier one
    # (we may have already published a stake for them in a previous run before a restart).
    # Set unconditionally: generation may also be enabled later at runtime (walletunlock,
    # web admin staking toggle), and those slots must stay closed for it too.
    QBitcoin::Generate::Control->start_slot(timeslot(time()));

    if ($generate && QBitcoin::Wallet->is_encrypted && !QBitcoin::Wallet->unlocked && QBitcoin::MyAddress->stake_address) {
        Warningf('Wallet private keys are encrypted; block generation is paused until the wallet is unlocked with "qbitcoin-cli walletunlock" or staking is enabled in the web admin interface');
    }
    if (QBitcoin::Password->is_set) {
        my $policy = $config->{encrypted_private_keys} // 1;
        if ($policy && !QBitcoin::Wallet->is_encrypted && QBitcoin::MyAddress->my_address) {
            Noticef("Wallet private keys are stored unencrypted; run setwalletpassword to encrypt them");
        }
        elsif (!$policy && QBitcoin::Wallet->is_encrypted) {
            Noticef("Wallet private keys are encrypted but 'encrypted_private_keys' is disabled; run setwalletpassword to decrypt them");
        }
    }

    if ($config->{genesis} && blockchain_synced() && !QBitcoin::Block->blockchain_time) {
        GENESIS_TIME % BLOCK_INTERVAL == 0
            or die "Genesis time " . GENESIS_TIME . " is not a multiple of block interval " . BLOCK_INTERVAL;
        QBitcoin::Generate->generate(GENESIS_TIME);
    }

    my @listen_socket = @{$class->bind_addr};
    my @listen_rpc    = @{$class->bind_rpc_addr};
    my @listen_rest   = @{$class->bind_rest_addr};
    QBitcoin::Fork->register_listen_socket(@listen_socket, @listen_rpc, @listen_rest);
    QBitcoin::Fork->state_signature(\&state_signature);

    set_pinned_peers();

    my ($rin, $win, $ein);
    my $sig_killed;
    my $timeout_at; # moment of the nearest connection timeout, as of the last pass over the connections
    $SIG{TERM} = $SIG{INT} = sub { $sig_killed = 1 };

    while () {
        QBitcoin::Resolver->process(); # kill overdue hostname checks, start queued ones
        QBitcoin::Fork->maintain_db_pool();
        QBitcoin::Block->store_blocks();
        my $timeout = SELECT_TIMEOUT;
        if (!$config->{genesis} && !QBitcoin::ConnectionList->connected(PROTOCOL_QBITCOIN)) {
            blockchain_synced(0);
            mempool_synced(0);
            if (UPGRADE_POW && !UPGRADE_FINISHED && !QBitcoin::ConnectionList->connected(PROTOCOL_BITCOIN)) {
                btc_synced(0);
            }
        }
        if (mempool_synced() && blockchain_synced()) {
            QBitcoin::Produce->produce() if $config->{produce};
            if (QBitcoin::Generate::Control->generate_enabled && QBitcoin::Wallet->signing_available) {
                # The clock the wake up at the slot start is timed by: the second of time() changes
                # up to a kernel tick later, and a pass in between would take the slot for the
                # previous one and sleep through the new one with no block made in it
                my $time = Time::HiRes::time();
                my $timeslot = timeslot($time);
                my $generated_time = QBitcoin::Generate->generated_time;
                my $blockchain_time = QBitcoin::Block->blockchain_time // 0;
                my $defer_until; # wall-clock moment to wake for a delayed current-slot block
                if (!$blockchain_time) {
                    # No blocks yet, genesis is not enabled: produce the first block immediately
                    if ($config->{genesis} && $timeslot >= timeslot(GENESIS_TIME)) {
                        QBitcoin::Generate->generate(GENESIS_TIME);
                        $blockchain_time = QBitcoin::Block->blockchain_time // 0;
                        $defer_until = $blockchain_time;
                    }
                }
                elsif (!$generated_time || $timeslot > timeslot($generated_time)) {
                    my $next_forced = $blockchain_time - ($blockchain_time - GENESIS_TIME) % (BLOCK_INTERVAL*FORCE_BLOCKS) + BLOCK_INTERVAL*FORCE_BLOCKS;
                    if ($config->{genesis} && $timeslot > $next_forced) {
                        $timeslot = $next_forced;
                    }
                    if ($timeslot <= $next_forced) {
                        # Randomized in-slot delay before producing the current slot's block:
                        # wait a bit after the slot start (or after the end of the previous
                        # generation if it is later; no block in this slot at all if that
                        # is in its second half) so we can first see peers' blocks and
                        # collect more transactions (incl. slashing), and not commit our single
                        # per-slot stake to a block that is about to be outcompeted. Applies
                        # only to the current slot; a past slot (genesis catch-up / forced for
                        # elapsed time) is produced immediately, and genesis (height 0) does not
                        # reach this path. A pending contest of a peer block that filled a PAST
                        # slot is also produced immediately (contest_pending_past): waiting only
                        # lets the peer branch grow on top of it, and the next received block
                        # would displace the pending target.
                        my $gen_at = $timeslot == timeslot($time) && !QBitcoin::Generate->contest_pending_past($timeslot)
                            ? QBitcoin::Generate->gen_time($timeslot) : 0;
                        if (!defined($gen_at) && $timeslot == $next_forced) {
                            # The slot of a forced block is never skipped: the block can
                            # not be produced later (by the genesis node only), and the
                            # blockchain does not go on without it
                            $gen_at = 0;
                        }
                        if (!defined($gen_at)) {
                            # The previous generation has ended too late in this slot, no
                            # block in it: the timeout below wakes us at the next slot
                        }
                        elsif (Time::HiRes::time() >= $gen_at) {
                            QBitcoin::Generate->generate($timeslot);
                            # The delay of the next slot is counted from here if the
                            # generation has run into that slot, see gen_time()
                            QBitcoin::Generate::Control->generation_end(Time::HiRes::time());
                            $blockchain_time = QBitcoin::Block->blockchain_time // 0;
                        }
                        else {
                            $defer_until = $gen_at;
                        }
                    }
                    else {
                        blockchain_synced(0);
                    }
                }

                my $now = Time::HiRes::time(); # generate() takes some time, get new timestamp
                my $time_next_block = timeslot($blockchain_time > $now ? $blockchain_time : $now) + BLOCK_INTERVAL;
                $timeout = $time_next_block - $now;
                # Wake earlier, at the randomized in-slot moment, if generation is deferred.
                $timeout = $defer_until - $now if defined($defer_until) && $defer_until - $now < $timeout;
            }
            # Debugf("Have blockchain height %d, last block time %s, weight %d", QBitcoin::Block->blockchain_height // -1, defined(QBitcoin::Block->blockchain_height) ? scalar(localtime QBitcoin::Block->blockchain_time) : "undef", QBitcoin::Block->best_weight);
        }
        $rin = $win = $ein = '';
        vec($rin, fileno($_), 1) = 1 foreach @listen_socket, @listen_rpc, @listen_rest;

        call_qbt_peers();
        call_btc_peers();
        check_probes();
        probe_peers();
        cleanup_peers();
        QBitcoin::Generate->cleanup_delegations();
        check_blockchain_alive();
        check_peer_blocks();
        check_sync_peer();

        my @connections = QBitcoin::ConnectionList->list;
        foreach my $connection (@connections) {
            vec($rin, $connection->socket_fileno, 1) = 1 if length($connection->recvbuf) < READ_BUFFER_SIZE && $connection->state != STATE_CONNECTING;
            vec($win, $connection->socket_fileno, 1) = 1 if length($connection->sendbuf) || $connection->state == STATE_CONNECTING;
        }

        # The sockets of the snapshot workers processing read-only RPC/REST requests
        my $worker_timeout = QBitcoin::Fork->prepare_select(\$rin, \$win);
        $timeout = $worker_timeout if defined($worker_timeout) && $timeout > $worker_timeout;

        $ein = $rin | $win;
        # Wake up to close a silent connection when its time is over, not when something else happens
        $timeout = min($timeout, $timeout_at - Time::HiRes::time()) if defined($timeout_at);
        my $nfound = select($rin, $win, $ein, $timeout);
        last if $sig_killed;
        if ($nfound == -1) {
            next if $!{EINTR}; # interrupted by a signal (e.g. SIGCHLD from a forked request handler)
            Errf("select error: %s", $!);
            last;
        }
        # The same clock as the one select() was limited by: the second of time() changes up to
        # a kernel tick later, and a pass just after the wake up would see the timeout as not
        # over yet, so the loop would spin without sleeping until time() catches up
        my $time = int(Time::HiRes::time());
        # Reap the exited children whose exit is not reported by a socket
        QBitcoin::Fork->reap();
        # Responses of the request handlers, before any new request is given to them.
        # A retired handler is reaped here as soon as it exits and returns its database
        # connection to the pool: a new one may be needed already in this pass
        QBitcoin::Fork->process_io($rin, $win);

        foreach my $listen_socket (grep { vec($rin, fileno($_), 1) == 1 } @listen_socket) {
            my $peerinfo = accept_connection($listen_socket, my $new_socket)
                or next;
            my ($remote_port, $peer_addr) = sockaddr_to_ip_port($peerinfo);
            my $peer_ip = ip_str($peer_addr);
            # Do not reject a duplicate IP here: several nodes behind one NAT address may connect
            # from the same IP. Duplicate connections with the same node are detected by the session
            # nonce from the "version" message (see QBitcoin::Protocol::check_duplicate_connection),
            # here we only limit the number of incoming connections per IP.
            my $in_from_ip = grep { $_->direction == DIR_IN }
                QBitcoin::ConnectionList->find_ip(PROTOCOL_QBITCOIN, $peer_addr);
            if ($in_from_ip >= ($config->{max_in_connections_per_ip} // MAX_IN_CONNECTIONS_PER_IP)) {
                Warningf("Too many incoming connections from %s (%u), reject", $peer_ip, $in_from_ip);
                close($new_socket);
            }
            else {
                Infof("Incoming connection from %s", $peer_ip);
                my $peer = QBitcoin::Peer->get_or_create(
                    ip        => $peer_addr,
                    type_id   => PROTOCOL_QBITCOIN,
                    transient => 1, # persisted only after a successful greeting, see QBitcoin::Peer::persist
                );
                # TODO: drop connection from peers with too low reputation (banned)
                my ($my_port, $my_addr) = sockaddr_to_ip_port(getsockname($new_socket));
                my $my_ip = ip_str($my_addr);
                my $in_count = grep { $_->type_id == PROTOCOL_QBITCOIN && $_->direction == DIR_IN }
                               QBitcoin::ConnectionList->list();
                my $connection = QBitcoin::Connection->new(
                    peer       => $peer,
                    socket     => $new_socket,
                    state_time => $time,
                    state      => STATE_CONNECTED,
                    port       => $remote_port,
                    my_ip      => $my_ip,
                    my_port    => $my_port,
                    my_addr    => $my_addr,
                    direction  => DIR_IN,
                    bytes_sent => 0,
                    bytes_recv => 0,
                    obj_sent   => 0,
                    obj_recv   => 0,
                );
                if ($in_count >= ($config->{max_in_connections} // MAX_IN_CONNECTIONS)) {
                    Infof("Too many incoming connections (%u), will send vernak to %s", $in_count, $peer_ip);
                    $connection->protocol->reject_with_peers(1);
                }
                else {
                    $connection->protocol->startup();
                }
                push @connections, $connection;
            }
        }
        foreach my $listen_rpc (grep { vec($rin, fileno($_), 1) == 1 } @listen_rpc) {
            my $peerinfo = accept_connection($listen_rpc, my $new_socket)
                or next;
            my ($remote_port, $peer_addr) = sockaddr_to_ip_port($peerinfo);
            my $peer_ip = ip_str($peer_addr);
            my $overloaded = api_connection_slot(PROTOCOL_RPC, $config->{max_rpc_connections} // MAX_RPC_CONNECTIONS, $peer_ip);
            if (!defined $overloaded) {
                close($new_socket);
            }
            else {
                # Debugf("Incoming RPC connection from %s:%u", $peer_ip, $remote_port);
                my ($my_port, $my_addr) = sockaddr_to_ip_port(getsockname($new_socket));
                my $my_ip = ip_str($my_addr);
                my $connection = QBitcoin::Connection->new(
                    type_id    => PROTOCOL_RPC,
                    socket     => $new_socket,
                    state      => STATE_CONNECTED,
                    state_time => $time,
                    host       => $peer_ip,
                    ip         => $peer_ip,
                    addr       => $peer_addr,
                    port       => $remote_port,
                    my_ip      => $my_ip,
                    my_port    => $my_port,
                    my_addr    => $my_addr,
                    direction  => DIR_IN,
                );
                $connection->protocol->overloaded = $overloaded;
                $connection->protocol->startup();
                push @connections, $connection;
            }
        }
        foreach my $listen_rest (grep { vec($rin, fileno($_), 1) == 1 } @listen_rest) {
            my $peerinfo = accept_connection($listen_rest, my $new_socket)
                or next;
            my ($remote_port, $peer_addr) = sockaddr_to_ip_port($peerinfo);
            my $peer_ip = ip_str($peer_addr);
            my $overloaded = api_connection_slot(PROTOCOL_REST, $config->{max_rest_connections} // MAX_REST_CONNECTIONS, $peer_ip);
            if (!defined $overloaded) {
                close($new_socket);
            }
            else {
                # Debugf("Incoming REST connection from %s:%u", $peer_ip, $remote_port);
                my ($my_port, $my_addr) = sockaddr_to_ip_port(getsockname($new_socket));
                my $my_ip = ip_str($my_addr);
                my $connection = QBitcoin::Connection->new(
                    type_id    => PROTOCOL_REST,
                    socket     => $new_socket,
                    state      => STATE_CONNECTED,
                    state_time => $time,
                    host       => $peer_ip,
                    ip         => $peer_ip,
                    addr       => $peer_addr,
                    port       => $remote_port,
                    my_ip      => $my_ip,
                    my_port    => $my_port,
                    my_addr    => $my_addr,
                    direction  => DIR_IN,
                );
                $connection->protocol->overloaded = $overloaded;
                $connection->protocol->startup();
                push @connections, $connection;
            }
        }

        undef $timeout_at;
        foreach my $connection (@connections) {
            my $was_traffic;
            defined $connection->socket_fileno
                or next;
            if (vec($ein, $connection->socket_fileno, 1) == 1) {
                if ($connection->type_id != PROTOCOL_RPC && $connection->type_id != PROTOCOL_REST) {
                    Warningf("%s peer %s disconnected", $connection->type, $connection->ip);
                }
                $connection->failed();
                next;
            }

            if (vec($rin, $connection->socket_fileno, 1) == 1) {
                my $n = sysread($connection->socket, my $data, READ_BUFFER_SIZE);
                if (!defined $n) {
                    if ($! == EAGAIN || $! == EWOULDBLOCK) {
                        # Spurious readability (e.g. a segment discarded on checksum error), try later
                    }
                    elsif ($sig_killed) {
                        Notice("Killed by signal");
                        $connection->disconnect();
                        last;
                    }
                    elsif ($connection->state == STATE_CONNECTING) {
                        Warningf("%s peer %s connection error: %s", $connection->type, $connection->ip, $!);
                        $connection->failed();
                        next;
                    }
                    else {
                        Warningf("Read error from %s peer %s: %s", $connection->type, $connection->ip, $!);
                        # An outgoing connection broken before the greeting (e.g. reset by the remote
                        # right after accept) is a failed connect: failed() counts it for the backoff
                        $connection->failed();
                        next;
                    }
                }
                elsif ($n > 0) {
                    $connection->recvbuf .= $data;
                    $was_traffic = 1;
                }
                elsif ($n == 0) {
                    Warningf("%s peer %s closed connection", $connection->type, $connection->ip);
                    $connection->failed();
                    next;
                }
            }
            if (vec($win, $connection->socket_fileno, 1) == 1) {
                if ($connection->state == STATE_CONNECTING) {
                    my $res = getsockopt($connection->socket, SOL_SOCKET, SO_ERROR);
                    my $err = unpack("I", $res);
                    if ($err != 0) {
                        local $! = $err;
                        Warningf("Connect to %s peer %s error: %s", $connection->type, $connection->ip, $!);
                        $connection->failed();
                        next;
                    }
                    $connection->state = STATE_CONNECTED;
                    $connection->state_time = time();
                    my ($my_port, $my_addr) = sockaddr_to_ip_port(getsockname($connection->socket));
                    $connection->my_ip = ip_str($my_addr);
                    $connection->my_port = $my_port;
                    $connection->my_addr = $my_addr;
                    Infof("Connected to %s peer %s", $connection->type, $connection->ip);
                    $connection->protocol->startup();
                    next;
                }
                # Non-blocking socket: writes as much as fits into the kernel buffer, the rest waits
                # for the next select(); a blocking write would stall here until the whole sendbuf
                # (up to WRITE_BUFFER_SIZE) is accepted, i.e. until the peer reads it all
                my $n = syswrite($connection->socket, $connection->sendbuf, length($connection->sendbuf));
                if (!defined $n) {
                    if ($! == EAGAIN || $! == EWOULDBLOCK) {
                        # Spurious writability, try later
                    }
                    elsif ($sig_killed) {
                        Notice("Interrupted by signal");
                        $connection->disconnect();
                        last;
                    }
                    else {
                        Warningf("Write error to %s peer %s: %s", $connection->type, $connection->ip, $!);
                        $connection->failed();
                        next;
                    }
                }
                elsif ($n > 0) {
                    $connection->sendbuf = $n == length($connection->sendbuf) ? "" : substr($connection->sendbuf, $n);
                    $was_traffic = 1;
                    if (!$connection->sendbuf && ($connection->type_id == PROTOCOL_RPC || $connection->type_id == PROTOCOL_REST)) {
                        $connection->disconnect();
                        next;
                    }
                }
            }
            # recvbuf may be not empty after skip some commands due to full sendbuf
            # in this case we will process recvbuf after sending some data from sendbuf without receiving anything new
            if ($was_traffic && $connection->recvbuf) {
                my $ret = $connection->protocol->receive();
                if ($ret != 0) {
                    $connection->failed();
                    next;
                }
                next unless $connection->protocol; # RPC can call disconnect() from receive() call
            }

            if ($connection->state == STATE_CONNECTED && $connection->protocol->can('keepalive')) {
                if (!$connection->protocol->keepalive()) {
                    Noticef("%s peer %s timeout, closing connection", $connection->type, $connection->ip);
                    $connection->disconnect();
                    next;
                }
            }
            if ($connection->protocol->can('timeout')) {
                my $peer_timeout = $connection->protocol->timeout($time); # 0 if it is over, undef if there is no time limit now
                if ($peer_timeout) {
                    # The moment, not the remaining time: it is used on the next pass, before its select()
                    $timeout_at = $time + $peer_timeout if !defined($timeout_at) || $timeout_at > $time + $peer_timeout;
                }
                elsif (defined($peer_timeout)) {
                    Noticef("%s peer %s timeout", $connection->type, $connection->ip);
                    $connection->failed();
                    next;
                }
            }
        }
    }
    QBitcoin::Fork->close_workers();
    # Do not let global destruction disconnect a pooled connection which a forked child is still using
    QBitcoin::Fork->close_db_pool();
    return 0;
}

# The state the read-only RPC/REST requests are answered from: a snapshot worker (see
# QBitcoin::Fork) serves requests only while this is the same as it was at its fork.
# The best branch covers a new block and a reorganization. The stored height is not a
# part of the best branch but is no less important: Block->store() moves a block from
# the memory to the database, and a worker which still has it in its memory would count
# it twice. The mempool is deliberately not here: a transaction received from a peer
# a moment later is not different from one which is not in the snapshot yet, and the
# age limit of a snapshot bounds this delay; a transaction sent by our own client
# is another matter, see QBitcoin::HTTP::receive
sub state_signature {
    my $best_block = QBitcoin::Block->best_block;
    return join(":",
        $best_block ? unpack("H*", $best_block->hash) : "",
        QBitcoin::Block->max_db_height,
        blockchain_synced() ? 1 : 0,
        mempool_synced() ? 1 : 0,
    );
}

# What to do with a new RPC or REST connection. Returns 0 if it is to be served, 1 if
# there are $limit clients being served already: then the connection is accepted only
# to read the request and to answer that the node is overloaded (see
# QBitcoin::HTTP::receive), so the client knows the reason and may retry later. The
# number of such connections has the same limit; over it undef is returned, and the
# connection is just closed
sub api_connection_slot {
    my ($type_id, $limit, $peer_ip) = @_;
    my ($served, $refused) = (0, 0);
    foreach my $connection (grep { $_->type_id == $type_id } QBitcoin::ConnectionList->list()) {
        $connection->protocol->overloaded ? $refused++ : $served++;
    }
    return 0 if $served < $limit;
    my $type = PROTOCOL2NAME->{$type_id};
    if ($refused < $limit) {
        Warningf("Too many %s connections (%u), refuse the request from %s", $type, $served, $peer_ip);
        return 1;
    }
    Warningf("Too many %s connections (%u and %u being refused), reject from %s", $type, $served, $refused, $peer_ip);
    return undef;
}

# accept() on a listening socket reported readable by select(). Returns the packed peer
# address and sets the accepted socket to non-blocking mode (it is not inherited from the
# listening socket on Linux). Returns undef if there is nothing to accept after all: the
# pending connection was reset by the client before we got to it (EAGAIN with a
# non-blocking listening socket, or ECONNABORTED), or a transient error like EMFILE.
sub accept_connection {
    # $_[1] is the caller's socket variable, accept() autovivifies the handle in it
    my $listen_socket = $_[0];
    my $peerinfo = accept($_[1], $listen_socket);
    if (!$peerinfo) {
        if ($! != EAGAIN && $! != EWOULDBLOCK && $! != ECONNABORTED && $! != EINTR) {
            Warningf("accept error: %s", $!);
        }
        return undef;
    }
    socket_set_blocking($_[1], 0);
    return $peerinfo;
}

sub set_pinned_peers {
    my %pinned_qbtc = map { $_->ip => $_ } grep { $_->pinned } QBitcoin::Peer->get_all(PROTOCOL_QBITCOIN);
    my %hidden_qbtc = map { $_->ip => $_ } grep { $_->hidden } QBitcoin::Peer->get_all(PROTOCOL_QBITCOIN);
    if ($config->{pinned_only} && !$config->get_all('peer')) {
        Warning('"pinned-only" is enabled but no "peer" is configured; the node will not make any outgoing connections');
    }
    foreach my $peer_host ($config->get_all('peer')) {
        my @peers = QBitcoin::Peer->get_or_create(
            host       => $peer_host,
            type_id    => PROTOCOL_QBITCOIN,
            pinned     => 1,
            reputation => 1000,
        )
            or next;
        delete @pinned_qbtc{ map { $_->ip } @peers };
    }
    # "hidden-peer": only mark the peer as hidden (never announce it / hide it as object origin).
    # This does NOT pin the peer and does NOT trigger outgoing connections to it; to also connect
    # to a hidden peer, list it under "peer" as well (it will then be both pinned and hidden).
    foreach my $peer_host ($config->get_all('hidden_peer')) {
        my @peers = QBitcoin::Peer->get_or_create(
            host    => $peer_host,
            type_id => PROTOCOL_QBITCOIN,
            hidden  => 1,
        )
            or next;
        delete @hidden_qbtc{ map { $_->ip } @peers };
    }
    $_->update(pinned => 0) foreach values %pinned_qbtc;
    $_->update(hidden => 0) foreach values %hidden_qbtc;

    if (!UPGRADE_FINISHED) {
        my %btc_peers = map { $_->ip => $_ } QBitcoin::Peer->get_all(PROTOCOL_BITCOIN);
        foreach my $peer_host ($config->get_all('btcnode')) {
            my @peers = QBitcoin::Peer->get_or_create(
                host    => $peer_host,
                type_id => PROTOCOL_BITCOIN,
                pinned  => 1,
            )
                or next;
            delete @btc_peers{ map { $_->ip } @peers };
        }
        $_->remove() foreach values %btc_peers;
    }
}

sub check_blockchain_alive {
    return unless blockchain_synced();
    return unless last_qbt_data_time();
    return if $config->{genesis};
    if (time() - last_qbt_data_time() > (2 * FORCE_BLOCKS + 1) * BLOCK_INTERVAL) {
        Warningf("No new blocks or transactions received from peers for %u seconds, resetting sync state",
            time() - last_qbt_data_time());
        blockchain_synced(0);
        mempool_synced(0);
    }
}

# No block of a peer got into our best branch for a long time. Either nobody but us generates
# blocks, or the blocks of the network do not reach us (e.g. our clock is behind, and the
# announces of the peers are ignored as too early) and we build a branch of our own. The known
# weights of the peers do not tell these cases apart, so ask a peer for the blocks above our
# locators: it sends the branch we do not have, and our own blocks are not protected from it
# by the reorg penalty (see QBitcoin::Block::Receive). The blockchain remains synced, and the
# generation goes on: the peer may have nothing new for us.
sub check_peer_blocks {
    return unless blockchain_synced();
    return unless last_peer_block_time();
    return if time() - last_peer_block_time() <= 2 * FORCE_BLOCKS * BLOCK_INTERVAL;
    my $peer = best_weight_peer()
        or return;
    return if $peer->syncing || $peer->wait_btc_sync;
    Infof("No blocks of peers in the best branch for %u seconds, request blocks from %s",
        time() - last_peer_block_time(), $peer->peer->id);
    $peer->request_blocks();
    $peer->syncing(1);
    last_peer_block_time(time()); # the next request is after the same period
}

# The peer to request blocks from: prefer highest has_weight, then lowest ping_avg_ms
sub best_weight_peer {
    my $best;
    foreach my $connection (grep { $_->type_id == PROTOCOL_QBITCOIN && $_->state == STATE_CONNECTED } QBitcoin::ConnectionList->list()) {
        my $proto = $connection->protocol;
        next unless $proto->greeted;
        next unless defined $proto->has_weight;
        next if ($connection->peer->reputation // 0) < QBitcoin::Peer::MIN_REPUTATION;
        if (!$best
            || ($proto->has_weight // -1) > ($best->has_weight // -1)
            || ($proto->has_weight // -1) == ($best->has_weight // -1)
                && ($proto->peer->ping_avg_ms // 9999) < ($best->peer->ping_avg_ms // 9999))
        {
            $best = $proto;
        }
    }
    return $best;
}

my $sync_peer_since = 0; # moment the current sync peer was selected; a fresh selection resets the timeout
sub check_sync_peer {
    if (blockchain_synced()) {
        sync_peer(undef);
        return;
    }
    if (my $sp = sync_peer()) {
        if (!$sp->connection || $sp->connection->state != STATE_CONNECTED) {
            Infof("Sync peer %s disconnected, selecting new sync peer", $sp->peer->id);
            sync_peer(undef);
        }
        elsif (Time::HiRes::time() - ($sp->last_recv_time > $sync_peer_since ? $sp->last_recv_time : $sync_peer_since) > SYNC_PEER_TIMEOUT) {
            Infof("Sync peer %s timed out (no data for %u sec), selecting new sync peer", $sp->peer->id, SYNC_PEER_TIMEOUT);
            $sp->syncing(0);
            sync_peer(undef);
        }
        else {
            return;
        }
    }
    my $best = best_weight_peer();
    if ($best) {
        Infof("Selected sync peer %s (weight %Lu, ping %s ms)", $best->peer->id,
            $best->has_weight // 0, $best->peer->ping_avg_ms // "?");
        sync_peer($best);
        $sync_peer_since = Time::HiRes::time();
        if (!$best->syncing) {
            $best->request_new_block();
            if (!$best->syncing && !blockchain_synced()) {
                # request_new_block declined: the peer's known has_weight is not above ours
                # and our tip is too old to declare the blockchain synced. The known weight
                # may be stale (the peer does not re-announce during its own sync or genesis
                # catch-up), so probe with a batch request anyway instead of deadlocking.
                $best->request_blocks();
                $best->syncing(1);
            }
        }
    }
}

sub call_btc_peers {
    return if UPGRADE_FINISHED;
    my @peers = grep { $_->pinned && $_->is_connect_allowed } QBitcoin::Peer->get_all(PROTOCOL_BITCOIN)
        or return;
    foreach my $peer (@peers) {
        connect_to($peer);
    }
}

# Tear down reachability-probe connections once the greeting has confirmed the peer is alive:
# the probe only needs to set last_success_time (done on greeting), we do not keep the connection.
sub check_probes {
    foreach my $connection (grep { $_->probe } QBitcoin::ConnectionList->list()) {
        next unless $connection->state == STATE_CONNECTED;
        next unless $connection->protocol && $connection->protocol->greeted;
        Debugf("Reachability probe of peer %s succeeded, disconnecting", $connection->peer->id);
        $connection->disconnect();
    }
}

my $last_probe_time = 0;
# Periodically probe an idle peer (typically a zero-reputation one we never dialed) to learn whether
# it is reachable. Confirmed peers then become announceable (see QBitcoin::Peer::is_announceable),
# so a node can advertise its many idle peers instead of only the few it actively talks to.
sub probe_peers {
    return if $config->{pinned_only}; # a probe is an outgoing connection to an arbitrary learned peer
    blockchain_synced() # do not interfere with the initial synchronization
        or return;
    my $now = time();
    $now - $last_probe_time >= PEER_PROBE_PERIOD
        or return;
    my $active = grep { $_->probe } QBitcoin::ConnectionList->list();
    $active < MAX_PROBE_CONNECTIONS
        or return;
    my @candidates = grep { $_->need_probe($now) } QBitcoin::Peer->get_all(PROTOCOL_QBITCOIN)
        or return;
    # Round-robin: probe the least recently contacted peer first.
    my ($peer) = sort { $a->last_attempt_time <=> $b->last_attempt_time } @candidates;
    $last_probe_time = $now;
    Debugf("Probing peer %s to verify reachability", $peer->id);
    connect_to($peer, probe => 1);
}

my $last_peer_cleanup_time = 0;
# Forget peers that have long shown no activity and stay unreachable (see QBitcoin::Peer::is_expired),
# otherwise the peer table grows forever with addresses learned from announcements and relayed
# objects (e.g. a node briefly run on a dynamic IP).
sub cleanup_peers {
    my $now = time();
    $now - $last_peer_cleanup_time >= PEER_CLEANUP_PERIOD
        or return;
    $last_peer_cleanup_time = $now;
    foreach my $type_id (PROTOCOL_QBITCOIN, PROTOCOL_BITCOIN) {
        foreach my $peer (grep { $_->is_expired($now) } QBitcoin::Peer->get_all($type_id)) {
            Infof("Remove expired %s peer %s: no activity for %u days, %u failed connects",
                $peer->type, $peer->id, ($now - $peer->last_activity_time) / (24*3600), $peer->failed_connects);
            $peer->remove();
        }
    }
}

sub call_qbt_peers {
    my @peers = grep { $_->is_connect_allowed } QBitcoin::Peer->get_all(PROTOCOL_QBITCOIN);
    if ($config->{pinned_only}) {
        # Dial only the peers explicitly configured ("peer"); no fallback/seed peers and
        # no learned peers, so a hidden node never reveals itself to unknown nodes
        connect_to($_) foreach grep { $_->pinned } @peers;
        return;
    }
    if (!@peers) {
        my @fallback_peer = $config->get_all('fallback_peer');
        @fallback_peer = (SEED_PEER) if SEED_PEER && !@fallback_peer;
        foreach my $peer_host (@fallback_peer) {
            push @peers, grep { $_->is_connect_allowed } QBitcoin::Peer->get_or_create(
                host       => $peer_host,
                type_id    => PROTOCOL_QBITCOIN,
                reputation => 10,
            )
        }
        return unless @peers;
    }
    my $found_pinned;
    foreach my $peer (grep { $_->pinned } @peers) {
        connect_to($peer);
        $found_pinned++;
    }
    @peers = grep { !$_->pinned } @peers if $found_pinned;
    my $connect_in = 0;
    my $connect_out = 0;
    foreach my $connection (grep { $_->type_id == PROTOCOL_QBITCOIN } QBitcoin::ConnectionList->list()) {
        $connection->direction == DIR_IN ? $connect_in++ : $connect_out++;
    }
    if ($connect_in + $connect_out < MIN_CONNECTIONS || $connect_out < MIN_OUT_CONNECTIONS+1) {
        # reputation >= 0: also try neutral peers we have never connected to yet (e.g. addresses
        # just learned from vernak/addr), otherwise a node could never bootstrap past a full seed.
        # Only peers that misbehaved (negative reputation) are skipped here.
        @peers = sort { $b->reputation <=> $a->reputation } grep { $_->reputation >= 0 } @peers;
        my @connected = grep { $_->type_id == PROTOCOL_QBITCOIN && $_->direction == DIR_OUT && $_->state == STATE_CONNECTED }
            QBitcoin::ConnectionList->list();
        my $worst_reputation = min map { $_->peer->reputation } @connected;
        # If we have disconnected peer with reputation more than worse of our connected -> connect to it
        while (@peers && ($connect_in + $connect_out <= MIN_CONNECTIONS || $connect_out <= MIN_OUT_CONNECTIONS)) {
            my $peer = shift @peers;
            if (@connected &&
                $connect_out >= MIN_OUT_CONNECTIONS &&
                $connect_in + $connect_out >= MIN_CONNECTIONS &&
                $peer->reputation <= $worst_reputation) {
                last;
            }
            if (connect_to($peer)) {
                $connect_out++;
            }
        }
        # if we have MIN_OUT_CONNECTION+1 connected peers than disconnect from worst
        if (@connected > MIN_OUT_CONNECTIONS && $connect_in + $connect_out > MIN_CONNECTIONS) {
            my ($connection) = grep { $_->peer->reputation <= $worst_reputation } @connected;
            if ($connection) {
                Infof("Disconnect from %s peer %s, too many connections", $connection->type, $connection->peer->id);
                $connection->disconnect;
            }
        }
    }
}

1;
