-- ket:dsr subject_columns=user_id mode=delete
-- ket:sql_exposed: true
CREATE TABLE IF NOT EXISTS ket.a {on_cluster} (id UInt8) ENGINE = Memory;
CREATE ROW POLICY IF NOT EXISTS ket_sql_env ON ket.a USING 1 TO ket_sql_definer;

-- ket:dsr exempt=aggregate
-- ket:sql_exposed: false
CREATE TABLE ket.b (id UInt8) ENGINE = Memory;
