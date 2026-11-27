# PayStrata Lab: Replication Topologies and Incidents (Windows / WSL2)

Hands-on lab for **Session 3** of *Database Reliability & High Availability in Production*.
Three replication topologies, five incidents, each one reproduced on your own machine with Docker.
This is the **Windows (WSL2)** version. For macOS / Linux: [paystrata-topologies-lab](https://github.com/kiki-irina/paystrata-topologies-lab).

> MySQL 8.4 · GTID · Group Replication · ProxySQL · MySQL Shell · Percona XtraDB Cluster (Galera)

---

## The story

PayStrata keeps its payments in MySQL 8.4. The design changes three times, and every design brings its own incident.

```mermaid
flowchart LR
    subgraph T1["Topology 1: GTID chain (async)"]
      S[source] --> R1[replica1] --> R2[replica2]
    end
    subgraph T2["Topology 2: Group Replication"]
      P[ProxySQL] --> G1[(mysql1 PRIMARY)]
      P --> G2[(mysql2)]
      P --> G3[(mysql3)]
    end
    subgraph T3["Topology 3: Galera"]
      X1[(pxc1)] <--> X2[(pxc2)] <--> X3[(pxc3)]
    end
    T1 --> T2 --> T3
```

| # | Topology | Test | What goes wrong |
|---|----------|------|-----------------|
| 1 | Chain | **Lag** | Lock `replica1`: the lag travels down the chain to `replica2` |
| 2 | Chain | **Broken replica** | Someone edits a row on a replica "just this once": replication stops (error **1062**) |
| 3 | Chain | **Re-point** | `replica2` reads from the source with GTID auto-position, no transaction lost or repeated |
| 4 | Group Replication + ProxySQL | **DDL without binlog** | `sql_log_bin=0` on the secondaries: they leave the group (error **1677**), ProxySQL moves them to the offline hostgroup |
| 5 | Percona XtraDB Cluster | **Two writers, one row** | Certification aborts one transaction (error **1213**). Multi-writer has a different contract. *(in class: if time allows)* |

---

## Quick start

```bash
cd ~
git clone https://github.com/kiki-irina/paystrata-topologies-lab-windows.git
cd paystrata-topologies-lab-windows
chmod 755 *.sh
./step1_chain.sh        # builds source -> replica1 -> replica2 and prints the report
```

**Requirements:**

- Windows 10 (22H2) or 11 with Docker Desktop (WSL 2 backend, the default)
- WSL2 with Ubuntu. The scripts are bash scripts: **run every command in the Ubuntu terminal**, inside the Linux file system (`~`), not under `/mnt/c`
- CPU and memory for WSL2 set in `C:\Users\<you>\.wslconfig`
- Git inside Ubuntu
- Ports 3310-3312, 3321-3323, 3331-3333, 6032 and 6033 free

**The full step-by-step setup (WSL2, Docker Desktop, `.wslconfig`) is in [`WINDOWS_SETUP.txt`](WINDOWS_SETUP.txt).**

---

## The order

| Step | Command | What happens |
|------|---------|--------------|
| 1 | `./step1_chain.sh` | Build the chain, check the state |
| 2 | `./step2_lag.sh` | **Test 1:** lock `replica1`, write on the source, watch the lag |
| 3 | `./step3_broken.sh` | **Test 2:** `replica2` breaks (1062), the fix, the prevention (`super_read_only`) |
| 4 | `./step4_repoint.sh` | **Test 3:** re-point `replica2` to the source |
| 5 | `./step5_group.sh` | **Test 4:** Group Replication + ProxySQL, DDL without binlog, rejoin with MySQL Shell |
| 6 | `./step6_galera.sh` | **Test 5:** Galera, two writers on the same row |

Then: `./clean.sh` destroys everything, `./run_all.sh` runs steps 1-6 without stops and cleans up.

Steps 2-4 build on each other, run them in this order. Step 4 needs the fix from step 3.

**Guided steps (3, 5 and 6).** You type the SQL yourself, in the sessions the script opens. The script only says *what* to type and *where*, waits for your Enter, then **checks the result**. If something is missing, it says what, and waits again. Steps 1, 2 and 4 run their own SQL.

`AUTO=1` runs the guided steps without you (this is what `run_all.sh` uses).

---

## What runs where

| Profile | Services | Ports on your machine |
|---------|----------|-----------------------|
| `chain` | `source`, `replica1`, `replica2` | 3310, 3311, 3312 |
| `group` | `mysql1`, `mysql2`, `mysql3` + `proxysql`, `client`, `shell` | 3321-3323; ProxySQL 6033 (application), 6032 (admin) |
| `galera` | `pxc1`, `pxc2`, `pxc3` (every node takes writes) | 3331, 3332, 3333 |

ProxySQL hostgroups: **HG10** writer, **HG11** backup writer, **HG20** readers, **HG30** offline.

The Galera part uses 3 nodes and no ProxySQL; the slides draw 5.

---

## Handy commands

```bash
./demo.sh terminals chain     # opens Windows Terminal tabs: T1 source, T2 replica1, T3 replica2
./demo.sh terminals group     # T1-T3 = mysql1-3, T4 = status monitor
./demo.sh terminals galera    # T1-T3 = pxc1-3, T4 = status monitor
./demo.sh status              # state of every topology
./demo.sh galera-log          # the conflict log of the Galera nodes
./demo.sh reset-chain         # clean start (also: reset-group, reset-galera)
```

Open a session by hand, for example on the source:

```bash
docker exec -it -e MYSQL_PWD=root repl-demo-source-1 mysql -uroot bank
```

---

## What to look for

- **Lag:** `Seconds_Behind_Source` on `replica1` and `replica2`. Why does `replica2` fall behind a replica that is only *locked*?
- **1062:** `Last_SQL_Errno` and the GTID of the transaction that stops the SQL thread.
- **1677:** `performance_schema.replication_group_members` and ProxySQL `runtime_mysql_servers`. `rejoinInstance` fails here, because the DDL is in no binlog.
- **1213:** `wsrep_local_bf_aborts`, `wsrep_local_cert_failures`, `wsrep_cluster_size`. It is not a classic InnoDB deadlock, so it will **not** show in `SHOW ENGINE INNODB STATUS`. Use `./demo.sh galera-log`.

---

## Experiments to try on your own

See `LAB_GUIDE.txt`, section *Experiments to try*. Two ideas to start with:

1. Lock `replica1` again after step 4: `replica2` now reads from the source, so it no longer falls behind.
2. In Galera, kill one node and watch `wsrep_cluster_size`. Then kill a second one: what does the last node do without quorum?

---

## Files

| File | Purpose |
|------|---------|
| `WINDOWS_SETUP.txt` | WSL2, Docker Desktop and `.wslconfig`, step by step |
| `LAB_GUIDE.txt` | Every step, manual commands, experiments (the long version of this page) |
| `demo.sh` | The engine: all tests, checks and the `terminals` helper |
| `step1_chain.sh` ... `step6_galera.sh` | One script per step |
| `docker-compose.yml` | Services, grouped in profiles `chain`, `group`, `galera` |
| `conf/` | `chain.cnf`, `group.cnf`, `galera.cnf`, `proxysql.cnf` |
| `sql/` | `ddl_without_binlog.sql`, `rejoin_node.sql` |
| `lib_stage.sh` | The guided-step helper (prints, waits, checks) |

The passwords in this repository (for example `root`) are lab-only values.
