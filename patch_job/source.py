"""6.1 Fetch encrypted rows from the dataview (server-side cursor, no full load in memory)."""
from typing import Iterator
import psycopg2
import psycopg2.extras


def fetch_rows(dsn: str, query: str, batch: int = 2000) -> Iterator[dict]:
    conn = psycopg2.connect(dsn)
    try:
        with conn.cursor(name="src_cur", cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            cur.itersize = batch
            cur.execute(query)
            for r in cur:
                yield dict(r)
    finally:
        conn.close()
