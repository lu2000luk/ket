-- ket:sql_exposed: false
-- Exercises every template variable.
CREATE TABLE IF NOT EXISTS {database}.probe {on_cluster}
(id UInt32, note String)
ENGINE = {engine}ReplacingMergeTree
ORDER BY id;

INSERT INTO {database}.probe (id, note) VALUES (1, 'cluster={cluster}');
