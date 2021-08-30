# It's highly recommended to run the docker container with volume /database mounted to external directory
# for save blockchain and wallet data on restart container
# Example for run container from this image:
# docker run --volume $(pwd)/database:/database --read-only --rm --detach -p 9555:9555 -p 127.0.0.1:9558:9558 --name qbitcoin qbitcoin
# or:
# docker run -e dbi=mysql --mount type=bind,source=/etc/qbitcoin.conf,target=/etc/qbitcoin.conf,readonly -mount type=bind,source=/var/run/mysqld/mysqld.sock,target=/var/lib/mysql.sock --rm --detach -p 9555:9555 -p 127.0.0.1:9558:9558 --name qbitcoin qbitcoin
# then you can run "docker exec qbitcoin qbitcoin-cli help"
FROM alpine:latest AS builder
LABEL stage=builder

WORKDIR /build

RUN apk add --no-cache \
    perl openssl sqlite-libs gmp \
    perl-cpanel-json-xs perl-dbi perl-dbd-sqlite perl-dbd-mysql \
    perl-http-message perl-hash-multivalue perl-params-validate \
    perl-role-tiny perl-tie-ixhash perl-cryptx

RUN apk add --no-cache \
    perl-dev make clang build-base gmp-dev \
    openssl-dev curl wget git pnpm \
    cmake samurai linux-headers perl-app-cpanminus

# Build and install liboqs from source (no apk package available)
# Only Falcon-512 and SLH-DSA-SHA2-128s are used; the other algorithms are the ones the Crypt::Liboqs::Sign tests require
# RUN ln -s -f /usr/bin/clang /usr/bin/cc
RUN git clone --depth=1 --branch 0.17.0 https://github.com/open-quantum-safe/liboqs.git /tmp/liboqs \
    && cmake -GNinja -S /tmp/liboqs -B /tmp/liboqs/build \
        -DBUILD_SHARED_LIBS=ON \
        -DCMAKE_INSTALL_PREFIX=/usr/local \
        -DCMAKE_C_COMPILER=clang \
        -DCMAKE_BUILD_TYPE=Release \
        -DOQS_BUILD_ONLY_LIB=ON \
        -DOQS_MINIMAL_BUILD="SIG_falcon_512;SIG_falcon_1024;SIG_ml_dsa_44;SIG_ml_dsa_65;SIG_ml_dsa_87;SIG_slh_dsa_pure_sha2_128s" \
    && ninja -C /tmp/liboqs/build \
    && ninja -C /tmp/liboqs/build install/strip \
    && rm -rf /tmp/liboqs

# cpanm, not cpan: cpan keeps the whole CPAN index in memory (about 500M) and gets killed on a small podman machine
RUN cpanm Encode::Base58::GMP Math::GMPz Crypt::PK::ECC::Schnorr Crypt::Liboqs::Sign Crypt::Digest::Scrypt

# Run tests
RUN apk add --no-cache perl-test-mockmodule
COPY . /qbitcoin
RUN cd /qbitcoin; make test || exit 1
# Check the MARIADB_TLS_DISABLE_PEER_VERIFICATION workaround for the final image: it must still be needed and must work
RUN cd /qbitcoin; \
    if perl test/docker/mysql-tls-check.pl; then \
      echo "mariadb-connector-c connects to a non-TLS server by itself now, remove MARIADB_TLS_DISABLE_PEER_VERIFICATION from the final image" >&2; \
      exit 1; \
    fi; \
    MARIADB_TLS_DISABLE_PEER_VERIFICATION=1 perl test/docker/mysql-tls-check.pl || exit 1
RUN cd /qbitcoin/admin; CI=true make || exit 1
RUN cd /qbitcoin; rm -rf test systemd Dockerfile Makefile admin/Makefile admin/src admin/node_modules
RUN apk del --no-cache perl-test-mockmodule

# Final minimized image
FROM alpine:latest

WORKDIR /database

RUN apk add --no-cache \
    perl openssl sqlite-libs gmp \
    perl-cpanel-json-xs perl-dbd-sqlite perl-dbd-mysql perl-dbi \
    perl-http-message perl-hash-multivalue perl-params-validate \
    perl-role-tiny perl-tie-ixhash perl-cryptx busybox-extras

COPY --from=builder /usr/local/lib/perl5 /usr/local/lib/perl5
COPY --from=builder /usr/local/share/perl5 /usr/local/share/perl5
# Only the soname file: a glob would copy each symlink as a full copy of the library
COPY --from=builder /usr/local/lib/liboqs.so.10 /usr/local/lib/
COPY --from=builder /qbitcoin /qbitcoin
RUN { \
  echo "#! /bin/sh"; \
  echo '\
  if [ "${dbi}" = "sqlite" ]; then \
    if mount | grep -q " on /database "; then :; \
    else \
      echo "Please mount /database as an external volume" >&2; \
      exit 1; \
    fi; \
  elif [ "${dbi}" = "mysql" ]; then \
    if mount | grep -q " on /var/lib/mysql.sock " && mount | grep -q " on /etc/qbitcoin.conf "; then :; \
    else \
      echo "Please mount /var/lib/mysql.sock and /etc/qbitcoin.conf as external files" >&2; \
      exit 1; \
    fi; \
  else \
    echo "Unsupported dbi ${dbi}, choose sqlite or mysql" >&2; \
    exit 1; \
  fi; \
  /bin/busybox-extras httpd -p 9558 -u nobody -c /qbitcoin/admin/etc/httpd.conf; \
  /qbitcoin/bin/qbitcoin-init --dbi=${dbi} --database=${database} /qbitcoin/db && \
  notify_args=""; \
  if [ -n "${notify_url}" ]; then \
    url_args=""; \
    IFS=","; for u in ${notify_url}; do \
      url_args="${url_args} --url=${u}"; \
    done; unset IFS; \
    /qbitcoin/bin/qbitcoin-notify --source-udp=9554 ${url_args} --verbose & \
    notify_args="--notify-udp=127.0.0.1:9554"; \
  fi; \
  exec /qbitcoin/bin/qbitcoind \
      --dbi=${dbi} \
      --database=${database} \
      --rest="127.0.0.1:9557" \
      --log=/dev/null \
      --verbose ${debug:+$( [ "$debug" = "0" ] || echo --debug )} \
      ${notify_args:+${notify_args}} \
      $@'; \
  } > /qbitcoin/bin/run-qbitcoin.sh \
  && chmod +x /qbitcoin/bin/run-qbitcoin.sh

ENV PERL5LIB=/qbitcoin/lib
ENV PATH=${PATH}:/qbitcoin/bin
ENV dbi=sqlite
ENV database=qbitcoin
ENV debug=
ENV notify_url=
# Workaround mariadb-connector-c 3.4+ (alpine >= 3.23) which requires TLS by default and refuses
# to connect to a server without SSL, even over a unix socket; the builder stage checks whether it is still needed
ENV MARIADB_TLS_DISABLE_PEER_VERIFICATION=1

ENTRYPOINT ["/qbitcoin/bin/run-qbitcoin.sh"]

EXPOSE 9555 9556 9558
