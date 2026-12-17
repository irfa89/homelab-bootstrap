-- One row per app and day. Memory in MB, all pods of the app together. hours_seen: hours with at least one pod.
select
  day || '|' || subject as row_key,
  day,
  split_part(subject, '/', 1) as namespace,
  split_part(subject, '/', 2) as app,
  sum(sum_value) filter (where metric = 'mem_mb') / sum(samples) filter (where metric = 'mem_mb') as mem_avg_mb,
  max(max_value) filter (where metric = 'mem_mb') as mem_max_mb,
  coalesce(sum(sum_value) filter (where metric = 'restarts'), 0)::bigint as restarts,
  count(distinct hour_utc) filter (where metric = 'mem_mb') as hours_seen
from {{ ref('metric_hourly') }}
where day = date '{{ var("day") }}' and kind = 'app'
group by day, subject
