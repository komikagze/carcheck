# -*- coding: utf-8 -*-
"""Сравнивает две базы carcheck по набору снимков (resource_id, sha256).

    python -m collector.db_compare LOCAL CLOUD

Печатает одно слово:
    equal        — наборы снимков совпадают
    local_ahead  — в локальной есть снимки, которых нет в облачной
    cloud_ahead  — в облачной есть снимки, которых нет в локальной
    diverged     — есть и те и другие: линии разошлись, нужно слияние

Нужно локальной задаче, чтобы не затереть данные ни в одну сторону.
Снимки с row_count=0 (неудачные попытки) в сравнении не участвуют.
"""
import sqlite3
import sys


def snapshot_set(path):
    conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        return {(r, s) for r, s in conn.execute(
            "SELECT resource_id, sha256 FROM snapshots WHERE row_count > 0")}
    finally:
        conn.close()


def compare(local_path, cloud_path):
    local, cloud = snapshot_set(local_path), snapshot_set(cloud_path)
    only_local, only_cloud = local - cloud, cloud - local
    if only_local and only_cloud:
        return "diverged", len(only_local), len(only_cloud)
    if only_local:
        return "local_ahead", len(only_local), 0
    if only_cloud:
        return "cloud_ahead", 0, len(only_cloud)
    return "equal", 0, 0


if __name__ == "__main__":
    verdict, n_local, n_cloud = compare(sys.argv[1], sys.argv[2])
    print(verdict)
    print(f"only_local={n_local} only_cloud={n_cloud}", file=sys.stderr)
