-- SQL editor workload groups on Doris (02 §10.7.4 item 6, §12.2; 11 §4.4; as built #197), shared by every
-- environment's users, applied by Ket.Analytics.Doris.Editor as the Ket admin user; idempotent. The ClickHouse
-- settings profiles' caps that Doris holds per user (query_timeout, exec_mem_limit, connections) are user
-- properties in env.sql; the groups bound concurrency and memory across all editor users.
CREATE WORKLOAD GROUP IF NOT EXISTS ket_sql
PROPERTIES ("cpu_share" = "256", "memory_limit" = "20%", "enable_memory_overcommit" = "false",
            "max_concurrency" = "8", "max_queue_size" = "32", "queue_timeout" = "10000");
CREATE WORKLOAD GROUP IF NOT EXISTS ket_sql_export
PROPERTIES ("cpu_share" = "128", "memory_limit" = "20%", "enable_memory_overcommit" = "false",
            "max_concurrency" = "2", "max_queue_size" = "8", "queue_timeout" = "60000");
