-- "Is it worse than last week?": each day's value next to the average of the 7 days before it.
-- days_compared < 7: the history is still short, so read the change with care. Reloading an old day does not
-- update the trend of the days after it.
with daily as (
  {% for m in ['cpu_avg_pct', 'mem_avg_pct', 'disk_max_pct', 'temp_max_c'] %}
  select day, 'machine' as kind, machine as subject, '{{ m }}' as metric, {{ m }} as value from {{ ref('machine_daily') }}
  union all
  {% endfor %}
  select day, 'app', namespace || '/' || app, 'mem_avg_mb', mem_avg_mb from {{ ref('app_daily') }}
),
now_ as (
  select * from daily where day = date '{{ var("day") }}' and value is not null
),
before as (
  select kind, subject, metric, avg(value) as value, count(*) as days
  from daily
  where day between date '{{ var("day") }}' - 7 and date '{{ var("day") }}' - 1 and value is not null
  group by kind, subject, metric
)
select
  n.day || '|' || n.subject || '|' || n.metric as row_key,
  n.day, n.kind, n.subject, n.metric, n.value,
  b.value as prev_7d_avg,
  n.value - b.value as change,
  100 * (n.value - b.value) / nullif(b.value, 0) as change_pct,
  coalesce(b.days, 0)::bigint as days_compared
from now_ n
left join before b using (kind, subject, metric)
