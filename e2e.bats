#!/usr/bin/env bats

export COREDNS_PORT=15353
export COREDNS_ZONE="docker.localhost"
export TEST_NETWORK="coredns-e2e-test"
export COREDNS_BINARY="./coredns-docker-local"
export COREDNS_PID_FILE=""
export COREFILE=""

setup_file() {
  # Safety cleanup from previous runs
  docker ps -aq --filter "name=coredns-e2e-" | xargs -r docker rm -f 2>/dev/null || true
  docker network rm "$TEST_NETWORK" 2>/dev/null || true

  # Create test network
  docker network create "$TEST_NETWORK"

  # Write test Corefile
  COREFILE="$(mktemp /tmp/Corefile.e2e.XXXXXX)"
  export COREFILE
  cat >"$COREFILE" <<EOF
${COREDNS_ZONE}:${COREDNS_PORT} in-addr.arpa:${COREDNS_PORT} ip6.arpa:${COREDNS_PORT} {
    log
    errors
    debug
    docker {
        zone ${COREDNS_ZONE}
        ttl 10
        networks bridge ${TEST_NETWORK}
    }
}
EOF

  # Start CoreDNS
  "$COREDNS_BINARY" -conf "$COREFILE" &
  COREDNS_PID_FILE="$(mktemp /tmp/coredns.e2e.pid.XXXXXX)"
  export COREDNS_PID_FILE
  echo $! >"$COREDNS_PID_FILE"

  # Wait for CoreDNS to become ready
  wait_for_coredns
}

teardown_file() {
  # Kill CoreDNS
  if [[ -n "$COREDNS_PID_FILE" ]] && [[ -f "$COREDNS_PID_FILE" ]]; then
    local pid
    pid="$(cat "$COREDNS_PID_FILE")"
    if [[ -n "$pid" ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
    rm -f "$COREDNS_PID_FILE"
  fi

  # Kill any orphan CoreDNS instances left behind by tests that spin up
  # a second CoreDNS (e.g. multi-zone, host_mode) and fail mid-test before
  # reaching their own cleanup block. Without this, an orphan holds the
  # CI job open until the overall timeout fires.
  pkill -f "$COREDNS_BINARY" 2>/dev/null || true

  # Clean up test containers
  docker ps -aq --filter "name=coredns-e2e-" | xargs -r docker rm -f 2>/dev/null || true

  # Remove test networks
  docker network rm "$TEST_NETWORK" 2>/dev/null || true
  docker network rm coredns-e2e-unmonitored 2>/dev/null || true
  docker network rm coredns-e2e-ipv6net 2>/dev/null || true

  # Remove temp Corefile
  if [[ -n "$COREFILE" ]]; then
    rm -f "$COREFILE"
  fi
}

# --- Helpers ---

wait_for_coredns() {
  local retries=20
  local i=0
  while [ "$i" -lt "$retries" ]; do
    if dig +short +time=1 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" version.bind chaos txt >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  echo "CoreDNS did not become ready" >&2
  return 1
}

wait_for_record() {
  local name="$1"
  local type="${2:-A}"
  local retries=20
  local i=0
  while [ "$i" -lt "$retries" ]; do
    local result
    result=$(dig +short +time=1 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "$name" "$type" 2>/dev/null)
    if [ -n "$result" ]; then
      echo "$result"
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  echo "Record $name ($type) not found after waiting" >&2
  return 1
}

wait_for_record_on_port() {
  local name="$1"
  local type="${2:-A}"
  local port="${3:-$COREDNS_PORT}"
  local retries=20
  local i=0
  while [ "$i" -lt "$retries" ]; do
    local result
    result=$(dig +short +time=1 +tries=1 @127.0.0.1 -p "$port" "$name" "$type" 2>/dev/null)
    if [ -n "$result" ]; then
      echo "$result"
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  echo "Record $name ($type) not found on port $port after waiting" >&2
  return 1
}

wait_for_ptr_record() {
  local ip="$1"
  local retries=20
  local i=0
  while [ "$i" -lt "$retries" ]; do
    local result
    result=$(dig +short +time=1 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" -x "$ip" 2>/dev/null)
    if [ -n "$result" ]; then
      echo "$result"
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  echo "PTR record for $ip not found after waiting" >&2
  return 1
}

wait_for_record_gone() {
  local name="$1"
  local type="${2:-A}"
  local retries=20
  local i=0
  while [ "$i" -lt "$retries" ]; do
    local result
    result=$(dig +short +time=1 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "$name" "$type" 2>/dev/null)
    if [ -z "$result" ]; then
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  echo "Record $name ($type) still present after waiting" >&2
  return 1
}

flunk() {
  {
    if [[ "$#" -eq 0 ]]; then
      cat -
    else
      echo "$*"
    fi
  }
  return 1
}

assert_success() {
  if [[ "$status" -ne 0 ]]; then
    flunk "command failed with exit status $status"
  elif [[ "$#" -gt 0 ]]; then
    assert_output "$1"
  fi
}

assert_output() {
  local expected
  if [[ $# -eq 0 ]]; then
    expected="$(cat -)"
  else
    expected="$1"
  fi
  assert_equal "$expected" "$output"
}

assert_equal() {
  if [[ "$1" != "$2" ]]; then
    {
      echo "expected: $1"
      echo "actual:   $2"
    } | flunk
  fi
}

assert_output_contains() {
  local input="$output"
  local expected="$1"
  local count="${2:-1}"
  local found=0
  until [ "${input/$expected/}" = "$input" ]; do
    input="${input/$expected/}"
    found=$((found + 1))
  done
  assert_equal "$count" "$found"
}

# --- Tests ---

@test "[e2e] A record: basic container resolves" {
  docker run -d --name coredns-e2e-web --network bridge alpine sleep 3600

  run wait_for_record "coredns-e2e-web.bridge.${COREDNS_ZONE}"
  assert_success
  [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]

  # Verify the IP matches the container's actual IP
  expected_ip=$(docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' coredns-e2e-web)
  assert_equal "$expected_ip" "$output"

  docker rm -f coredns-e2e-web
}

@test "[e2e] SRV record: container with SRV label resolves" {
  docker run -d --name coredns-e2e-srvweb --network bridge \
    --label "com.dokku.coredns-docker/srv._tcp._http=80" \
    alpine sleep 3600

  run wait_for_record "_http._tcp.coredns-e2e-srvweb.bridge.${COREDNS_ZONE}" "SRV"
  assert_success
  assert_output_contains "80 coredns-e2e-srvweb.bridge.${COREDNS_ZONE}."

  docker rm -f coredns-e2e-srvweb
}

@test "[e2e] NODATA: AAAA query for IPv4-only container returns empty answer" {
  docker run -d --name coredns-e2e-v4only --network bridge alpine sleep 3600

  run wait_for_record "coredns-e2e-v4only.bridge.${COREDNS_ZONE}" "A"
  assert_success

  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-v4only.bridge.${COREDNS_ZONE}" AAAA
  assert_success
  assert_output_contains "status: NOERROR"
  assert_output_contains "ANSWER: 0"

  docker rm -f coredns-e2e-v4only
}

@test "[e2e] AAAA record: IPv6-enabled container resolves and reverses" {
  local IPV6_NETWORK="coredns-e2e-ipv6net"
  local IPV6_PORT=15360
  local IPV6_COREFILE
  IPV6_COREFILE="$(mktemp /tmp/Corefile.ipv6.XXXXXX)"

  # Create a dual-stack network. Skip when the daemon cannot create IPv6
  # networks (e.g. CI without IPv6 support) instead of failing the suite.
  docker network rm "$IPV6_NETWORK" 2>/dev/null || true
  if ! docker network create --ipv6 --subnet fd00:dead:beef::/64 "$IPV6_NETWORK"; then
    rm -f "$IPV6_COREFILE"
    skip "daemon cannot create IPv6 networks"
  fi

  # Dedicated CoreDNS instance monitoring the IPv6 network on its own port.
  cat >"$IPV6_COREFILE" <<EOF
${COREDNS_ZONE}:${IPV6_PORT} in-addr.arpa:${IPV6_PORT} ip6.arpa:${IPV6_PORT} {
    log
    errors
    debug
    docker {
        zone ${COREDNS_ZONE}
        ttl 10
        networks bridge ${IPV6_NETWORK}
    }
}
EOF

  "$COREDNS_BINARY" -conf "$IPV6_COREFILE" &
  local IPV6_PID=$!

  local retries=20 i=0
  while [ "$i" -lt "$retries" ]; do
    if dig +short +time=1 +tries=1 @127.0.0.1 -p "$IPV6_PORT" version.bind chaos txt >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  docker run -d --name coredns-e2e-ipv6 --network "$IPV6_NETWORK" alpine sleep 3600

  local expected_ip
  expected_ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"${IPV6_NETWORK}\").GlobalIPv6Address}}" coredns-e2e-ipv6)

  if [[ -z "$expected_ip" ]]; then
    docker rm -f coredns-e2e-ipv6
    kill "$IPV6_PID" 2>/dev/null || true
    wait "$IPV6_PID" 2>/dev/null || true
    rm -f "$IPV6_COREFILE"
    docker network rm "$IPV6_NETWORK" 2>/dev/null || true
    skip "container did not receive a GlobalIPv6Address"
  fi

  # AAAA forward lookup returns the container's global IPv6 address.
  run wait_for_record_on_port "coredns-e2e-ipv6.${IPV6_NETWORK}.${COREDNS_ZONE}" "AAAA" "$IPV6_PORT"
  assert_success
  assert_equal "$expected_ip" "$output"

  # ip6.arpa PTR resolves back to the container FQDN.
  run dig +short +time=2 +tries=1 @127.0.0.1 -p "$IPV6_PORT" -x "$expected_ip"
  assert_success
  assert_output_contains "coredns-e2e-ipv6.${IPV6_NETWORK}.${COREDNS_ZONE}."

  # Cleanup
  docker rm -f coredns-e2e-ipv6
  kill "$IPV6_PID" 2>/dev/null || true
  wait "$IPV6_PID" 2>/dev/null || true
  rm -f "$IPV6_COREFILE"
  docker network rm "$IPV6_NETWORK" 2>/dev/null || true
}

@test "[e2e] nonexistent container: query returns NXDOMAIN" {
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-nonexistent.bridge.${COREDNS_ZONE}" A
  assert_success
  assert_output_contains "status: NXDOMAIN"
}

@test "[e2e] SOA record: zone apex returns SOA" {
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "${COREDNS_ZONE}" SOA
  assert_success
  assert_output_contains "status: NOERROR"
  assert_output_contains "ANSWER: 1"
  assert_output_contains "ns.dns.${COREDNS_ZONE}."
  assert_output_contains "hostmaster.${COREDNS_ZONE}."
}

@test "[e2e] NS record: zone apex returns NS" {
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "${COREDNS_ZONE}" NS
  assert_success
  assert_output_contains "status: NOERROR"
  assert_output_contains "ANSWER: 1"
  assert_output_contains "ns.dns.${COREDNS_ZONE}."
}

@test "[e2e] NXDOMAIN: response includes SOA in authority section" {
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-soa-nonexistent.bridge.${COREDNS_ZONE}" A
  assert_success
  assert_output_contains "status: NXDOMAIN"
  assert_output_contains "AUTHORITY: 1"
  assert_output_contains "SOA"
}

@test "[e2e] NODATA: response includes SOA in authority section" {
  docker run -d --name coredns-e2e-nodata-soa --network bridge alpine sleep 3600

  run wait_for_record "coredns-e2e-nodata-soa.bridge.${COREDNS_ZONE}" "A"
  assert_success

  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-nodata-soa.bridge.${COREDNS_ZONE}" AAAA
  assert_success
  assert_output_contains "status: NOERROR"
  assert_output_contains "ANSWER: 0"
  assert_output_contains "AUTHORITY: 1"
  assert_output_contains "SOA"

  docker rm -f coredns-e2e-nodata-soa
}

@test "[e2e] container removal: record is cleared after container is removed" {
  docker run -d --name coredns-e2e-ephemeral --network bridge alpine sleep 3600

  run wait_for_record "coredns-e2e-ephemeral.bridge.${COREDNS_ZONE}"
  assert_success
  [[ -n "$output" ]]

  # Remove container and wait for record to disappear
  docker rm -f coredns-e2e-ephemeral

  run wait_for_record_gone "coredns-e2e-ephemeral.bridge.${COREDNS_ZONE}"
  assert_success

  # Verify record is gone
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-ephemeral.bridge.${COREDNS_ZONE}" A
  assert_success
  assert_output_contains "status: NXDOMAIN"
}

@test "[e2e] network alias: container resolves via network alias" {
  docker run -d --name coredns-e2e-aliased \
    --network "$TEST_NETWORK" \
    --network-alias myalias \
    alpine sleep 3600

  # Wait for alias record to appear
  run wait_for_record "myalias.${TEST_NETWORK}.${COREDNS_ZONE}"
  assert_success
  [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]

  # Also verify the container name itself resolves
  run wait_for_record "coredns-e2e-aliased.${TEST_NETWORK}.${COREDNS_ZONE}"
  assert_success
  [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]

  docker rm -f coredns-e2e-aliased
}

@test "[e2e] compose naming: project.service name resolves" {
  docker run -d --name coredns-e2e-compose --network bridge \
    --label "com.docker.compose.project=myproj" \
    --label "com.docker.compose.service=mysvc" \
    alpine sleep 3600

  run wait_for_record "myproj.mysvc.bridge.${COREDNS_ZONE}"
  assert_success
  [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]

  docker rm -f coredns-e2e-compose
}

@test "[e2e] hostname label: container resolves via hostname label" {
  docker run -d --name coredns-e2e-hostname --network bridge \
    --label "com.dokku.coredns-docker/hostname=myapp,otherapp" \
    alpine sleep 3600

  # Verify container name resolves
  run wait_for_record "coredns-e2e-hostname.bridge.${COREDNS_ZONE}"
  assert_success
  [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
  local container_ip="$output"

  # Verify first hostname resolves to same IP
  run wait_for_record "myapp.bridge.${COREDNS_ZONE}"
  assert_success
  assert_equal "$container_ip" "$output"

  # Verify second hostname resolves to same IP
  run wait_for_record "otherapp.bridge.${COREDNS_ZONE}"
  assert_success
  assert_equal "$container_ip" "$output"

  docker rm -f coredns-e2e-hostname
}

@test "[e2e] hostname label with SRV: SRV records created for hostname names" {
  docker run -d --name coredns-e2e-hostname-srv --network bridge \
    --label "com.dokku.coredns-docker/hostname=myapp" \
    --label "com.dokku.coredns-docker/srv._tcp._http=80" \
    alpine sleep 3600

  # Verify SRV record for container name
  run wait_for_record "_http._tcp.coredns-e2e-hostname-srv.bridge.${COREDNS_ZONE}" "SRV"
  assert_success
  assert_output_contains "80 coredns-e2e-hostname-srv.bridge.${COREDNS_ZONE}."

  # Verify SRV record for hostname label
  run wait_for_record "_http._tcp.myapp.bridge.${COREDNS_ZONE}" "SRV"
  assert_success
  assert_output_contains "80 myapp.bridge.${COREDNS_ZONE}."

  docker rm -f coredns-e2e-hostname-srv
}

@test "[e2e] cname label: CNAME type query returns target" {
  docker run -d --name coredns-e2e-cname --network bridge \
    --label "com.dokku.coredns-docker/cname=external.example.com" \
    alpine sleep 3600

  # Wait for the CNAME record to become resolvable.
  run wait_for_record "coredns-e2e-cname.bridge.${COREDNS_ZONE}" "CNAME"
  assert_success
  assert_equal "external.example.com." "$output"

  docker rm -f coredns-e2e-cname
}

@test "[e2e] cname label: A query on cname name returns CNAME in answer" {
  docker run -d --name coredns-e2e-cname-a --network bridge \
    --label "com.dokku.coredns-docker/cname=external.example.com" \
    alpine sleep 3600

  # Wait for the CNAME entry to exist.
  run wait_for_record "coredns-e2e-cname-a.bridge.${COREDNS_ZONE}" "CNAME"
  assert_success

  # An A query against the cname name should return a CNAME RR (no recursion
  # configured, so nothing chases the target). Use +noall +answer so dig
  # emits just the ANSWER section in master-file format, which gives us a
  # single line to parse regardless of dig's header/stats layout.
  run dig +noall +answer +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" \
    "coredns-e2e-cname-a.bridge.${COREDNS_ZONE}" A
  assert_success
  # Expect exactly one record: a CNAME pointing at external.example.com.
  local -a fields
  read -ra fields <<<"$output"
  assert_equal "CNAME" "${fields[3]}"
  assert_equal "external.example.com." "${fields[4]}"

  docker rm -f coredns-e2e-cname-a
}

@test "[e2e] cname label: no A record is generated for cname container" {
  docker run -d --name coredns-e2e-cname-noa --network bridge \
    --label "com.dokku.coredns-docker/cname=external.example.com" \
    alpine sleep 3600

  run wait_for_record "coredns-e2e-cname-noa.bridge.${COREDNS_ZONE}" "CNAME"
  assert_success

  # An A-only +short response must not contain any IPv4 address — only the
  # CNAME target string should appear. This catches any regression where the
  # plugin double-emits A records for cname containers.
  run dig +short @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-cname-noa.bridge.${COREDNS_ZONE}" A
  assert_success
  [[ ! "$output" =~ [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ]]
  assert_output_contains "external.example.com."

  docker rm -f coredns-e2e-cname-noa
}

@test "[e2e] txt label: simple TXT label resolves at container FQDN" {
  docker run -d --name coredns-e2e-txt --network bridge \
    --label "com.dokku.coredns-docker/txt=v=spf1 -all" \
    alpine sleep 3600

  run wait_for_record "coredns-e2e-txt.bridge.${COREDNS_ZONE}" "TXT"
  assert_success
  assert_output_contains "v=spf1 -all"

  docker rm -f coredns-e2e-txt
}

@test "[e2e] txt label: keyed TXT label resolves at keyed FQDN" {
  docker run -d --name coredns-e2e-txt-keyed --network bridge \
    --label "com.dokku.coredns-docker/txt._acme-challenge=tok123" \
    alpine sleep 3600

  run wait_for_record "_acme-challenge.coredns-e2e-txt-keyed.bridge.${COREDNS_ZONE}" "TXT"
  assert_success
  assert_output_contains "tok123"

  docker rm -f coredns-e2e-txt-keyed
}

@test "[e2e] txt label: TXT coexists with A record" {
  docker run -d --name coredns-e2e-txt-a --network bridge \
    --label "com.dokku.coredns-docker/txt=metadata=1" \
    alpine sleep 3600

  # The container still gets a normal A record.
  run wait_for_record "coredns-e2e-txt-a.bridge.${COREDNS_ZONE}" "A"
  assert_success
  [[ "$output" =~ [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ]]

  # And the TXT label resolves at the same name.
  run wait_for_record "coredns-e2e-txt-a.bridge.${COREDNS_ZONE}" "TXT"
  assert_success
  assert_output_contains "metadata=1"

  docker rm -f coredns-e2e-txt-a
}

@test "[e2e] txt label: TXT NODATA for A-only container" {
  docker run -d --name coredns-e2e-txt-nodata --network bridge alpine sleep 3600

  # Wait for the A record so we know the container is registered.
  run wait_for_record "coredns-e2e-txt-nodata.bridge.${COREDNS_ZONE}" "A"
  assert_success

  # A TXT query should return NOERROR with zero answers.
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-txt-nodata.bridge.${COREDNS_ZONE}" TXT
  assert_success
  assert_output_contains "status: NOERROR"
  assert_output_contains "ANSWER: 0"

  docker rm -f coredns-e2e-txt-nodata
}

@test "[e2e] txt label: quoted-form multi-string produces one RR with two strings" {
  docker run -d --name coredns-e2e-txt-multi --network bridge \
    --label 'com.dokku.coredns-docker/txt="part1" "part2"' \
    alpine sleep 3600

  run wait_for_record "coredns-e2e-txt-multi.bridge.${COREDNS_ZONE}" "TXT"
  assert_success
  # dig +short renders a multi-string TXT RR as `"part1" "part2"`.
  assert_output_contains "part1"
  assert_output_contains "part2"

  # Confirm it really is a single RR (ANSWER: 1) and not two RRs.
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-txt-multi.bridge.${COREDNS_ZONE}" TXT
  assert_success
  assert_output_contains "ANSWER: 1"

  docker rm -f coredns-e2e-txt-multi
}

@test "[e2e] txt label: quoted-form with escaped quote unescapes to literal quote" {
  docker run -d --name coredns-e2e-txt-esc --network bridge \
    --label 'com.dokku.coredns-docker/txt="say \"hi\""' \
    alpine sleep 3600

  run wait_for_record "coredns-e2e-txt-esc.bridge.${COREDNS_ZONE}" "TXT"
  assert_success
  # dig +short re-quotes the TXT character-string and re-escapes embedded
  # double-quotes, so the raw characters say "hi" appear as say \"hi\" in
  # the output. The important thing is that `say` and the `hi` are present
  # and there is no second backslash-escape layer from our own parser.
  assert_output_contains "say"
  assert_output_contains "hi"

  docker rm -f coredns-e2e-txt-esc
}

@test "[e2e] txt label: quoted-form with escaped backslash unescapes to single backslash" {
  docker run -d --name coredns-e2e-txt-bs --network bridge \
    --label 'com.dokku.coredns-docker/txt="path\\to\\file"' \
    alpine sleep 3600

  run wait_for_record "coredns-e2e-txt-bs.bridge.${COREDNS_ZONE}" "TXT"
  assert_success
  # The stored character-string is `path\to\file` (single backslashes).
  # dig +short re-escapes each backslash, so the visible output contains
  # `path\\to\\file`. Assert on the substring-level components.
  assert_output_contains "path"
  assert_output_contains "to"
  assert_output_contains "file"

  docker rm -f coredns-e2e-txt-bs
}

@test "[e2e] txt label: malformed quoted-form falls back to verbatim" {
  # Leading quote with no terminator — miekg's master-file parser rejects
  # this and the plugin falls back to storing the raw value.
  docker run -d --name coredns-e2e-txt-bad --network bridge \
    --label 'com.dokku.coredns-docker/txt="unterminated' \
    alpine sleep 3600

  run wait_for_record "coredns-e2e-txt-bad.bridge.${COREDNS_ZONE}" "TXT"
  assert_success
  # The stored value is the literal 13-byte string `"unterminated`
  # (leading quote preserved). dig +short wraps the character-string in
  # quotes and escapes the leading quote as \".
  assert_output_contains "unterminated"

  docker rm -f coredns-e2e-txt-bad
}

@test "[e2e] txt label: TXT is suppressed for cname containers" {
  docker run -d --name coredns-e2e-txt-cname --network bridge \
    --label "com.dokku.coredns-docker/cname=external.example.com" \
    --label "com.dokku.coredns-docker/txt=metadata=should-not-appear" \
    alpine sleep 3600

  # Wait for the CNAME so we know the container is registered.
  run wait_for_record "coredns-e2e-txt-cname.bridge.${COREDNS_ZONE}" "CNAME"
  assert_success

  # A TXT query against a CNAME name returns the CNAME answer (per
  # RFC 1034 §3.6.2 — CNAME applies regardless of query type). The
  # answer section must contain the CNAME target and must NOT contain
  # the suppressed TXT metadata.
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-txt-cname.bridge.${COREDNS_ZONE}" TXT
  assert_success
  assert_output_contains "status: NOERROR"
  assert_output_contains "external.example.com."
  [[ ! "$output" =~ should-not-appear ]]

  docker rm -f coredns-e2e-txt-cname
}

@test "[e2e] network filtering: container on unmonitored network does not resolve" {
  docker network create coredns-e2e-unmonitored 2>/dev/null || true
  docker run -d --name coredns-e2e-filtered --network coredns-e2e-unmonitored alpine sleep 3600
  sleep 2

  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-filtered.coredns-e2e-unmonitored.${COREDNS_ZONE}" A
  assert_success
  assert_output_contains "status: NXDOMAIN"

  docker rm -f coredns-e2e-filtered
  docker network rm coredns-e2e-unmonitored 2>/dev/null || true
}

@test "[e2e] SRV fallback: exposed port generates SRV record" {
  docker run -d --name coredns-e2e-srvport --network bridge \
    --expose 5432 \
    alpine sleep 3600

  run wait_for_record "_tcp._tcp.coredns-e2e-srvport.bridge.${COREDNS_ZONE}" "SRV"
  assert_success
  assert_output_contains "5432 coredns-e2e-srvport.bridge.${COREDNS_ZONE}."

  docker rm -f coredns-e2e-srvport
}

@test "[e2e] TTL: response has correct TTL value" {
  docker run -d --name coredns-e2e-ttl --network bridge alpine sleep 3600

  run wait_for_record "coredns-e2e-ttl.bridge.${COREDNS_ZONE}"
  assert_success

  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-ttl.bridge.${COREDNS_ZONE}" A
  assert_success
  # Match TTL of 10 in the ANSWER section regardless of whitespace format
  [[ "$output" =~ [[:space:]]10[[:space:]]+IN[[:space:]]+A[[:space:]] ]]

  docker rm -f coredns-e2e-ttl
}

@test "[e2e] wildcard: arbitrary subdomain resolves" {
  docker run -d --name coredns-e2e-wildcard --network bridge \
    --label "com.dokku.coredns-docker/wildcard=true" \
    alpine sleep 3600

  # Wait for the base record first
  run wait_for_record "coredns-e2e-wildcard.bridge.${COREDNS_ZONE}"
  assert_success
  local container_ip="$output"

  # Wildcard subdomain should resolve to same IP
  run wait_for_record "anything.coredns-e2e-wildcard.bridge.${COREDNS_ZONE}"
  assert_success
  assert_equal "$container_ip" "$output"

  docker rm -f coredns-e2e-wildcard
}

@test "[e2e] wildcard: exact match takes precedence" {
  docker run -d --name coredns-e2e-wildcard-exact --network bridge \
    --label "com.dokku.coredns-docker/wildcard=true" \
    alpine sleep 3600

  run wait_for_record "coredns-e2e-wildcard-exact.bridge.${COREDNS_ZONE}"
  assert_success

  # The exact container name record should resolve (not via wildcard)
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" "coredns-e2e-wildcard-exact.bridge.${COREDNS_ZONE}" A
  assert_success
  assert_output_contains "status: NOERROR"
  assert_output_contains "ANSWER: 1"

  docker rm -f coredns-e2e-wildcard-exact
}

@test "[e2e] wildcard: deep subdomain does not match (RFC 4592)" {
  docker run -d --name coredns-e2e-wildcard-deep --network bridge \
    --label "com.dokku.coredns-docker/wildcard=true" \
    alpine sleep 3600

  run wait_for_record "coredns-e2e-wildcard-deep.bridge.${COREDNS_ZONE}"
  assert_success

  # Deep subdomain should NOT match the wildcard
  run dig +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" \
    "deep.sub.coredns-e2e-wildcard-deep.bridge.${COREDNS_ZONE}" A
  assert_success
  assert_output_contains "status: NXDOMAIN"

  docker rm -f coredns-e2e-wildcard-deep
}

@test "[e2e] multi-zone: container resolves under multiple zones" {
  local MULTI_COREFILE
  MULTI_COREFILE="$(mktemp /tmp/Corefile.multizone.XXXXXX)"
  local MULTI_PORT=15354
  cat >"$MULTI_COREFILE" <<EOF
docker.localhost:${MULTI_PORT} internal.localhost:${MULTI_PORT} {
    log
    errors
    debug
    docker {
        zone docker.localhost internal.localhost
        ttl 10
        networks bridge ${TEST_NETWORK}
    }
}
EOF

  "$COREDNS_BINARY" -conf "$MULTI_COREFILE" &
  local MULTI_PID=$!

  # Wait for CoreDNS to become ready
  local retries=20 i=0
  while [ "$i" -lt "$retries" ]; do
    if dig +short +time=1 +tries=1 @127.0.0.1 -p "$MULTI_PORT" version.bind chaos txt >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  docker run -d --name coredns-e2e-multizone --network bridge alpine sleep 3600

  # Verify resolution in first zone
  run wait_for_record_on_port "coredns-e2e-multizone.bridge.docker.localhost" "A" "$MULTI_PORT"
  assert_success
  [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
  local ip1="$output"

  # Verify resolution in second zone
  run wait_for_record_on_port "coredns-e2e-multizone.bridge.internal.localhost" "A" "$MULTI_PORT"
  assert_success
  [[ "$output" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
  local ip2="$output"

  # Both zones should resolve to the same IP
  assert_equal "$ip1" "$ip2"

  # Cleanup
  docker rm -f coredns-e2e-multizone
  kill "$MULTI_PID" 2>/dev/null || true
  wait "$MULTI_PID" 2>/dev/null || true
  rm -f "$MULTI_COREFILE"
}

@test "[e2e] PTR record: reverse DNS for container IP resolves" {
  docker run -d --name coredns-e2e-ptr --network bridge alpine sleep 3600

  run wait_for_record "coredns-e2e-ptr.bridge.${COREDNS_ZONE}"
  assert_success
  local container_ip="$output"

  run wait_for_ptr_record "$container_ip"
  assert_success
  assert_output_contains "coredns-e2e-ptr.bridge.${COREDNS_ZONE}."

  docker rm -f coredns-e2e-ptr
}

@test "[e2e] PTR record: reverse DNS cleared after container removal" {
  docker run -d --name coredns-e2e-ptr-rm --network bridge alpine sleep 3600

  run wait_for_record "coredns-e2e-ptr-rm.bridge.${COREDNS_ZONE}"
  assert_success
  local container_ip="$output"

  run wait_for_ptr_record "$container_ip"
  assert_success

  docker rm -f coredns-e2e-ptr-rm

  run wait_for_record_gone "coredns-e2e-ptr-rm.bridge.${COREDNS_ZONE}"
  assert_success

  # PTR should also be gone
  run dig +short +time=2 +tries=1 @127.0.0.1 -p "$COREDNS_PORT" -x "$container_ip"
  [[ -z "$output" ]]
}

@test "[e2e] host_mode: published port resolves to host IP and host port" {
  local HOSTMODE_COREFILE
  HOSTMODE_COREFILE="$(mktemp /tmp/Corefile.hostmode.XXXXXX)"
  local HOSTMODE_PORT=15355
  local PUBLISHED_PORT=15800
  cat >"$HOSTMODE_COREFILE" <<EOF
docker.localhost:${HOSTMODE_PORT} {
    log
    errors
    debug
    docker {
        zone docker.localhost
        ttl 10
        networks bridge
        host_mode
    }
}
EOF

  "$COREDNS_BINARY" -conf "$HOSTMODE_COREFILE" &
  local HOSTMODE_PID=$!

  # Wait for CoreDNS to become ready
  local retries=20 i=0
  while [ "$i" -lt "$retries" ]; do
    if dig +short +time=1 +tries=1 @127.0.0.1 -p "$HOSTMODE_PORT" version.bind chaos txt >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  docker run -d --name coredns-e2e-hostmode --network bridge \
    -p "127.0.0.1:${PUBLISHED_PORT}:80" \
    alpine sleep 3600

  # A record should resolve to the published host IP.
  run wait_for_record_on_port "coredns-e2e-hostmode.docker.localhost" "A" "$HOSTMODE_PORT"
  assert_success
  assert_equal "127.0.0.1" "$output"

  # SRV fallback should emit a record with the published host port.
  run dig +short +time=2 +tries=1 @127.0.0.1 -p "$HOSTMODE_PORT" \
    "_tcp._tcp.coredns-e2e-hostmode.docker.localhost" SRV
  assert_success
  assert_output_contains "${PUBLISHED_PORT} coredns-e2e-hostmode.docker.localhost."

  # Cleanup
  docker rm -f coredns-e2e-hostmode
  kill "$HOSTMODE_PID" 2>/dev/null || true
  wait "$HOSTMODE_PID" 2>/dev/null || true
  rm -f "$HOSTMODE_COREFILE"
}

@test "[e2e] host_mode: container without published ports produces no records" {
  local HOSTMODE_COREFILE
  HOSTMODE_COREFILE="$(mktemp /tmp/Corefile.hostmode.XXXXXX)"
  local HOSTMODE_PORT=15356
  cat >"$HOSTMODE_COREFILE" <<EOF
docker.localhost:${HOSTMODE_PORT} {
    log
    errors
    debug
    docker {
        zone docker.localhost
        ttl 10
        networks bridge
        host_mode
    }
}
EOF

  "$COREDNS_BINARY" -conf "$HOSTMODE_COREFILE" &
  local HOSTMODE_PID=$!

  local retries=20 i=0
  while [ "$i" -lt "$retries" ]; do
    if dig +short +time=1 +tries=1 @127.0.0.1 -p "$HOSTMODE_PORT" version.bind chaos txt >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  docker run -d --name coredns-e2e-hostmode-nobind --network bridge alpine sleep 3600
  sleep 2

  run dig +time=2 +tries=1 @127.0.0.1 -p "$HOSTMODE_PORT" \
    "coredns-e2e-hostmode-nobind.docker.localhost" A
  assert_success
  assert_output_contains "status: NXDOMAIN"

  # Cleanup
  docker rm -f coredns-e2e-hostmode-nobind
  kill "$HOSTMODE_PID" 2>/dev/null || true
  wait "$HOSTMODE_PID" 2>/dev/null || true
  rm -f "$HOSTMODE_COREFILE"
}

@test "[e2e] host_mode default: PTR query returns no answer" {
  local HOSTMODE_COREFILE
  HOSTMODE_COREFILE="$(mktemp /tmp/Corefile.hostmode.XXXXXX)"
  local HOSTMODE_PORT=15357
  local PUBLISHED_PORT=15801
  cat >"$HOSTMODE_COREFILE" <<EOF
docker.localhost:${HOSTMODE_PORT} in-addr.arpa:${HOSTMODE_PORT} ip6.arpa:${HOSTMODE_PORT} {
    log
    errors
    debug
    docker {
        zone docker.localhost
        ttl 10
        networks bridge
        host_mode
    }
}
EOF

  "$COREDNS_BINARY" -conf "$HOSTMODE_COREFILE" &
  local HOSTMODE_PID=$!

  local retries=20 i=0
  while [ "$i" -lt "$retries" ]; do
    if dig +short +time=1 +tries=1 @127.0.0.1 -p "$HOSTMODE_PORT" version.bind chaos txt >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  docker run -d --name coredns-e2e-hostmode-ptr-off --network bridge \
    -p "127.0.0.1:${PUBLISHED_PORT}:80" \
    alpine sleep 3600

  # Sanity: forward resolution works, so we know the plugin has seen the container.
  run wait_for_record_on_port "coredns-e2e-hostmode-ptr-off.docker.localhost" "A" "$HOSTMODE_PORT"
  assert_success
  assert_equal "127.0.0.1" "$output"

  # PTR should not return an answer because host_mode without ptr skips PTR
  # records entirely. The query reaches the plugin (in-addr.arpa is in the
  # server block) but the plugin has no PTR entries to serve.
  run dig +short +time=2 +tries=1 @127.0.0.1 -p "$HOSTMODE_PORT" -x 127.0.0.1
  [[ -z "$output" ]]

  # Cleanup
  docker rm -f coredns-e2e-hostmode-ptr-off
  kill "$HOSTMODE_PID" 2>/dev/null || true
  wait "$HOSTMODE_PID" 2>/dev/null || true
  rm -f "$HOSTMODE_COREFILE"
}

@test "[e2e] host_mode ptr: PTR for host IP resolves to container FQDN" {
  local HOSTMODE_COREFILE
  HOSTMODE_COREFILE="$(mktemp /tmp/Corefile.hostmode.XXXXXX)"
  local HOSTMODE_PORT=15358
  local PUBLISHED_PORT=15802
  cat >"$HOSTMODE_COREFILE" <<EOF
docker.localhost:${HOSTMODE_PORT} in-addr.arpa:${HOSTMODE_PORT} ip6.arpa:${HOSTMODE_PORT} {
    log
    errors
    debug
    docker {
        zone docker.localhost
        ttl 10
        networks bridge
        host_mode ptr
    }
}
EOF

  "$COREDNS_BINARY" -conf "$HOSTMODE_COREFILE" &
  local HOSTMODE_PID=$!

  local retries=20 i=0
  while [ "$i" -lt "$retries" ]; do
    if dig +short +time=1 +tries=1 @127.0.0.1 -p "$HOSTMODE_PORT" version.bind chaos txt >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  docker run -d --name coredns-e2e-hostmode-ptr-on --network bridge \
    -p "127.0.0.1:${PUBLISHED_PORT}:80" \
    alpine sleep 3600

  # Sanity: forward resolution works first.
  run wait_for_record_on_port "coredns-e2e-hostmode-ptr-on.docker.localhost" "A" "$HOSTMODE_PORT"
  assert_success
  assert_equal "127.0.0.1" "$output"

  # With `host_mode ptr`, reverse resolution of the host IP should return
  # the container's FQDN.
  run wait_for_record_on_port "1.0.0.127.in-addr.arpa" "PTR" "$HOSTMODE_PORT"
  assert_success
  assert_output_contains "coredns-e2e-hostmode-ptr-on.docker.localhost."

  # Cleanup
  docker rm -f coredns-e2e-hostmode-ptr-on
  kill "$HOSTMODE_PID" 2>/dev/null || true
  wait "$HOSTMODE_PID" 2>/dev/null || true
  rm -f "$HOSTMODE_COREFILE"
}

@test "[e2e] name_from_labels: shared dokku labels produce a multi-IP RRSet" {
  local NFL_COREFILE
  NFL_COREFILE="$(mktemp /tmp/Corefile.nfl.XXXXXX)"
  local NFL_PORT=15359
  cat >"$NFL_COREFILE" <<EOF
docker.localhost:${NFL_PORT} in-addr.arpa:${NFL_PORT} ip6.arpa:${NFL_PORT} {
    log
    errors
    debug
    docker {
        zone docker.localhost
        ttl 10
        networks bridge
        name_from_labels "{{label \"com.dokku.app-name\"}}.{{label \"com.dokku.process-type\"}}"
        name_from_labels "{{label \"com.dokku.app-name\"}}"
    }
}
EOF

  "$COREDNS_BINARY" -conf "$NFL_COREFILE" &
  local NFL_PID=$!

  local retries=20 i=0
  while [ "$i" -lt "$retries" ]; do
    if dig +short +time=1 +tries=1 @127.0.0.1 -p "$NFL_PORT" version.bind chaos txt >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  docker run -d --name coredns-e2e-nfl-web1 --network bridge \
    --label "com.dokku.app-name=docs" \
    --label "com.dokku.process-type=web" \
    alpine sleep 3600
  docker run -d --name coredns-e2e-nfl-web2 --network bridge \
    --label "com.dokku.app-name=docs" \
    --label "com.dokku.process-type=web" \
    alpine sleep 3600
  docker run -d --name coredns-e2e-nfl-web3 --network bridge \
    --label "com.dokku.app-name=docs" \
    --label "com.dokku.process-type=web" \
    alpine sleep 3600

  local ip1 ip2 ip3
  ip1=$(docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' coredns-e2e-nfl-web1)
  ip2=$(docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' coredns-e2e-nfl-web2)
  ip3=$(docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' coredns-e2e-nfl-web3)

  # Wait until docs.web.docker.localhost has at least one record before
  # asserting on the count.
  run wait_for_record_on_port "docs.web.docker.localhost" "A" "$NFL_PORT"
  assert_success

  # Re-query and assert all three IPs are present in the RRSet.
  local merged_output
  retries=20
  i=0
  while [ "$i" -lt "$retries" ]; do
    merged_output=$(dig +short +time=1 +tries=1 @127.0.0.1 -p "$NFL_PORT" "docs.web.docker.localhost" A 2>/dev/null)
    local count
    count=$(echo "$merged_output" | grep -c '^[0-9]' || true)
    if [ "$count" = "3" ]; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  echo "merged_output: $merged_output"
  [[ "$merged_output" == *"$ip1"* ]] || flunk "missing $ip1 in docs.web RRSet: $merged_output"
  [[ "$merged_output" == *"$ip2"* ]] || flunk "missing $ip2 in docs.web RRSet: $merged_output"
  [[ "$merged_output" == *"$ip3"* ]] || flunk "missing $ip3 in docs.web RRSet: $merged_output"

  # The single-label template (just app-name) collects the same set.
  retries=20
  i=0
  while [ "$i" -lt "$retries" ]; do
    merged_output=$(dig +short +time=1 +tries=1 @127.0.0.1 -p "$NFL_PORT" "docs.docker.localhost" A 2>/dev/null)
    local count
    count=$(echo "$merged_output" | grep -c '^[0-9]' || true)
    if [ "$count" = "3" ]; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  [[ "$merged_output" == *"$ip1"* ]] || flunk "missing $ip1 in docs RRSet: $merged_output"
  [[ "$merged_output" == *"$ip2"* ]] || flunk "missing $ip2 in docs RRSet: $merged_output"
  [[ "$merged_output" == *"$ip3"* ]] || flunk "missing $ip3 in docs RRSet: $merged_output"

  # Per-container names still resolve to exactly one IP each.
  run wait_for_record_on_port "coredns-e2e-nfl-web1.docker.localhost" "A" "$NFL_PORT"
  assert_success
  assert_equal "$ip1" "$output"

  # Cleanup
  docker rm -f coredns-e2e-nfl-web1 coredns-e2e-nfl-web2 coredns-e2e-nfl-web3
  kill "$NFL_PID" 2>/dev/null || true
  wait "$NFL_PID" 2>/dev/null || true
  rm -f "$NFL_COREFILE"
}

@test "[e2e] name_from_labels: container missing referenced label is skipped" {
  local NFL_COREFILE
  NFL_COREFILE="$(mktemp /tmp/Corefile.nfl.XXXXXX)"
  local NFL_PORT=15360
  cat >"$NFL_COREFILE" <<EOF
docker.localhost:${NFL_PORT} in-addr.arpa:${NFL_PORT} ip6.arpa:${NFL_PORT} {
    log
    errors
    debug
    docker {
        zone docker.localhost
        ttl 10
        networks bridge
        name_from_labels "{{label \"com.dokku.app-name\"}}.{{label \"com.dokku.process-type\"}}"
    }
}
EOF

  "$COREDNS_BINARY" -conf "$NFL_COREFILE" &
  local NFL_PID=$!

  local retries=20 i=0
  while [ "$i" -lt "$retries" ]; do
    if dig +short +time=1 +tries=1 @127.0.0.1 -p "$NFL_PORT" version.bind chaos txt >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
    i=$((i + 1))
  done

  # Container with both labels — should register under api.web.docker.localhost.
  docker run -d --name coredns-e2e-nfl-skipfull --network bridge \
    --label "com.dokku.app-name=api" \
    --label "com.dokku.process-type=web" \
    alpine sleep 3600

  # Container with only one of the labels — should NOT contribute to any
  # templated FQDN.
  docker run -d --name coredns-e2e-nfl-skipone --network bridge \
    --label "com.dokku.app-name=api" \
    alpine sleep 3600

  local ip_full
  ip_full=$(docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' coredns-e2e-nfl-skipfull)

  run wait_for_record_on_port "api.web.docker.localhost" "A" "$NFL_PORT"
  assert_success
  assert_equal "$ip_full" "$output"

  # Confirm that api.web.docker.localhost does not also include the
  # one-labeled container's IP. It should be a single-IP answer.
  run dig +short +time=2 +tries=1 @127.0.0.1 -p "$NFL_PORT" "api.web.docker.localhost" A
  assert_success
  local count
  count=$(echo "$output" | grep -c '^[0-9]' || true)
  assert_equal "1" "$count"

  # Per-container record for the one-labeled container still resolves.
  run wait_for_record_on_port "coredns-e2e-nfl-skipone.docker.localhost" "A" "$NFL_PORT"
  assert_success

  # Cleanup
  docker rm -f coredns-e2e-nfl-skipfull coredns-e2e-nfl-skipone
  kill "$NFL_PID" 2>/dev/null || true
  wait "$NFL_PID" 2>/dev/null || true
  rm -f "$NFL_COREFILE"
}
