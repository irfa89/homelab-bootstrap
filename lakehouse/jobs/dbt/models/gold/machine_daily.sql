-- One row per machine and day. up_pct: how much of the day it answered. Empty = no such reading.
select
  day || '|' || subject as row_key,
  day,
  subject as machine,
  100 * sum(sum_value) filter (where metric = 'up') / sum(samples) filter (where metric = 'up') as up_pct,
  sum(sum_value) filter (where metric = 'cpu_pct') / sum(samples) filter (where metric = 'cpu_pct') as cpu_avg_pct,
  max(max_value) filter (where metric = 'cpu_pct') as cpu_max_pct,
  sum(sum_value) filter (where metric = 'mem_pct') / sum(samples) filter (where metric = 'mem_pct') as mem_avg_pct,
  max(max_value) filter (where metric = 'mem_pct') as mem_max_pct,
  max(max_value) filter (where metric = 'disk_pct') as disk_max_pct,
  max(max_value) filter (where metric = 'backup_disk_pct') as backup_disk_max_pct,
  max(max_value) filter (where metric = 'temp_max_c') as temp_max_c,
  coalesce(sum(samples) filter (where metric = 'up'), 0)::bigint as samples
from {{ ref('metric_hourly') }}
where day = date '{{ var("day") }}' and kind = 'machine'
group by day, subject
