-- Differences between HEAD and the working view of the current user.
-- Placeholders are filled by the plugin with quoted identifiers / integers:
--   {table} original table, {view} *_version view, {log} log table,
--   {pkey} primary key column, {head} HEAD revision
WITH mine AS (
    SELECT DISTINCT {pkey} AS k FROM {log}
     WHERE NOT commit AND project = versions.pgvs_user()
),
head AS (
    SELECT * FROM versions.pgvscheckout(NULL::{table}, {head}) h
     WHERE h.{pkey} IN (SELECT k FROM mine)
),
work AS (
    SELECT * FROM {view} w
     WHERE w.{pkey} IN (SELECT k FROM mine)
)
SELECT row_number() OVER () AS rownum, d.*
  FROM (SELECT 'delete'::varchar AS action, a.*
          FROM (SELECT * FROM head EXCEPT SELECT * FROM work) a
        UNION ALL
        SELECT 'insert'::varchar AS action, b.*
          FROM (SELECT * FROM work EXCEPT SELECT * FROM head) b) d
