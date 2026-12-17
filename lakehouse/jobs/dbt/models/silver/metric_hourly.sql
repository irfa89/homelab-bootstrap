-- Bronze per hour. subject = a machine ("um890") or an app ("data/pg"). A point at 13:00 covers 12:55-13:00, so it
-- belongs to hour 12.
select
  day || '|' || hour_utc || '|' || subject || '|' || metric as row_key,
  day, hour_utc, kind, subject, metric,
  avg(value) as avg_value,
  max(value) as max_value,
  sum(value) as sum_value,
  count(*) as samples
from (
  select
    day,
    date_trunc('hour', ts - interval 1 second) as hour_utc,
    case when host <> '' then 'machine' else 'app' end as kind,
    case when host <> '' then host else namespace || '/' || app end as subject,
    metric,
    value
  from {{ source('bronze', 'metrics_5m') }}
  where day = date '{{ var("day") }}'
)
group by day, hour_utc, kind, subject, metric
