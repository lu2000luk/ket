-- ket:sql_exposed: true
CREATE TABLE IF NOT EXISTS ket.a (id UInt8) ENGINE = Memory;

-- ket:dsr exempt=aggregate
CREATE TABLE ket.b (id UInt8) ENGINE = Memory;
