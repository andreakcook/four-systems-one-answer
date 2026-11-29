/* Read-only health check: index fragmentation and statistics age for the core tables.
   Run it after large loads. Rough guide: rebuild above 30% fragmentation on indexes over 1,000 pages,
   reorganize between 10% and 30%, and update statistics when modifications exceed about 10% of rows. */
SELECT  table_name        = CONCAT(OBJECT_SCHEMA_NAME(i.object_id), '.', OBJECT_NAME(i.object_id)),
        index_name        = i.name,
        page_count        = ps.page_count,
        fragmentation_pct = CAST(ps.avg_fragmentation_in_percent AS DECIMAL(5, 1)),
        stats_updated     = STATS_DATE(i.object_id, i.index_id),
        rows_in_stats     = sp.rows,
        modified_since    = sp.modification_counter
FROM sys.indexes AS i
CROSS APPLY sys.dm_db_index_physical_stats(DB_ID(), i.object_id, i.index_id, NULL, 'LIMITED') AS ps
OUTER APPLY sys.dm_db_stats_properties(i.object_id, i.index_id) AS sp
WHERE OBJECT_SCHEMA_NAME(i.object_id) IN ('core', 'recon', 'etl', 'stg')
  AND i.index_id > 0
ORDER BY ps.page_count DESC;
