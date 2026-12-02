"""Parquet fixtures, as DuckDB queries, shared by pytest and the Stata tests."""

SMALL = "SELECT * FROM (VALUES (1, 'a', 2.5), (2, 'b', NULL), (3, 'c', 7.0)) t(x, s, v)"

# 100,000 rows (written in 10 row groups), sorted by state; note is incompressible, so it is
# most of the file (about 4.6 MB)
BIG = """SELECT i AS id, ['AK', 'CT', 'MA', 'NY', 'TX'][i // 20000 + 1] AS state,
                lpad(((i * 7919) % 100000)::VARCHAR, 5, '0') AS zip, md5(i::VARCHAR) || md5((i + 1)::VARCHAR) AS note
         FROM range(100000) t(i)"""

# 64-bit integers that fit a Stata long, that a double holds exactly, and that it does not
WIDE = """SELECT * FROM (VALUES
              (1, 1::BIGINT, 1::BIGINT, 1::BIGINT, 1::UBIGINT, 'a'),
              (2, 2147483620::BIGINT, 3000000000::BIGINT, 9007199254740993::BIGINT, 18446744073709551615::UBIGINT, 'bb'),
              (3, -2147483647::BIGINT, -9007199254740992::BIGINT, NULL, NULL, NULL)) t(id, fits, mid, big, ubig, s)"""

CORE = {  # a column that changes type, and one that some years lack, as in a yearly product
    "core/core_2007.parquet": "SELECT * FROM (VALUES ('1003', 1.0::DOUBLE, DATE '2007-05-01', 'CT'), "
                              "('1004', 2.0::DOUBLE, DATE '2007-06-01', 'NY')) t(id, entity, startdate, state)",
    "core/core_2020.parquet": "SELECT * FROM (VALUES (1005::BIGINT, '1', 'CT'), (1006::BIGINT, '2', 'MA')) t(id, entity, state)",
    "core/core_2021.parquet": "SELECT * FROM (VALUES (1007::BIGINT, '1', 'CT')) t(id, entity, state)",
}

# A Parquet file with no columns, which DuckDB cannot read (a footer that holds only the root of
# its schema, in Thrift's compact encoding): a folder read leaves it out
_NO_COLUMNS_FOOTER = bytes([0x15, 0x02, 0x19, 0x1C, 0x48, 0x06]) + b"schema" + bytes([0x15, 0x00, 0x00, 0x16, 0x00, 0x19, 0x0C, 0x00])
NO_COLUMNS = b"PAR1" + _NO_COLUMNS_FOOTER + len(_NO_COLUMNS_FOOTER).to_bytes(4, "little") + b"PAR1"
