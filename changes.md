# Changes

## 0.6.3 (2026-12-24)

- Estimate fee for the targets after the blocks which take the whole mempool is the rate of a paying transaction after an empty block: it does not depend on the unknown previous block
- Optional transaction size in the rest request /api/fee-estimates/<tx_size>
- Estimate fee without the transaction size is for the size by the target: 32K for the next block, 8K, 2K and 512 bytes for the next ones
- Install perl modules by cpanm in the docker builder, cpan takes about 500M of memory
- Reject a signature for a public key of another algorithm
- A schnorr signature is exactly 64 bytes: the library took the first 64 bytes of a longer one and read the memory after the end of a shorter one
- Check a signature of any length without perl warnings: an empty one in checkmultisig, the sighash byte alone, a cut ecdsa signature
- Reject an upgrade with a btc output number not below the count of the btc outputs
- Number of the btc output of an upgrade is 32-bit in the storage and in the mempool key: a btc transaction may have more than 65535 outputs, and mariadb refused such a record
- The time of a main loop pass is taken from the clock select() is limited by: time() is up to a kernel tick behind, and the loop was spinning until it caught up
- Choose the timeslot for generation by the precise clock: after a wake up at the slot start time() could show the previous slot, and no block was made in the new one

## 0.6.2 (2026-12-23)

- Install Cpanel::JSON::XS by "make installdeps", it is the module we use, not JSON::XS
- Answer a malformed http request by an error instead of an exception which stops the node, limit the size of an unpacked request body
- Fix the fee rate of estimatesmartfee: it was 1024 times more than the estimate

## 0.6.1 (2026-12-22)

- Move TRUE and FALSE constants from QBitcoin::RPC::Const to QBitcoin::Utils
- Report token_supply and permissions
- Show the permissions of a token output whose attributes follow them in the unspent lists
- Do not report a token transfer as a token in the token info
- Stats for a list of addresses by one rest request /api/addresses/<list>, the balance, the received amount and the stats are calculated for all the addresses at once
- No reorg penalty for our own blocks: the penalty is calculated for the part of the branch from the fork up to the last block received from a peer
- Request blocks by locators from a peer if no block of a peer got into the best branch for 2 * FORCE_BLOCKS slots

## 0.6.0 (2026-12-15)

- Estimate the fee rate by the transaction size as min_fee of the next block with the transaction
- Count the generation delay from the end of the previous generation and skip the slot when it ended in the second half
- Choose the transactions for a block without reading the inputs of the ancestors again for each package
- SLH-DSA-SHA2-128s signature algorithm (FIPS 205)
- Estimate the fee rate by the confirmation target on the blocks built of the mempool, the economical mode counts min_fee reduction

## 0.5.1 (2026-12-13)

- Do not repeat the block generation on every main loop pass when there are no coins to stake
- Change pqclean to liboqs for Falcon512 implementation
- Do not die on leaving a branch with our block without transactions
- Keep the peer syncing while a side branch is being connected and do not repeat the request of a pending branch
- Request the best block of the peer when it does not answer the request we waited for
- Keep the peer syncing while a batch of blocks waits for the transactions requested from it
- Request the next batch of a side branch with the locators of its received part
- Find the blocks around the requested time by the time index

## 0.5.0 (2026-12-08)

- Show token permissions in transaction outputs
- Process read-only requests in reusable snapshot workers instead of a fork per request
- Exit of a retired snapshot worker wakes up the main loop: half-close its socket and reap on EOF
- No database ping on each return of a pooled connection, the keep-alive check is enough
- A snapshot worker reads the database as it was at its fork: snapshot transaction opened before the master goes on
- Idle snapshot workers are retired as soon as the master changes its state: each holds a database snapshot
- Read-only requests wait for a free snapshot worker in a queue with clients served in turn, not processed by the master
- Answer HTTP 503 to an API connection over the limit instead of closing it silently
- The nearest connection timeout limits the next select(): it was set after select() into a variable of the finished pass
- No time limit for a client whose request is processed by a snapshot worker: the main loop does not wake up for it
- Reject an rpc input which is not an object instead of an exception in its validation
- Token clawback: spend transfer outputs of a token by its permission
- Show the type of token clawback transactions and their inputs spent without a signature

## 0.4.9 (2026-11-23)

- Update test to avoid false positive on slow cpu (emulated by qemu)
- Report token_id and token_permissions in REST API transaction input (prevout)
- Reject an upgrade with a restated position or height of its btc block
- Strict condition of OP_IF and OP_NOTIF, FALSE is the empty element
- Truth of a script element is the truth of its number

## 0.4.8 (2026-11-21)

- Skip validation of stake tx if it is not the first transaction in the block
- Allow token control not only in create token transaction
- Keep the required min_fee for a block above half the maximum size with no transaction paying it
- Add value and scripthash length of stake inputs to the slashing evidence
- Limit the number of transaction inputs to 16383
- State only unshared stake inputs in slashing evidence, verify the shared ones as the real UTXO
- Allow slashing transactions up to 7 MB
- Check the size of a slashing transaction built by the node
- Skip a slashing transaction that does not fit into the block instead of ending the block
- Reject a slashing transaction of a stake over 4 times lighter than the lightest of the last four stakes
- Hash the inputs of a transaction once for all its signatures instead of building the sign data for each input
- Change the signed data of all the sighash types but SIGHASH_ALL to one unambiguous layout with the outputs hashed once
- Sign the number of the own output with SIGHASH_SINGLE to bind the signature to its input
- Reject SIGHASH_SINGLE signature of an input without the output of its number instead of signing no outputs
- Reject the signatures of a stake transaction with a sighash type other than SIGHASH_ALL so the block is signed as a whole
- Reset the time locks set by input scripts on each check: a stake transaction is checked for each block
- Take a stake transaction only when it is delivered for a pending block, one delivery for one block
- Update test slashing-barrier.t
- Request transactions of a batch block once
- Do not request the same batch of blocks again on a block announce
- Migrate database, add `prevouts1` and `prevouts2` columns to `slashing` table

## 0.4.7 (2026-11-07)

- Add sqlite-only foreign key indexes to the schema
- Register delegations from the chain by a marked output
- Select the stake inputs by weight with a count and size limit
- Expire empty delegations and rescan the chain for registrations
- Check the MariaDB TLS workaround in the docker builder stage
- Fix btc tx_hash for coinbase transactions
- Fix coinbase source hash order; link target block
- Show input outpoints and drop block from spends
- Keep the stack unchanged for OP_IF/OP_NOTIF inside a false branch
- Track the script if-state with a counter of false branches
- Skip empty signatures in CHECKSIG and CHECKSIGADD
- Fail CHECKSIGADD on an invalid accumulator
- Cache the signature hash of a transaction
- Limit the number of OP_EXEC calls per input instead of the nesting depth
- Limit the script stack to 1000 elements as in bitcoin
- Cache the hashes of long stack elements during script execution
- Charge signature checks by the size of the key and the signature
- Charge every executed command one unit of the input budget
- Make hashes pay their bytes and the signature twice, drop the hash cache
- Pack/unpack 0 as empty string
- Roll back to the previous checkpoint only for a wrong block extending our branch
- Allow several bind, rpc and rest listening addresses
- Relax script limits test for pass on slow machines
- Compare the exec timing tests with a flat script instead of a fixed second
- Run OP_EXEC levels as frames of the script state instead of nested execute() calls
- Migrate database to version 18 (sqlite indexes for foreign keys)

## 0.4.6 (2026-09-30)

- Fix typo in set_stake call from REST.pm
- Add IPv6 support
- Process read-only RPC/REST requests in forked children
- Encrypt wallet private keys in the database with the wallet password
- Update comments in code
- Remove senseless check (always true) in transaction validation
- Load token_hash for inputs of standard transactions b/c we can later reuse this cached txo for tokens tx
- Fix check overflow in token transfer value
- Disable burn of tokens
- test for check tx tokens balance
- Change IF(...) to CASE WHEN ... in SQL for compatibility
- private key can be NULL in the database for watch-only addresses
- Configurable reward_addr
- Mark UTXO with data/tag
- Module QBitcoin::BlockchainParams
- Make tests executable
- Fix off-by-one POWER2 index in min_fee after an empty block
- Config option pinned-only for hidden nodes
- Segregate token UTXOs in processUtxos: exclude from native balance, group per token id
- Fix load_address_utxo to include token_hash if token_id is defined
- Add token transfer functionality and details page
- Add TokenChip component and enhance WalletCards
- Add NativeCoinIcon component and integrate into WalletCard
- Enhance token handling and UI: update styles, adjust TokenTransfer type for precision, and improve WalletCard error handling
- Implement token transfer functionality in SendTransaction feature
- Fix crash "Attempt to override already loaded txo"
- Fix warning in getblock command when requesting the genesis block
- Decrease loglevel for HTTP connection write errors from ERROR to WARNING
- Inhibit debug about dsn for each forked child
- Request transactions of pending block only when its ancestor block is received
- Do not drop pending blocks which have a pending ancestor received from another peer
- Continue pending branch when connection to the lead peer is lost
- Test for deep fork synchronization in "synced" (non-batch) mode
- Fix exception in txo cached in slashing %SEEN watch list
- Add PQ private keys to regex
- Fix validate testnet addresses
- Fix set_stake
- Switch from bitcoin testnet3 to testnet4
- Improve qbitcoin-cli error handling for HTTP 599 responses
- Fix loop in class dependencies
- Allow run node before genesis time
- Allow genesis node to stake skipped forced slots
- Announce self-generated blocks even in past slots
- Unstick sync peer selection
- Answer getblks with a tip announce when there is nothing to send
- Fix pq address in transaction input shown by RPC or REST API
- Output txo tag in RPC and REST commands
- Fix loop in modules dependency; new module QBitcoin::Wallet::UTXO
- Allow burning tokens on tx create/sign with a warning instead of error
- Improve regtest support
- Fix peer reputation decay and expire long-inactive unreachable peers
- New RPC commands getaddressinfo, listpeers, resetpeer; include_watchonly option for listmyaddresses
- Fix usage of txo tag data
- Ignore qbtc blocks and transaction until the BTC blockchain is synced
- Update readme and Dockerfile; replace node.qbitcoin.net with seed.qbitcoin.net
- Change default mysql config file to ~/.my.cnf instead of ~/my.cnf
- Derive MyAddress algo lazily from the private key
- Rescan btc blocks returning to the main chain after a reorg back
- Move tx inputs validation from validate_chain() to validate()
- Scan received btc blocks only in ascending height order
- Store txo value as integer to avoid floating point issues
- Fix the static reward calculation
- Validate slashing transactions in blocks; fix tx order
- Fix warning in new_txo() when value is undefined
- Set current protocol version in tests to avoid version mismatch errors
- Fix test/slashing-e2e.t
- Fix error rounding float amounts in fee calculation
- Fix warning "uninitialized value" on save slashing transaction
- Fix node slashing itself after a lost-on-weight block
- Fix division by zero on generating a sibling block
- Fix amount int REST create transaction output value
- Load token_hash for transaction inputs for any transaction type
- Stop dropping the native change output of token transactions; accept base-unit strings
- Use bigint for native amounts in the send flow; send them as decimal strings
- Avoid floating point in amount inputs and balance display
- Render transaction amounts as strings and sum outputs with bigint
- Handle large numbers in JSON parsing
- Fix OP_EQUAL to push canonical TRUE/FALSE; make :inN stack guards work
- Make the native ticker per-network and resolve it from the node status
- Drop the unused asset id; move the accent colour and logo size into the config
- Always render numeric fields as JSON numbers in REST/RPC responses
- Select mempool transactions for a block by ancestor-package feerate
- Evict mempool transactions by descendant score
- Extend script integers to 64 bits (8-byte sign-magnitude encoding)
- Add transaction introspection opcodes for covenants
- Add the delegated-staking covenant script and key encodings
- Add wallet storage for delegated staking: staking keys and delegations
- Track and sign delegated-staking outputs
- Distribute the stake reward with a delegate share; stake delegated UTXOs
- Add RPC commands for delegated staking
- Add the delegated-staking integration test
- Add delegated staking to the REST API
- Add delegated staking to the web wallet
- add ignore dirs to .dockerignore
- Fix exception on show slashing transaction details
- Fix false equivocation drop after the slashing tx confirms
- Fix bug in boolean parameters for RPC requests
- Add Apache-2.0 license
- Use hash160 for pre-quantum keys in staking delegation
- Fix block reward in REST API node status
- Update warnings about delegated staking related to equivocation and slashing penalties
- Close database connection in forked request handler before exit
- Fix wallet UTXO accessors in scalar context
- Exclude spent slashing transactions from the weight tx check
- Reorg for equivocation only incore blocks
- Fix cleanup slashing transactions from mempool
- slashing-mempool.t
- Cleanup %BANNED hash in slashing observe()
- Do not dial a peer whose node is already connected via another address
- Add self-announced peer hostname with background DNS verification
- Pool of pre-opened database connections for forked request handlers
- Remove "--fallback-peer" arg from docker image
- Forbid staking and re-slashing of slashing refunds
- Show the type and details of coinbase, downgrade, burn and slashing transactions
- Fix checkmultisig opcode
- Keep sigops budget with op_exec call
- Minor change in QBitcoin::Wallet::_encryptable
- Use sql transactions for set/change password
- Relax mutual modules dependency
- Fix "confirmations" in some RPC commands
- Fix command name in README.md from `importkey` to `importprivkey`
- Not write private keys to debug log in RPC responses
- Add "upgraded" to getblockheader and getblock RPC commands response
- Add token_hash to transaction sign data
- Validate falcon512 private/public key pair on import
- Wipe replaced wallet secrets from the SQLite database and WAL files
- Make deleg_pubkeyhash a pure accessor, never derived from the WIF payload
- Clarify the warning message when importing private key stored unencrypted
- Bind key-encryption AAD to the raw address column everywhere
- Pass the child pid to register_worker so reap returns pooled DB connections
- Keep the lowest pending generate_level so appends do not displace a contest
- Fire the paid-tx re-stake trigger for locally-submitted transactions too
- Contest a filled past slot immediately instead of waiting for the gen delay
- Close the generation gate on the keep-published-block decision
- Change log message about opened pooled database connection
- Fix decoderawtransaction help: the response is in/out, not Core's vin/vout
- Validate transaction token_hash attribute
- Count requests in forked handlers toward the RPC/REST connection limits
- Limit wallet password brute force with per-source exponential backoff
- Response ok for broadcast already known transaction
- Reopen the generation gate together with installing a contest target
- Increase PBKDF2_ITER to 600K according to the latest recommendations from OWASP
- Validate "Content-Type" header for POST requests in REST API
- Warn that an address can be staked on one node only
- Remove "upgraded" attribute from getblock output
- Remove code related to downgrade logic
- Add RPC command gettxspendingprevout
- REST outspends: report mempool spends with confirmation status
- Count peer reject as a failed connect, confirm outgoing connect on verack
- Fix REST.pm warnings on undefined values
- Small fix in main_loop to check the length of sendbuf
- Count synchronous connect() failures and pre-greeting read errors as failed connects
- Do not add empty output for stake transaction
- Require the best block to reach the last checkpoint before blockchain_synced
- Full validation from the last checkpoint on: drop what was received before it
- Fix delete_since_height error by one
- Make listening and accepted sockets non-blocking
- Die in the main process on a lost database connection or a failed rollback
- make ORM functions exportable for Fork.pm
- Connect only to btcnode from config file (pinned peers)
- Add groups for rpc commands
- Use Math::BigFloat to encode RPC responses
- Migrate database to version 13: add pubkey column to my_address table
- Remove pre-fork slashing code
- Database migration to version 14, delegation support
- Database migration to version 15, 20-bytes delegation pubkeyhash support
- Allow block time difference from timeslot boundary before slashing start time
- Migrate database to version 16
- Add token_hash to transaction sign_data
- Remove legacy signature handling for token transactions
- Convert old peer entries in sqlite database

## 0.4 (2026-07-02)

- First tagged version
