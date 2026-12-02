-- migrate:no-transaction
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix ON t (c);
UPDATE t SET c = 1;
