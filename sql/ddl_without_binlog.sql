-- Run this file in the sessions of the SECONDARIES: T2 (mysql2 = paystrata-gr02) and T3 (mysql3 = paystrata-gr03).
--     SOURCE /sql/ddl_without_binlog.sql;
--
-- It changes a column on this server ONLY, with the binlog off, so nobody else receives the change:
-- the primary keeps account_ref as VARCHAR, the secondary now has INT.
SELECT @@hostname AS running_on, @@global.super_read_only AS super_read_only_before;
SET GLOBAL super_read_only=OFF;       -- a secondary refuses writes: the DBA switches that off first (the bypass)
SET SESSION sql_log_bin=0;            -- this session writes nothing to the binlog
ALTER TABLE bank.payments MODIFY account_ref INT NOT NULL;
SET GLOBAL super_read_only=ON;
SELECT @@hostname AS ran_on, COLUMN_NAME, COLUMN_TYPE FROM information_schema.COLUMNS
 WHERE TABLE_SCHEMA='bank' AND TABLE_NAME='payments' AND COLUMN_NAME='account_ref';
