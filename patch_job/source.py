"""Source reader: BigQuery table/view prepared by the Data Platform (already encrypted)."""
from __future__ import annotations

import hashlib
from typing import Iterator

from .validator import OPTIONAL_COLUMNS, REQUIRED_COLUMNS, missing_columns


def chunk_checksum(rows: list[dict]) -> str:
    """Stable checksum of a chunk's source rows (used to detect changed data on re-run)."""
    h = hashlib.sha256()
    for r in rows:
        h.update(f"{r.get('pan_hash')}|{r.get('old_exp_date')}|{r.get('new_exp_date')}\n".encode())
    return h.hexdigest()


class BigQuerySource:
    def __init__(self, project: str, table: str):
        from google.cloud import bigquery  # lazy import

        self._bq = bigquery
        self.client = bigquery.Client(project=project)
        self.table = table

    def check_schema(self) -> None:
        schema = [f.name for f in self.client.get_table(self.table).schema]
        missing = missing_columns(schema)
        if missing:
            raise RuntimeError(f"Source {self.table} is missing columns: {missing}")

    def count(self) -> int:
        row = next(iter(self.client.query(f"SELECT COUNT(*) AS n FROM `{self.table}`").result()))
        return int(row["n"])

    def iter_chunks(self, size: int) -> Iterator[list[dict]]:
        cols = ", ".join(REQUIRED_COLUMNS + OPTIONAL_COLUMNS_PRESENT(self))
        # ORDER BY ทำให้ลำดับแถว -> chunk_no คงที่ทุกครั้งที่รัน (จำเป็นต่อ resume)
        sql = f"SELECT {cols} FROM `{self.table}` ORDER BY pan_hash"
        buf: list[dict] = []
        for row in self.client.query(sql).result(page_size=size):
            buf.append(dict(row))
            if len(buf) == size:
                yield buf
                buf = []
        if buf:
            yield buf


def OPTIONAL_COLUMNS_PRESENT(src: "BigQuerySource") -> tuple[str, ...]:
    names = {f.name for f in src.client.get_table(src.table).schema}
    return tuple(c for c in OPTIONAL_COLUMNS if c in names)
