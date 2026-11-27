#!/usr/bin/env bash
# PayStrata topologies lab: the engine behind the step scripts (Windows: WSL2 + Docker Desktop).
#   Tests 1-3: asynchronous GTID chain  (source -> replica1 -> replica2)
#   Test 4   : Group Replication (3 nodes, single-primary) behind ProxySQL
#   Test 5   : Percona XtraDB Cluster / Galera (3 nodes, multi-writer): a write conflict
# Run ./demo.sh help for the commands. Run it in the Ubuntu (WSL2) terminal, inside the Linux file system (~), not under /mnt/c.
set -eu
set -o pipefail
cd "$(dirname "$0")"

export COMPOSE_PROJECT_NAME="repl-demo"
export COMPOSE_PROFILES="chain,group,galera"
STEP="${STEP:-0}"                       # STEP=1 -> wait for Enter before every command
LOCK_SECONDS="${LOCK_SECONDS:-300}"     # Test 1 lock time (the deck uses 5 minutes)
DC="docker compose"
if ! docker compose version >/dev/null 2>&1 && command -v docker-compose >/dev/null 2>&1; then DC="docker-compose"; fi   # standalone v2

# ------------------------------------------------------------------ output helpers
say()   { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
note()  { printf '\033[36m# %s\033[0m\n' "$*"; }
die()   { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
pause() { if [ "$STEP" = "1" ]; then printf '\033[2m[enter to run] \033[0m'; read -r _ </dev/tty || true; fi; }

need_docker() {
  command -v docker >/dev/null 2>&1 || die "docker not found. Install Docker Desktop and turn on Settings > Resources > WSL integration for your Ubuntu."
  docker info >/dev/null 2>&1 || die "Docker is not running. Start Docker Desktop (wait for \"Engine running\") and try again."
  $DC version >/dev/null 2>&1 || die "Compose v2 not found. Update Docker Desktop (it includes docker compose) and check: docker compose version"
}

# ------------------------------------------------------------------ SQL helpers
q()    { local svc="$1"; shift; $DC exec -T -e MYSQL_PWD=root "$svc" mysql -uroot "$@"; }
qv()   { local svc="$1"; shift; q "$svc" -N -B -e "$1"; }                  # single value, no decoration
qa()   { $DC exec -T -e MYSQL_PWD=radmin client mysql -h proxysql -P6032 -uradmin "$@"; }
qapp() { $DC exec -T -e MYSQL_PWD=app client mysql -h proxysql -P6033 -uapp "$@"; }

LAST_SHOW=""
show() {   # show <service> <sql>   : print the statement, then run it. The hostname is printed once, when the server changes.
  if [ "$1" != "$LAST_SHOW" ]; then
    printf '\033[1m-- %s  [%s] --\033[0m\n' "$(qv "$1" 'SELECT @@hostname' 2>/dev/null || echo "$1")" "$1"
    LAST_SHOW="$1"
  fi
  printf '\033[33mmysql> %s\033[0m\n' "$2"
  pause
  q "$1" -t -e "$2"
}
ashow() {  # ashow <sql>            : same, on the ProxySQL admin interface
  printf '\033[33m[proxysql admin] > %s\033[0m\n' "$1"
  pause
  qa -t -e "$1"
}

wait_healthy() {
  local svc cid st i
  for svc in "$@"; do
    i=0
    while :; do
      cid=$($DC ps -q "$svc" 2>/dev/null || true)
      st=""
      [ -n "$cid" ] && st=$(docker inspect -f '{{.State.Health.Status}}' "$cid" 2>/dev/null || true)
      [ "$st" = "healthy" ] && break
      i=$((i + 1))
      [ "$i" -gt 90 ] && die "$svc did not become healthy. Check: docker compose logs $svc"
      sleep 2
    done
  done
}

# wait_sync <service> [seconds]: block until <service> has executed everything the source has executed
wait_sync() {
  local gt rc
  gt=$(qv source "SELECT REPLACE(@@global.gtid_executed, '\n', '')")
  rc=$(qv "$1" "SELECT WAIT_FOR_EXECUTED_GTID_SET('$gt', ${2:-60})")
  [ "$rc" = "0" ] || die "$1 did not catch up with the source in time."
}

# ================================================================== CHAIN
init_chain() {
  need_docker
  say "Building the chain: source -> replica1 -> replica2 (GTID based)"
  $DC rm -sfv source replica1 replica2 >/dev/null 2>&1 || true
  $DC up -d source replica1 replica2
  wait_healthy source replica1 replica2

  q source -e "
    CREATE USER 'repl'@'%' IDENTIFIED BY 'replpass';
    GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%';
    CREATE DATABASE bank;
    CREATE TABLE bank.payments (
      id BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
      account_ref VARCHAR(40) NOT NULL,
      amount DECIMAL(10,2) NOT NULL);
    CREATE TABLE bank.customers (
      id INT NOT NULL PRIMARY KEY,
      email VARCHAR(100) NOT NULL,
      UNIQUE KEY uq_email (email));
    INSERT INTO bank.customers VALUES
      (1,'user1@example.com'),(2,'user2@example.com'),(3,'user3@example.com'),
      (4,'user4@example.com'),(5,'user5@example.com'),(6,'user6@example.com'),
      (7,'user7@example.com'),(8,'user8@example.com'),(9,'user9@example.com');
    INSERT INTO bank.payments (account_ref, amount) VALUES ('seed-1',10.00),('seed-2',20.00),('seed-3',30.00);"

  q replica1 -e "CHANGE REPLICATION SOURCE TO SOURCE_HOST='paystrata-db01', SOURCE_USER='repl', SOURCE_PASSWORD='replpass',
                 SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA;"
  wait_sync replica1 120
  q replica2 -e "CHANGE REPLICATION SOURCE TO SOURCE_HOST='paystrata-db02', SOURCE_USER='repl', SOURCE_PASSWORD='replpass',
                 SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1; START REPLICA;"
  wait_sync replica2 120
  note "Chain is up. Terminals: ./demo.sh terminals chain"
  chain_report
}

rstatus() {  # key fields of SHOW REPLICA STATUS
  q "$1" -e "SHOW REPLICA STATUS\G" |
    awk '/Source_Host:|Replica_IO_Running:|Replica_SQL_Running:|Seconds_Behind_Source:|Last_SQL_Errno:|Last_SQL_Error:/ {sub(/^ +/, ""); print "  " $0}'
}

# lag: the lesson of Test 1. Seconds_Behind_Source alone is not the truth, compare GTIDs with the source.
lag() {
  local src r sbs run buf miss from
  src=$(qv source "SELECT REPLACE(@@global.gtid_executed, '\n', '')")
  printf '\033[1m%-10s %-16s %-8s %-11s %-24s %s\033[0m\n' "server" "replicates from" "SQL run" "sec_behind" "downloaded, not applied" "missing vs source (the real lag)"
  printf '%-10s %-16s %-8s %-11s %-24s %s\n' "source" "-" "-" "-" "-" "(the reference: the writer, nothing to catch up)"
  for r in replica1 replica2; do
    from=$(qv "$r" "SELECT COALESCE(MAX(HOST), '-') FROM performance_schema.replication_connection_configuration" 2>/dev/null || true)
    sbs=$(q "$r" -e "SHOW REPLICA STATUS\G" 2>/dev/null | awk '/Seconds_Behind_Source:/ {print $2}' || true)
    run=$(q "$r" -e "SHOW REPLICA STATUS\G" 2>/dev/null | awk '/Replica_SQL_Running:/ {print $2}' || true)
    buf=$(qv "$r" "SELECT COALESCE(GTID_SUBTRACT(RECEIVED_TRANSACTION_SET, @@global.gtid_executed), '') FROM performance_schema.replication_connection_status LIMIT 1")
    miss=$(qv "$r" "SELECT GTID_SUBTRACT('$src', @@global.gtid_executed)")
    printf '%-10s %-16s %-8s %-11s %-24s %s\n' "$r" "${from:--}" "${run:-?}" "${sbs:-?}" "${buf:-none}" "${miss:-none}"
  done
}

loadgen_start() {
  $DC exec -T source sh -c 'rm -f /tmp/stop' >/dev/null 2>&1 || true
  $DC exec -d -e MYSQL_PWD=root source sh -c 'while [ ! -f /tmp/stop ]; do mysql -uroot -e "INSERT INTO bank.payments (account_ref, amount) VALUES (UUID_SHORT(), ROUND(RAND()*100,2))"; sleep 1; done'
}
loadgen_stop() { $DC exec -T source sh -c 'touch /tmp/stop' >/dev/null 2>&1 || true; }

# The "long operation" of Test 1: a session on Replica 1 holding a read lock on payments.
lock_start() {
  lock_stop
  ( q replica1 -e "LOCK TABLES bank.payments READ; SELECT SLEEP(${LOCK_SECONDS});" >/dev/null 2>&1 & )
}
lock_stop() {   # UNLOCK TABLES = end that session
  local id
  for id in $(qv replica1 "SELECT ID FROM information_schema.PROCESSLIST WHERE INFO LIKE 'SELECT SLEEP(%' AND ID <> CONNECTION_ID()" 2>/dev/null); do
    q replica1 -e "KILL $id" >/dev/null 2>&1 || true
  done
}

chain_precheck() {
  local r run
  need_docker
  loadgen_stop
  lock_stop
  for r in replica1 replica2; do
    run=$(q "$r" -e "SHOW REPLICA STATUS\G" 2>/dev/null | awk '/Replica_SQL_Running:/ {print $2}' || true)
    [ "$run" = "Yes" ] || die "$r is not applying events (SQL thread: ${run:-unknown}). After test2 fix replica2 by hand (see './demo.sh test2 fix'); otherwise './demo.sh up-chain'."
  done
  wait_sync replica1 120
  wait_sync replica2 120
}

test1() {
  chain_precheck
  say "TEST 1 · CHAIN · Lag travels down the chain"
  note "T1: the application writes to the source (one INSERT per second)"
  loadgen_start
  note "T2: hold a read lock on bank.payments on Replica 1 for ${LOCK_SECONDS}s (stands in for a long ALTER or UPDATE)"
  printf '\033[33m[replica1] mysql> LOCK TABLES bank.payments READ; SELECT SLEEP(%s);\033[0m\n' "$LOCK_SECONDS"
  pause
  lock_start
  sleep 8
  note "WATCH sec_behind: Replica 1 grows (its SQL thread is stuck on the lock). Replica 2 stays 0."
  note "Why 0? Replica 2 only reads Replica 1's binlog, and Replica 1 writes nothing new while blocked. Replica 2 is up to date with Replica 1, not with the source."
  note "The last column is the truth: both replicas are missing the same transactions from the source."
  lag; sleep 10; lag; sleep 10; lag
  note "Replica 1 binlog is frozen while Replica 2 reads from it (GTIDs executed on Replica 1, then the source):"
  qv replica1 "SELECT REPLACE(@@global.gtid_executed, '\n', '')" | sed 's/^/  replica1 /'
  qv source   "SELECT REPLACE(@@global.gtid_executed, '\n', '')" | sed 's/^/  source   /'
  note "What the SQL thread of Replica 1 is waiting for:"
  q replica1 -t -e "SELECT ID, STATE, LEFT(INFO, 70) AS info FROM information_schema.PROCESSLIST WHERE USER = 'system user' AND STATE LIKE 'Waiting%'" || true
  note "Recovery: ./demo.sh unlock   (UNLOCK TABLES: Replica 1 catches up, then Replica 2)"
}

unlock() {
  need_docker
  say "UNLOCK TABLES on Replica 1"
  lock_stop
  sleep 4; lag; sleep 6; lag; sleep 6; lag
  note "Stop the write load with: ./demo.sh load stop"
}

test2() {
  need_docker
  case "${1:-break}" in
    break)   test2_break ;;
    break-auto) test2_break_auto ;;
    check)   test2_check ;;
    fix)     test2_fix ;;
    prevent) test2_prevent ;;
    skip)    test2_skip ;;
    fix-auto) test2_fix_auto ;;
    verify)  test2_verify ;;
    *) die "usage: ./demo.sh test2 [break|check|fix|verify|prevent|skip]" ;;
  esac
}

test2_break() {
  chain_precheck
  say "TEST 2 · CHAIN · Replication breaks on Replica 2 (you run the SQL, I only check)"
  printf '%s\n' \
    "  1. [T3 replica2] someone edits a row directly on replica2, outside the binlog, on a column with a UNIQUE index:" \
    "       SET sql_log_bin=0; UPDATE bank.customers SET email='shared@example.com' WHERE id=7;" \
    "  2. [T1 source]   later the source gives the same value to another row:" \
    "       UPDATE bank.customers SET email='shared@example.com' WHERE id=9;" \
    "  Run them in this order, in the sessions you opened. Then press Enter in T0."
}

# test2_check: you ran the two UPDATEs; this checks that replica2 broke the way the deck says. Exit 0 = broken as expected.
test2_check() {
  local v7 v9 run errno i
  say "CHECK · did replica2 break?"
  v7=$(qv replica2 "SELECT email FROM bank.customers WHERE id=7" 2>/dev/null || true)
  v9=$(qv source   "SELECT email FROM bank.customers WHERE id=9" 2>/dev/null || true)
  printf '  replica2 id=7: %s     source id=9: %s\n' "${v7:-?}" "${v9:-?}"
  if [ "$v7" != "shared@example.com" ]; then
    printf '\033[31m  MISSING step 1: on replica2 row 7 does not have shared@example.com yet. Run it in T3 (same session: SET sql_log_bin=0; then the UPDATE).\033[0m\n'
    return 1
  fi
  if [ "$v9" != "shared@example.com" ]; then
    printf '\033[31m  MISSING step 2: on the source row 9 does not have shared@example.com yet. Run it in T1.\033[0m\n'
    return 1
  fi
  i=0
  while :; do
    run=$(q replica2 -e "SHOW REPLICA STATUS\G" 2>/dev/null | awk '/Replica_SQL_Running:/ {print $2}' || true)
    [ "$run" = "No" ] && break
    i=$((i + 1))
    [ "$i" -gt 8 ] && break
    sleep 2
  done
  errno=$(q replica2 -e "SHOW REPLICA STATUS\G" 2>/dev/null | awk '/Last_SQL_Errno:/ {print $2}' || true)
  if [ "$run" = "No" ] && [ "$errno" = "1062" ]; then
    printf '\033[32m  OK: replica2 stopped with error 1062 (Duplicate entry). The SQL thread is down, the I/O thread keeps downloading.\033[0m\n'
    rstatus replica2
    note "The worker that failed, with the error and the transaction (GTID) it could not apply:"
    show replica2 "SELECT * FROM performance_schema.replication_applier_status_by_worker WHERE LAST_ERROR_NUMBER <> 0\\G"
    note "Replica 1 is fine:"
    rstatus replica1
    return 0
  fi
  printf '\033[31m  NOT BROKEN (SQL thread running: %s, errno: %s). Both UPDATEs must hit the same value; for step 1 use the same session with sql_log_bin=0.\033[0m\n' "${run:-?}" "${errno:-?}"
  return 1
}

# Used only by run_all.sh (AUTO=1): runs the two statements itself.
test2_break_auto() {
  chain_precheck
  say "TEST 2 · CHAIN · Replication breaks on Replica 2"
  note "T3: someone edits a row directly on Replica 2, outside the binlog, using a value in a UNIQUE column"
  show replica2 "SET sql_log_bin=0; UPDATE bank.customers SET email='shared@example.com' WHERE id=7"
  note "T1: later the source gives the same value to another row"
  show source "UPDATE bank.customers SET email='shared@example.com' WHERE id=9"
  sleep 4
  note "WATCH: Replica 2, error 1062 (Duplicate entry): SQL thread stopped, I/O thread still running"
  rstatus replica2
  note "The worker that failed, with the error and the transaction (GTID) it could not apply:"
  show replica2 "SELECT * FROM performance_schema.replication_applier_status_by_worker WHERE LAST_ERROR_NUMBER <> 0\\G"
  note "Replica 1 is fine:"
  rstatus replica1
  note "Next: ./demo.sh test2 fix   then   test2 prevent   then   test2 skip"
}

test2_fix() {
  need_docker
  local v
  say "TEST 2 · FIX · what to do (the script only looks and suggests; you run the fix by hand)"
  note "Which rows differ? (read-only; id 9 is only the pending event, id 7 is the local change nobody replicated)"
  printf '\033[33m[diff] source vs replica2: SELECT id, email FROM bank.customers ORDER BY id\033[0m\n'
  pause
  diff <(qv source "SELECT id, email FROM bank.customers ORDER BY id") <(qv replica2 "SELECT id, email FROM bank.customers ORDER BY id") | sed 's/^</  source   /; s/^>/  replica2 /' || true
  v=$(qv source "SELECT email FROM bank.customers WHERE id=7" 2>/dev/null || true)
  say "Suggested steps (copy them into your sessions)"
  printf '%s\n' \
    "  1. [T1 source]   the correct value is on the source, read it:" \
    "       SELECT id, email FROM bank.customers WHERE id=7;        -- ${v:-user7@example.com}" \
    "  2. [T3 replica2] put it back, outside the binlog (so it is not sent to anyone):" \
    "       SET sql_log_bin=0; UPDATE bank.customers SET email='${v:-user7@example.com}' WHERE id=7;" \
    "  3. [T3 replica2] restart the SQL thread:" \
    "       START REPLICA SQL_THREAD;" \
    "  4. [T3 replica2] check: Replica_SQL_Running = Yes, Last_SQL_Errno = 0; id 9 is applied by itself:" \
    "       SHOW REPLICA STATUS\\G" \
    "  5. [T1] [T2] [T3] the three servers must have the same data:" \
    "       CHECKSUM TABLE bank.customers;                          -- same value on all three" \
    "     (big tables: pt-table-checksum to find what differs, pt-table-sync --print to see the statements)"
  note "When it is done: ./demo.sh test2 prevent   then   ./demo.sh test2 skip"
}

# test2_verify: you fixed replica2 by hand; this checks it and says what is still wrong. Exit 0 = fixed.
test2_verify() {
  local run errno rc n cs ok=1 s1 s2 s3
  say "CHECK · did your fix work?"
  run=$(q replica2 -e "SHOW REPLICA STATUS\G" 2>/dev/null | awk '/Replica_SQL_Running:/ {print $2}' || true)
  errno=$(q replica2 -e "SHOW REPLICA STATUS\G" 2>/dev/null | awk '/Last_SQL_Errno:/ {print $2}' || true)
  printf '  replica2  SQL thread running: %s   Last_SQL_Errno: %s\n' "${run:-?}" "${errno:-?}"
  if [ "$run" != "Yes" ]; then
    printf '\033[31m  NOT FIXED: the SQL thread of replica2 is not running.\033[0m\n'
    if [ "${errno:-0}" = "1062" ]; then
      echo "  The Duplicate entry is still there. In T3: put the value from the source back on id 7 (steps 1-2), then START REPLICA SQL_THREAD;"
    else
      echo "  In T3: START REPLICA SQL_THREAD;   then press Enter again."
    fi
    return 1
  fi
  n=$(qv source "SELECT REPLACE(@@global.gtid_executed, '\n', '')")
  rc=$(qv replica2 "SELECT WAIT_FOR_EXECUTED_GTID_SET('$n', 30)" 2>/dev/null || echo 1)
  if [ "$rc" != "0" ]; then
    printf '\033[31m  NOT FIXED YET: replica2 is running but has not caught up with the source (30 s). Check SHOW REPLICA STATUS\\G and press Enter again.\033[0m\n'
    return 1
  fi
  printf '  replica2  caught up with the source (all GTIDs applied)\n'
  s1=$(qv source   "CHECKSUM TABLE bank.customers" | awk '{print $2}')
  s2=$(qv replica1 "CHECKSUM TABLE bank.customers" | awk '{print $2}')
  s3=$(qv replica2 "CHECKSUM TABLE bank.customers" | awk '{print $2}')
  printf '  CHECKSUM bank.customers   source %s   replica1 %s   replica2 %s\n' "$s1" "$s2" "$s3"
  if [ "$s1" = "$s2" ] && [ "$s2" = "$s3" ]; then
    printf '\033[32m  OK: replication is running and the three servers hold the same data.\033[0m\n'
    return 0
  fi
  printf '\033[31m  NOT FIXED: replication runs but the data differs. Rows that differ (source vs replica2):\033[0m\n'
  diff <(qv source "SELECT id, email FROM bank.customers ORDER BY id") <(qv replica2 "SELECT id, email FROM bank.customers ORDER BY id") | sed 's/^</  source   /; s/^>/  replica2 /' || true
  echo "  Put the source's value back on replica2 (with sql_log_bin=0), then press Enter again."
  return 1
}

# Used only by run_all.sh (AUTO=1): applies the same fix without waiting for you.
test2_fix_auto() {
  local v
  v=$(qv source "SELECT email FROM bank.customers WHERE id=7")
  q replica2 -e "SET sql_log_bin=0; UPDATE bank.customers SET email='$v' WHERE id=7; START REPLICA SQL_THREAD"
  wait_sync replica2 60
  rstatus replica2
}

# A second broken-replica case where SKIPPING is safe: the row was already deleted by hand on replica2.
test2_skip() {
  chain_precheck
  local g
  say "TEST 2 · SKIP · an error you can skip, because the end state is already identical"
  note "T1: the source creates a temporary row"
  show source "INSERT INTO bank.customers VALUES (50,'tmp50@example.com')"
  wait_sync replica2 60
  note "T3: someone deletes the same row by hand on replica2, outside the binlog"
  show replica2 "SET sql_log_bin=0; DELETE FROM bank.customers WHERE id=50"
  note "T1: the source deletes the row too"
  show source "DELETE FROM bank.customers WHERE id=50"
  sleep 4
  note "WATCH: replica2 cannot find the row to delete: error 1032, SQL thread stopped"
  rstatus replica2
  g=$(qv replica2 "SELECT APPLYING_TRANSACTION FROM performance_schema.replication_applier_status_by_worker WHERE LAST_ERROR_NUMBER <> 0 LIMIT 1")
  [ -n "$g" ] || die "No failing transaction found on replica2 (is the SQL thread stopped?). Check './demo.sh lag'."
  note "The failing transaction is $g. Is it safe to skip? Only if skipping leaves the same data as the source:"
  show source   "SELECT COUNT(*) AS rows_with_id_50 FROM bank.customers WHERE id=50"
  show replica2 "SELECT COUNT(*) AS rows_with_id_50 FROM bank.customers WHERE id=50"
  note "Both have no row 50: the DELETE has nothing left to do. Skip it with an empty transaction carrying the same GTID"
  show replica2 "STOP REPLICA; SET GTID_NEXT='$g'; BEGIN; COMMIT; SET GTID_NEXT='AUTOMATIC'; START REPLICA"
  wait_sync replica2 60
  rstatus replica2
  note "Verify: the data is the same on the three servers"
  show source   "CHECKSUM TABLE bank.customers"
  show replica1 "CHECKSUM TABLE bank.customers"
  show replica2 "CHECKSUM TABLE bank.customers"
  note "The rule: skip only after you proved the end state is identical. Skipping the 1062 of the first case would have hidden a real difference."
}

test2_prevent() {
  need_docker
  say "TEST 2 · PREVENT · super_read_only on replicas"
  show replica2 "SET GLOBAL super_read_only=ON"
  show replica2 "SET sql_log_bin=0; UPDATE bank.customers SET email='oops@example.com' WHERE id=7" || note "Blocked, as expected (ERROR 1290)."
  show replica2 "SET GLOBAL super_read_only=OFF"
  note "(switched off again so the demo can be repeated)"
}

test3() {
  chain_precheck
  say "TEST 3 · CHAIN · FIX · re-point Replica 2 from Replica 1 to the source"
  note "Replica 2 currently replicates from:"
  show replica2 "SELECT HOST AS replicating_from FROM performance_schema.replication_connection_configuration"
  note "Make Replica 2 fall behind first, so we can see that no transaction is lost or repeated"
  show replica2 "STOP REPLICA"
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    q source -e "INSERT INTO bank.payments (account_ref, amount) VALUES ('while-stopped-$i', 1.00)"
  done
  note "10 transactions written on the source while Replica 2 was stopped"
  show replica2 "CHANGE REPLICATION SOURCE TO SOURCE_HOST='paystrata-db01', SOURCE_AUTO_POSITION=1; START REPLICA"
  wait_sync replica2 60
  note "WATCH: Replica 2 now reads from the source, and nothing is missing"
  show replica2 "SELECT HOST AS replicating_from FROM performance_schema.replication_connection_configuration"
  lag
  show source   "SELECT COUNT(*) AS payments_on_source FROM bank.payments"
  show replica2 "SELECT COUNT(*) AS payments_on_replica2 FROM bank.payments"

  note "Proof that Replica 2 no longer depends on Replica 1: block Replica 1 again and write more"
  lock_start
  sleep 3
  for i in 1 2 3 4 5; do
    q source -e "INSERT INTO bank.payments (account_ref, amount) VALUES ('after-repoint-$i', 1.00)"
  done
  sleep 4
  lag
  lock_stop
  note "Replica 1 is released again and will catch up by itself."
}


# chain_report: what exists on each server after the build (database, tables, rows, GTIDs, replication source)
chain_report() {
  local n lbl db t p c g f
  say "The database created on the source"
  show source "SHOW DATABASES LIKE 'bank'"
  show source "SHOW TABLES FROM bank"
  show source "DESCRIBE bank.payments"
  show source "DESCRIBE bank.customers"
  say "Rows written, per server"
  printf '\033[1m%-18s %-9s %-9s %-11s %-10s %s\033[0m\n' "server" "database" "tables" "payments" "customers" "replicating from"
  for n in source replica1 replica2; do
    case "$n" in source) lbl="source (master)";; replica1) lbl="replica1 (slave1)";; replica2) lbl="replica2 (slave2)";; esac
    db=$(qv "$n" "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='bank'" 2>/dev/null || echo 0)
    t=$(qv "$n" "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='bank'" 2>/dev/null || echo 0)
    p=$(qv "$n" "SELECT COUNT(*) FROM bank.payments" 2>/dev/null || echo "-")
    c=$(qv "$n" "SELECT COUNT(*) FROM bank.customers" 2>/dev/null || echo "-")
    f=$(qv "$n" "SELECT COALESCE(MAX(HOST),'-') FROM performance_schema.replication_connection_configuration" 2>/dev/null || echo "-")
    [ "$f" = "" ] && f="-"
    [ "$n" = "source" ] && f="- (it takes the writes)"
    printf '%-18s %-9s %-9s %-11s %-10s %s\n' "$lbl" "$([ "$db" = 1 ] && echo yes || echo NO)" "$t" "$p" "$c" "$f"
  done
  say "GTIDs executed, per server"
  note "The source's own UUID (the one on the source line) must show the same range on all three servers. Another UUID with 1-5 = the local startup transactions of that server (not a problem)."
  for n in source replica1 replica2; do
    g=$(qv "$n" "SELECT REPLACE(@@global.gtid_executed, '\n', '')")
    printf '%-9s %s\n' "$n" "$g"
  done
  say "Replication threads"
  for n in replica1 replica2; do
    printf '\033[33m[%s]\033[0m\n' "$n"; rstatus "$n"
  done
  say "Lag check (compare GTIDs with the source)"
  lag
}

# ================================================================== GROUP
wait_members() {  # wait until N members are ONLINE (as seen by mysql1)
  local n="$1" i=0 c
  while :; do
    c=$(qv mysql1 "SELECT COUNT(*) FROM performance_schema.replication_group_members WHERE MEMBER_STATE='ONLINE'" 2>/dev/null || echo 0)
    [ "$c" = "$n" ] && return 0
    i=$((i + 1))
    [ "$i" -gt 60 ] && die "Group did not reach $n ONLINE members. Check: docker compose logs mysql1"
    sleep 2
  done
}

init_group() {
  need_docker
  say "Building Group Replication (3 nodes, single-primary) + ProxySQL"
  $DC rm -sfv mysql1 mysql2 mysql3 proxysql client shell >/dev/null 2>&1 || true
  $DC up -d mysql1 mysql2 mysql3
  wait_healthy mysql1 mysql2 mysql3

  local n
  for n in mysql1 mysql2 mysql3; do
    q "$n" -e "SET SQL_LOG_BIN=0;
      CREATE USER 'rpl_user'@'%' IDENTIFIED BY 'rplpass';
      GRANT REPLICATION SLAVE, CONNECTION_ADMIN, BACKUP_ADMIN ON *.* TO 'rpl_user'@'%';
      SET SQL_LOG_BIN=1;
      CHANGE REPLICATION SOURCE TO SOURCE_USER='rpl_user', SOURCE_PASSWORD='rplpass' FOR CHANNEL 'group_replication_recovery';"
    # The image's first-start setup (root user) is logged with the server's own GTID. A joiner may not hold transactions the group lacks.
    q "$n" -e "RESET BINARY LOGS AND GTIDS"
  done
  q mysql1 -e "SET GLOBAL group_replication_bootstrap_group=ON; START GROUP_REPLICATION; SET GLOBAL group_replication_bootstrap_group=OFF;"
  wait_members 1
  q mysql2 -e "START GROUP_REPLICATION"
  wait_members 2
  q mysql3 -e "START GROUP_REPLICATION"
  wait_members 3

  q mysql1 -e "
    CREATE DATABASE bank;
    CREATE TABLE bank.payments (
      id BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
      account_ref VARCHAR(20) NOT NULL,
      amount DECIMAL(10,2) NOT NULL);
    INSERT INTO bank.payments (account_ref, amount) VALUES ('1001',10.00),('1002',20.00),('1003',30.00);
    CREATE USER 'app'@'%' IDENTIFIED WITH mysql_native_password BY 'app';
    GRANT ALL ON bank.* TO 'app'@'%';
    CREATE USER 'proxysql_mon'@'%' IDENTIFIED WITH mysql_native_password BY 'monitor';
    GRANT USAGE, REPLICATION CLIENT ON *.* TO 'proxysql_mon'@'%';
    GRANT SELECT ON performance_schema.* TO 'proxysql_mon'@'%';
    GRANT SELECT ON sys.* TO 'proxysql_mon'@'%';"
  local gt
  gt=$(qv mysql1 "SELECT REPLACE(@@global.gtid_executed, '\n', '')")
  for n in mysql2 mysql3; do
    qv "$n" "SELECT WAIT_FOR_EXECUTED_GTID_SET('$gt', 60)" >/dev/null
  done

  note "Starting MySQL Shell container and adopting the group as an InnoDB Cluster (AdminAPI), no rebuild of the group"
  $DC up -d shell
  if $DC exec -T shell mysqlsh --js "root:root@paystrata-gr01:3306" -e "dba.createCluster('paystrata', {adoptFromGR: true}); print('cluster adopted\\n')" 2>&1 | tail -n 5; then :; fi
  note "Starting ProxySQL"
  $DC up -d proxysql client
  local i=0 c
  while :; do
    c=$(qa -N -B -e "SELECT COUNT(*) FROM runtime_mysql_servers WHERE status='ONLINE'" 2>/dev/null || echo 0)
    [ "${c:-0}" -ge 4 ] 2>/dev/null && break
    i=$((i + 1))
    if [ "$i" -gt 40 ]; then note "ProxySQL has not reported all servers ONLINE yet; check './demo.sh status group'."; break; fi
    sleep 2
  done
  note "Group is up. Terminals: ./demo.sh terminals group"
  gstate mysql1
}

gstate() {  # gstate <member>: the group as seen by <member>, plus ProxySQL's view
  say "Group members, as seen by $1"
  q "$1" -t -e "SELECT MEMBER_HOST, MEMBER_STATE, MEMBER_ROLE FROM performance_schema.replication_group_members ORDER BY MEMBER_HOST"
  say "ProxySQL runtime_mysql_servers (HG10 writer, HG20 readers, HG30 offline)"
  qa -t -e "SELECT hostgroup_id AS hg, hostname, status, weight FROM runtime_mysql_servers ORDER BY hostgroup_id, hostname"
}

read_probe() {  # read_probe <n>: which node answers reads that go through ProxySQL?
  local i
  note "$1 reads through ProxySQL (port 6033). Who answered?"
  for i in $(seq 1 "$1"); do
    qapp -N -B -e "SELECT @@hostname, COUNT(*) FROM bank.payments" 2>/dev/null || echo "error"
  done | awk '{c[$1]++} END {for (h in c) printf "  %-8s answered %d\n", h, c[h]}' | sort
}

appload_start() {
  $DC exec -T client sh -c 'rm -f /tmp/stop' >/dev/null 2>&1 || true
  $DC exec -d -e MYSQL_PWD=app client sh -c 'while [ ! -f /tmp/stop ]; do mysql -h proxysql -P6033 -uapp -e "INSERT INTO bank.payments (account_ref, amount) VALUES (CAST(FLOOR(RAND()*90000)+10000 AS CHAR), 5.00)" 2>>/tmp/app.err; sleep 1; done'
}
appload_stop() { $DC exec -T client sh -c 'touch /tmp/stop' >/dev/null 2>&1 || true; }

test4() {
  need_docker
  local n s i=0
  s=$(qv mysql1 "SELECT COUNT(*) FROM performance_schema.replication_group_members WHERE MEMBER_STATE='ONLINE'" 2>/dev/null || echo 0)
  [ "${s:-0}" = "3" ] || die "The group is not healthy (ONLINE members: ${s:-0}). Run './demo.sh up-group' (or reset-group) first."
  say "TEST 4 · GROUP · A schema change that skipped the binlog"
  note "State before the incident"
  gstate mysql1
  read_probe 10
  note "T1: the application keeps writing through ProxySQL"
  appload_start
  sleep 3
  note "T2, T3: change account_ref VARCHAR -> INT on the secondaries only, with sql_log_bin=0"
  note "(a secondary is super_read_only, so the DBA has to switch that off first: that is the bypass)"
  for n in mysql2 mysql3; do
    show "$n" "SET GLOBAL super_read_only=OFF; SET SESSION sql_log_bin=0; ALTER TABLE bank.payments MODIFY account_ref INT NOT NULL; SET GLOBAL super_read_only=ON"
  done
  note "WATCH: the next VARCHAR row from the primary cannot be applied (error 1677)"
  while :; do
    s=$(qv mysql2 "SELECT MEMBER_STATE FROM performance_schema.replication_group_members WHERE MEMBER_ID = @@server_uuid" 2>/dev/null || echo "")
    [ "$s" != "ONLINE" ] && break
    i=$((i + 1))
    [ "$i" -gt 30 ] && { note "mysql2 is still ONLINE after 60 s; check 'docker compose logs mysql2'."; break; }
    sleep 2
  done
  show mysql2 "SELECT CHANNEL_NAME, LAST_ERROR_NUMBER AS errno, LEFT(LAST_ERROR_MESSAGE, 110) AS message FROM performance_schema.replication_applier_status_by_worker WHERE LAST_ERROR_NUMBER <> 0"
  sleep 6
  gstate mysql2
  note "Members in ERROR have left the group, ProxySQL moved them to the offline hostgroup (HG30)."
  read_probe 10
  appload_stop
  note "Reset with ./demo.sh reset-group"
}

# ================================================================== GALERA (Percona XtraDB Cluster, topology 3)
gs() { qv "$1" "SELECT VARIABLE_VALUE FROM performance_schema.global_status WHERE VARIABLE_NAME='$2'" 2>/dev/null || echo "?"; }

wait_pxc() {  # wait until the cluster has N nodes (as seen by pxc1)
  local n="$1" i=0
  while :; do
    [ "$(gs pxc1 wsrep_cluster_size)" = "$n" ] && return 0
    i=$((i + 1))
    [ "$i" -gt 60 ] && die "Galera did not reach $n nodes. Check: docker compose logs pxc1"
    sleep 2
  done
}

init_galera() {
  need_docker
  say "Building Percona XtraDB Cluster (Galera): 3 nodes, every node can take writes"
  $DC rm -sfv pxc1 pxc2 pxc3 >/dev/null 2>&1 || true
  rm -rf conf/pxc-certs; mkdir -p conf/pxc-certs
  $DC up -d pxc1
  wait_healthy pxc1
  note "pxc1 generated its TLS certificates; copying them to the others (every Galera node must trust the same CA)"
  local f cid
  cid=$($DC ps -q pxc1)
  for f in ca.pem server-cert.pem server-key.pem; do
    docker cp "$cid:/var/lib/mysql/$f" "conf/pxc-certs/$f" || die "could not copy $f from pxc1"
  done
  chmod 644 conf/pxc-certs/*.pem
  note "pxc2 and pxc3 join pxc1 and receive a full copy of the data (SST), one at a time"
  $DC up -d pxc2
  wait_healthy pxc2
  $DC up -d pxc3
  wait_healthy pxc3
  wait_pxc 3
  q pxc1 -e "
    CREATE DATABASE bank;
    CREATE TABLE bank.payments (
      id BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
      account_ref VARCHAR(20) NOT NULL,
      amount DECIMAL(10,2) NOT NULL);
    INSERT INTO bank.payments (account_ref, amount) VALUES ('1001',10.00),('1002',20.00),('1003',30.00);"
  note "Galera is up. Terminals: ./demo.sh terminals galera"
  gal_state
}

gal_state() {  # the cluster as seen by every node, plus the conflict counters
  say "Galera nodes (size, state, local transactions aborted by a conflict)"
  local n
  printf '%-8s %-16s %-6s %-10s %-9s %s\n' node host size state bf_aborts cert_failures
  for n in pxc1 pxc2 pxc3; do
    printf '%-8s %-16s %-6s %-10s %-9s %s\n' "$n" "$(qv "$n" 'SELECT @@hostname' 2>/dev/null || echo '?')" \
      "$(gs "$n" wsrep_cluster_size)" "$(gs "$n" wsrep_local_state_comment)" "$(gs "$n" wsrep_local_bf_aborts)" "$(gs "$n" wsrep_local_cert_failures)"
  done
}

gal_conflict_log() {  # the conflict lines the nodes wrote to their error log (wsrep_log_conflicts=ON)
  local n
  for n in pxc1 pxc2 pxc3; do
    printf '\033[1m-- error log of %s --\033[0m\n' "$n"
    docker logs --tail 300 "$($DC ps -q "$n")" 2>&1 | grep -i -E 'conflict|BF|abort|certif' | tail -n 6 | cut -c1-220 || true
  done
}

test5() {
  need_docker
  [ "$(gs pxc1 wsrep_cluster_size)" = "3" ] || die "Galera is not healthy. Run './demo.sh up-galera' (or reset-galera) first."
  say "TEST 5 · GALERA · Two writers change the same row"
  gal_state
  local out="${TMPDIR:-/tmp}/pxc_t1.$$"
  note "T1 (pxc1): BEGIN; UPDATE row 1; wait before COMMIT"
  ( q pxc1 -e "USE bank; BEGIN; UPDATE payments SET amount = amount + 1 WHERE id = 1; SELECT SLEEP(6); COMMIT;" >"$out" 2>&1 || true ) &
  sleep 2
  note "T2 (pxc2): the same row, autocommit: certified by the cluster and committed at once"
  show pxc2 "UPDATE bank.payments SET amount = amount + 100 WHERE id = 1"
  wait
  note "T1 result (the cluster aborted T1's transaction; the application just retries):"
  sed 's/^/  /' "$out"; rm -f "$out"
  say "What the nodes logged (wsrep_log_conflicts=ON)"
  gal_conflict_log
  say "The row on every node (T2's change won, the same value everywhere)"
  for n in pxc1 pxc2 pxc3; do show "$n" "SELECT amount FROM bank.payments WHERE id = 1"; done
  gal_state
  note "Reset with ./demo.sh reset-galera"
}

g_wconflict() {
  cat <<'EOT'

 Two writers, one row. Use the terminals T1 (pxc1) and T2 (pxc2).

  T1:  BEGIN;
       UPDATE bank.payments SET amount = amount + 1 WHERE id = 1;
       (do NOT commit yet)

  T2:  UPDATE bank.payments SET amount = amount + 100 WHERE id = 1;
       (autocommit: it commits at once)

  T1:  COMMIT;
       Expected: ERROR 1213 (40001): Deadlock found when trying to get lock; try restarting transaction

  Then look at the row on T1, T2 and T3:   SELECT amount FROM bank.payments WHERE id = 1;

  And what the nodes logged, in T0:   ./demo.sh galera-log
EOT
}
c_wconflict() {
  local a b c ok=0
  a=$(gs pxc1 wsrep_local_bf_aborts); b=$(gs pxc2 wsrep_local_bf_aborts); c=$(gs pxc1 wsrep_local_cert_failures)
  if [ "${a:-0}" != "0" ] || [ "${b:-0}" != "0" ] || [ "${c:-0}" != "0" ]; then ok=1; fi
  [ "$ok" = "1" ] || { badmsg "no conflict seen yet (wsrep_local_bf_aborts is 0). Run the three steps: T1 BEGIN+UPDATE, T2 UPDATE, then T1 COMMIT."; return 1; }
  [ "$(qv pxc1 'SELECT amount FROM bank.payments WHERE id = 1')" = "$(qv pxc3 'SELECT amount FROM bank.payments WHERE id = 1')" ] || { badmsg "pxc1 and pxc3 show different values"; return 1; }
  okmsg "a conflict was detected and the nodes agree (row 1 = $(qv pxc1 'SELECT amount FROM bank.payments WHERE id = 1'))"
  gal_state
}

# ================================================================== GUIDED STAGES (step 3 only)
# A stage has two parts:
#   ./demo.sh guide <stage>   prints what YOU type and in which session
#   ./demo.sh check <stage>   verifies the result and says what is missing (exit 0 = ok)
rfield()   { q "$1" -e "SHOW REPLICA STATUS\\G" 2>/dev/null | awk -v f="$2:" '$1 == f {print $2}' || true; }
okmsg()    { printf '\033[32m  OK: %s\033[0m\n' "$*"; }
badmsg()   { printf '\033[31m  NOT YET: %s\033[0m\n' "$*"; }

# ---------------------------------------------------------------- TEST 2 (step 3)
g_break() { test2_break; }
c_break() { test2_check; }
g_fix()   { test2_fix; }
c_fix()   { test2_verify; }

g_prevent1() {
  say "TEST 2 · PREVENT · super_read_only on replicas"
  printf '%s\n' \
    "" \
    "  1. [T3 replica2]  forbid every write that does not come from replication, even for root:" \
    "       SET GLOBAL super_read_only=ON;" \
    "" \
    "  Then press Enter in T0."
}
c_prevent1() {
  local v
  v=$(qv replica2 "SELECT @@global.super_read_only" 2>/dev/null || echo "?")
  if [ "$v" = "1" ]; then okmsg "super_read_only is ON on replica2."; return 0; fi
  badmsg "super_read_only is $v on replica2. Run in T3: SET GLOBAL super_read_only=ON;"
  return 1
}
g_prevent2() {
  printf '%s\n' \
    "" \
    "  2. [T3 replica2]  try the same local change again, outside the binlog. It must be refused (ERROR 1290):" \
    "       SET sql_log_bin=0; UPDATE bank.customers SET email='oops@example.com' WHERE id=7;" \
    "" \
    "  3. [T3 replica2]  switch it off again, so the lab can go on:" \
    "       SET GLOBAL super_read_only=OFF;" \
    "" \
    "  Then press Enter in T0."
}
c_prevent2() {
  local ro e7 s7
  ro=$(qv replica2 "SELECT @@global.super_read_only" 2>/dev/null || echo "?")
  e7=$(qv replica2 "SELECT email FROM bank.customers WHERE id=7" 2>/dev/null || echo "?")
  s7=$(qv source   "SELECT email FROM bank.customers WHERE id=7" 2>/dev/null || echo "?")
  printf '  replica2 id=7: %s     source id=7: %s     super_read_only on replica2: %s\n' "$e7" "$s7" "$ro"
  if [ "$e7" = "oops@example.com" ]; then
    badmsg "the UPDATE went through, so super_read_only was not ON when you ran it. Put the source's value back on replica2 (SET sql_log_bin=0; UPDATE ... WHERE id=7), switch it ON and try again."
    return 1
  fi
  if [ "$ro" != "0" ]; then
    badmsg "super_read_only is still ON. Run in T3: SET GLOBAL super_read_only=OFF;"
    return 1
  fi
  okmsg "the data is untouched and super_read_only is OFF again."
  return 0
}

g_skip1() {
  chain_precheck
  say "TEST 2 · SKIP · an error you can skip, because the end state is already identical"
  printf '%s\n' \
    "" \
    "  1. [T1 source]    a temporary row:" \
    "       INSERT INTO bank.customers VALUES (50,'tmp50@example.com');" \
    "  2. [T3 replica2]  check that it arrived (run it again if it is empty):" \
    "       SELECT * FROM bank.customers WHERE id=50;" \
    "  3. [T3 replica2]  someone deletes the same row by hand, outside the binlog:" \
    "       SET sql_log_bin=0; DELETE FROM bank.customers WHERE id=50;" \
    "" \
    "  Then press Enter in T0."
}
c_skip1() {
  local s r
  s=$(qv source   "SELECT COUNT(*) FROM bank.customers WHERE id=50" 2>/dev/null || echo "?")
  r=$(qv replica2 "SELECT COUNT(*) FROM bank.customers WHERE id=50" 2>/dev/null || echo "?")
  printf '  rows with id 50:  source %s   replica2 %s\n' "$s" "$r"
  if [ "$s" != "1" ]; then badmsg "the source has no row 50. Run step 1 in T1."; return 1; fi
  if [ "$r" != "0" ]; then badmsg "replica2 still has row 50. Run step 3 in T3 (same session: SET sql_log_bin=0; then the DELETE)."; return 1; fi
  okmsg "row 50 exists on the source and was removed by hand on replica2."
  return 0
}
g_skip2() {
  printf '%s\n' \
    "" \
    "  4. [T1 source]    the source deletes the row too:" \
    "       DELETE FROM bank.customers WHERE id=50;" \
    "" \
    "  Then press Enter in T0."
}
c_skip2() {
  local i=0 run errno g s r
  say "CHECK · did replica2 stop with error 1032?"
  while :; do
    run=$(rfield replica2 Replica_SQL_Running)
    [ "$run" = "No" ] && break
    i=$((i + 1))
    [ "$i" -gt 8 ] && break
    sleep 2
  done
  errno=$(rfield replica2 Last_SQL_Errno)
  if [ "$run" = "No" ] && [ "$errno" = "1032" ]; then
    okmsg "replica2 stopped with error 1032: it cannot find the row to delete."
    rstatus replica2
    g=$(qv replica2 "SELECT APPLYING_TRANSACTION FROM performance_schema.replication_applier_status_by_worker WHERE LAST_ERROR_NUMBER <> 0 LIMIT 1" 2>/dev/null || true)
    note "The failing transaction is ${g:-unknown}. Is it safe to skip? Only if skipping leaves the same data as the source:"
    s=$(qv source   "SELECT COUNT(*) FROM bank.customers WHERE id=50" 2>/dev/null || echo "?")
    r=$(qv replica2 "SELECT COUNT(*) FROM bank.customers WHERE id=50" 2>/dev/null || echo "?")
    printf '  rows with id 50:  source %s   replica2 %s\n' "$s" "$r"
    note "Both have no row 50: the DELETE has nothing left to do, so skipping it leaves identical data."
    return 0
  fi
  badmsg "replica2 did not stop with 1032 (SQL thread running: ${run:-?}, errno: ${errno:-?}). Did you run step 4 in T1, after step 3 in T3?"
  return 1
}
g_skip3() {
  local g
  g=$(qv replica2 "SELECT APPLYING_TRANSACTION FROM performance_schema.replication_applier_status_by_worker WHERE LAST_ERROR_NUMBER <> 0 LIMIT 1" 2>/dev/null || true)
  g="${g:-<uuid:n from APPLYING_TRANSACTION>}"
  say "TEST 2 · SKIP · skip it with an empty transaction that has the same GTID"
  printf '%s\n' \
    "" \
    "  5. [T3 replica2]  (one statement per line, you can paste them all):" \
    "       STOP REPLICA;" \
    "       SET GTID_NEXT='$g';" \
    "       BEGIN;" \
    "       COMMIT;" \
    "       SET GTID_NEXT='AUTOMATIC';" \
    "       START REPLICA;" \
    "" \
    "  Then press Enter in T0 and I check that replica2 runs and the three servers hold the same data."
}
c_skip3() { test2_verify; }


# ---------------------------------------------------------------- TEST 4 (step 5)
g_ddl() {
  need_docker
  local s
  s=$(qv mysql1 "SELECT COUNT(*) FROM performance_schema.replication_group_members WHERE MEMBER_STATE='ONLINE'" 2>/dev/null || echo 0)
  [ "${s:-0}" = "3" ] || die "The group is not healthy (ONLINE members: ${s:-0}). Run './demo.sh up-group' (or reset-group) first."
  say "TEST 4 · GROUP · A schema change that skipped the binlog"
  note "State before the incident"
  gstate mysql1
  read_probe 10
  note "The application keeps writing through ProxySQL. I start it for you (it is the application, not your SQL)."
  appload_start
  sleep 3
  printf '%s\n' \
    "" \
    "  The file sql/ddl_without_binlog.sql (inside the nodes: /sql/ddl_without_binlog.sql) holds the four statements:" \
    "       SET GLOBAL super_read_only=OFF;  SET SESSION sql_log_bin=0;" \
    "       ALTER TABLE bank.payments MODIFY account_ref INT NOT NULL;  SET GLOBAL super_read_only=ON;" \
    "  A secondary is super_read_only, so the DBA switches that off first: that is the bypass." \
    "" \
    "  1. [T2 mysql2 = paystrata-gr02]  run the file:" \
    "       SOURCE /sql/ddl_without_binlog.sql;" \
    "  2. [T3 mysql3 = paystrata-gr03]  the same:" \
    "       SOURCE /sql/ddl_without_binlog.sql;" \
    "" \
    "  Keep T1 (the primary) and T4 (the status monitor) in view while you do it." \
    "  Then press Enter in T0 and I wait for the secondaries to fail."
}
c_ddl() {
  local t2 t3 i=0 n=3 m
  say "CHECK · did the incident happen?"
  t2=$(qv mysql2 "SELECT DATA_TYPE FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='bank' AND TABLE_NAME='payments' AND COLUMN_NAME='account_ref'" 2>/dev/null || echo "?")
  t3=$(qv mysql3 "SELECT DATA_TYPE FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='bank' AND TABLE_NAME='payments' AND COLUMN_NAME='account_ref'" 2>/dev/null || echo "?")
  printf '  account_ref type:  mysql2 %s   mysql3 %s   (the primary stays varchar)\n' "$t2" "$t3"
  if [ "$t2" != "int" ] && [ "$t3" != "int" ]; then
    badmsg "no secondary has the INT column yet. Run the four statements in T2 (mysql2) and in T3 (mysql3)."
    return 1
  fi
  note "WATCH: the next VARCHAR row from the primary cannot be applied (error 1677). Waiting for a member to leave the group (up to 60 s)..."
  while :; do
    n=$(qv mysql1 "SELECT COUNT(*) FROM performance_schema.replication_group_members WHERE MEMBER_STATE='ONLINE'" 2>/dev/null || echo 3)
    [ "$n" -lt 3 ] && break
    i=$((i + 1))
    [ "$i" -gt 30 ] && break
    sleep 2
  done
  if [ "$n" -ge 3 ]; then
    badmsg "all 3 members are still ONLINE after 60 s. Is the application still writing? Check './demo.sh status group' and 'docker compose -p repl-demo logs mysql2'."
    return 1
  fi
  okmsg "a member left the group."
  for m in mysql2 mysql3; do
    show "$m" "SELECT CHANNEL_NAME, LAST_ERROR_NUMBER AS errno, LEFT(LAST_ERROR_MESSAGE, 110) AS message FROM performance_schema.replication_applier_status_by_worker WHERE LAST_ERROR_NUMBER <> 0"
  done
  sleep 6
  gstate mysql1
  note "Members in ERROR have left the group, ProxySQL moved them to the offline hostgroup (HG30)."
  read_probe 10
  appload_stop
  note "Reset with ./demo.sh reset-group"
  return 0
}



g_rejoin() {
  say "REJOIN · bring the failed secondaries back with MySQL Shell, as in production (no rebuild of the cluster)"
  printf '%s\n' \
    "" \
    "  T5 is MySQL Shell connected to the primary (paystrata-gr01). If you closed it, open it again:" \
    "       docker exec -it repl-demo-shell-1 mysqlsh --js root:root@paystrata-gr01:3306 --cluster" \
    "" \
    "  In T5 (JavaScript mode), one line at a time:" \
    "    1. look at the cluster, the two secondaries are not ONLINE:" \
    "         cluster.status()      (--cluster already defined the variable 'cluster')" \
    "    2. try a plain rejoin first, for paystrata-gr02:" \
    "         cluster.rejoinInstance('root:root@paystrata-gr02:3306')" \
    "         cluster.status()" \
    "       The node still has account_ref as INT, which the primary's rows cannot be applied to, so expect it to fail again." \
    "    3. when rejoin does not fix it: remove the node and add it back, copying the data from a donor with CLONE:" \
    "         cluster.removeInstance('root:root@paystrata-gr02:3306', {force: true})" \
    "         cluster.addInstance('root:root@paystrata-gr02:3306', {recoveryMethod: 'clone'})" \
    "       (clone wipes the node and restarts mysqld, the container comes back by itself; mysqlsh waits for it)" \
    "    4. the same for paystrata-gr03, then:  cluster.status()" \
    "  Watch T4: the members go back to ONLINE and ProxySQL moves them from HG30 to HG20." \
    "" \
    "  Alternative without mysqlsh (plain SQL): in T2 and T3 run  SOURCE /sql/rejoin_node.sql;" \
    "" \
    "  Then press Enter in T0."
}
c_rejoin() {
  local n=0 i=0 m a b c
  say "CHECK · are the secondaries back?"
  while :; do
    n=$(qv mysql1 "SELECT COUNT(*) FROM performance_schema.replication_group_members WHERE MEMBER_STATE='ONLINE'" 2>/dev/null || echo 0)
    [ "$n" = "3" ] && break
    i=$((i + 1))
    [ "$i" -gt 30 ] && break
    sleep 2
  done
  if [ "$n" != "3" ]; then
    badmsg "only $n of 3 members are ONLINE. Finish the rejoin in T5 (rejoinInstance, or removeInstance + addInstance with clone) for both secondaries, then press Enter again. A member in RECOVERING needs a minute."
    return 1
  fi
  sleep 6
  gstate mysql1
  read_probe 10
  a=$(qv mysql1 "CHECKSUM TABLE bank.payments" | awk '{print $2}')
  b=$(qv mysql2 "CHECKSUM TABLE bank.payments" | awk '{print $2}')
  c=$(qv mysql3 "CHECKSUM TABLE bank.payments" | awk '{print $2}')
  printf '  CHECKSUM bank.payments   mysql1 %s   mysql2 %s   mysql3 %s\n' "$a" "$b" "$c"
  if [ "$a" != "$b" ] || [ "$b" != "$c" ]; then
    badmsg "the members are ONLINE but the data differs. Give recovery a few seconds and press Enter again."
    return 1
  fi
  note "AdminAPI view:"
  $DC exec -T shell mysqlsh --js "root:root@paystrata-gr01:3306" -e "print(dba.getCluster().status())" 2>&1 | sed -n '1,40p'
  okmsg "all 3 members are ONLINE again, the data is identical, and the cluster was never rebuilt."
  return 0
}

# ================================================================== misc
status() {
  need_docker
  $DC ps
  case "${1:-}" in
    chain) lag ;;
    group) gstate mysql1 ;;
    galera) gal_state ;;
  esac
}

load() {
  need_docker
  case "${1:-}" in
    start) loadgen_start ;;
    stop)  loadgen_stop ;;
    *) die "usage: ./demo.sh load [start|stop]" ;;
  esac
}

open_term() {  # open_term <command>: a new Windows Terminal tab (WSL) running the command; else print it for you to paste
  local f; f="$(mktemp /tmp/repl-demo-term.XXXXXX)"
  printf '%s\nexec bash\n' "$1" > "$f"
  if command -v wt.exe >/dev/null 2>&1 && [ -n "${WSL_DISTRO_NAME:-}" ]; then
    wt.exe -w 0 new-tab wsl.exe -d "$WSL_DISTRO_NAME" --cd "$PWD" bash "$f" >/dev/null 2>&1 || true
  elif command -v cmd.exe >/dev/null 2>&1 && [ -n "${WSL_DISTRO_NAME:-}" ]; then
    cmd.exe /c start "" wsl.exe -d "$WSL_DISTRO_NAME" --cd "$PWD" bash "$f" >/dev/null 2>&1 || true
  else
    printf '\033[33mOpen a new Ubuntu terminal and run:\033[0m bash %s\n' "$f"
  fi
}

node_term() {  # node_term <T1> <service> <hostname> <role>: a window that shows the connect command, then runs it
  local cmd="docker exec -it -e MYSQL_PWD=root repl-demo-$2-1 mysql -uroot bank"
  open_term "clear && echo '== $1  $4  ($3) ==' && echo '\$ $cmd' && $cmd"
}

terminals() {
  need_docker
  [ -n "${WSL_DISTRO_NAME:-}" ] || note "Not inside WSL: the terminal windows cannot open by themselves; each command is printed, open a terminal and run it."
  case "${1:-}" in
    chain)
      node_term T1 source   paystrata-db01 "source (master)"
      node_term T2 replica1 paystrata-db02 "replica1 (slave1)"
      node_term T3 replica2 paystrata-db03 "replica2 (slave2)"
      open_term "cd '$PWD' && export COMPOSE_PROJECT_NAME=repl-demo COMPOSE_PROFILES=chain,group,galera && clear && echo '== T4  lag monitor (every 5 s) ==' && while true; do clear; ./demo.sh lag; sleep 5; done"
      note "T1 source, T2 replica1, T3 replica2 (each shows its connect command and is already connected), T4 lag monitor. If no window opens, open one Ubuntu terminal per line printed above (bash /tmp/repl-demo-term.XXXX)."
      ;;
    group)
      node_term T1 mysql1 paystrata-gr01 "mysql1 (primary)"
      node_term T2 mysql2 paystrata-gr02 "mysql2 (secondary)"
      node_term T3 mysql3 paystrata-gr03 "mysql3 (secondary)"
      open_term "cd '$PWD' && ./demo.sh watch group"
      local shcmd="docker exec -it repl-demo-shell-1 mysqlsh --js root:root@paystrata-gr01:3306 --cluster"
      open_term "clear && echo '== T5  MySQL Shell on the primary (paystrata-gr01), JavaScript mode ==' && echo '\$ $shcmd' && $shcmd"
      note "T1 mysql1 (primary), T2 mysql2, T3 mysql3 (each shows its connect command and is already connected), T4 status monitor (members, primary/secondary, ProxySQL hostgroups, every 3 s), T5 MySQL Shell on the primary (for the rejoin)."
      ;;
    galera)
      node_term T1 pxc1 paystrata-px01 "pxc1 (writer)"
      node_term T2 pxc2 paystrata-px02 "pxc2 (writer)"
      node_term T3 pxc3 paystrata-px03 "pxc3 (reader)"
      open_term "cd '$PWD' && ./demo.sh watch galera"
      note "T1 pxc1, T2 pxc2, T3 pxc3 (each shows its connect command and is already connected), T4 monitor (cluster size, state, conflict counters, every 3 s)."
      ;;
    *) die "usage: ./demo.sh terminals [chain|group|galera]" ;;
  esac
}

usage() {
  cat <<'EOF'
Replication demo (Windows WSL2 + Docker Desktop)

Chain (tests 1-3)
  ./demo.sh up-chain        build source -> replica1 -> replica2 (fresh, about 1 minute)
  ./demo.sh test1           lag travels down the chain       (then: ./demo.sh unlock)
  ./step3_broken.sh         replication breaks on replica2: guided, you type the SQL (./demo.sh guide|check <stage>)
  ./demo.sh test3           re-point replica2 to the source (GTID auto-position)
  ./demo.sh lag             compare the replicas with the source (GTIDs)
  ./demo.sh report          database, tables, rows and GTIDs on source, replica1, replica2

Group Replication + ProxySQL (test 4)
  ./demo.sh up-group        build the 3-node group + ProxySQL + MySQL Shell, group adopted as InnoDB Cluster (fresh, about 2 minutes)
  ./demo.sh test4           DDL without binlog on the secondaries (error 1677), runs by itself (AUTO)
  ./step5_group.sh          the same, guided: you run the DDL on the secondaries, then rejoin them in mysqlsh (T5)

Percona XtraDB Cluster / Galera (test 5)
  ./demo.sh up-galera       build the 3-node Galera cluster (fresh, about 3 minutes; the nodes copy the data with SST)
  ./demo.sh test5           two writers change the same row (error 1213), runs by itself
  ./demo.sh galera-log      the conflict lines the nodes wrote to their error log
  ./step6_galera.sh         the same, guided: you type in T1 and T2

Helpers
  ./demo.sh terminals chain|group|galera   open the terminals (Windows Terminal; or prints the commands)
  ./demo.sh status [chain|group]    containers and state
  ./demo.sh load start|stop         write load on the chain source
  ./demo.sh reset-chain | reset-group | reset-galera | down

Environment: STEP=1 (pause before every command), LOCK_SECONDS=60 (shorter lock in test1)
EOF
}

cmd="${1:-help}"
[ "$#" -gt 0 ] && shift
case "$cmd" in
  up-chain)    init_chain ;;
  up-group)    init_group ;;
  reset-chain) init_chain ;;
  reset-group) init_group ;;
  test1)       test1 ;;
  unlock)      unlock ;;
  test2)       test2 "$@" ;;
  test3)       test3 ;;
  test4)       test4 ;;
  up-galera)   init_galera ;;
  reset-galera) init_galera ;;
  test5)       test5 ;;
  galera-log)  need_docker; gal_conflict_log ;;
  guide)       need_docker; f="g_${1:-}"; type "$f" >/dev/null 2>&1 || die "unknown stage '${1:-}'"; "$f" ;;
  check)       need_docker; f="c_${1:-}"; type "$f" >/dev/null 2>&1 || die "unknown stage '${1:-}'"; "$f" ;;
  watch)       need_docker; while true; do clear; date; case "${1:-group}" in chain) lag ;; galera) gal_state ;; *) gstate mysql1 ;; esac; sleep 3; done ;;
  gview)       need_docker; gstate mysql1 ;;
  lag)         need_docker; lag ;;
  report)      need_docker; chain_report ;;
  status)      status "$@" ;;
  load)        load "$@" ;;
  terminals)   terminals "$@" ;;
  down)        need_docker; $DC down -v --remove-orphans ;;
  help|-h|--help) usage ;;
  *) usage; exit 1 ;;
esac
