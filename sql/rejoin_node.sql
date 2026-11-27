-- Rejoin a secondary that left the group, the way you do it in production (no rebuild of the cluster).
-- Run it in the session of every secondary that failed: T2 (mysql2 = paystrata-gr02), T3 (mysql3 = paystrata-gr03):
--     SOURCE /sql/rejoin_node.sql;
--
-- 1. leave the group cleanly (the member is in ERROR with super_read_only=ON)
-- 2. undo the local change, outside the binlog, so the table matches the primary again (VARCHAR)
-- 3. START GROUP_REPLICATION: distributed recovery copies from a donor what the member missed, then it is ONLINE
SELECT @@hostname AS rejoining, @@global.super_read_only AS super_read_only_before;
STOP GROUP_REPLICATION;
SET GLOBAL super_read_only=OFF;
SET SESSION sql_log_bin=0;
ALTER TABLE bank.payments MODIFY account_ref VARCHAR(20) NOT NULL;
SET GLOBAL super_read_only=ON;
START GROUP_REPLICATION;
SELECT @@hostname AS rejoined, MEMBER_STATE FROM performance_schema.replication_group_members WHERE MEMBER_ID = @@server_uuid;
