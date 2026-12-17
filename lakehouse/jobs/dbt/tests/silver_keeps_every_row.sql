-- Every bronze row of the day is counted in silver, once.
select b.n, s.n from
  (select count(*) as n from {{ source('bronze', 'metrics_5m') }} where day = date '{{ var("day") }}') b,
  (select coalesce(sum(samples), 0) as n from {{ ref('metric_hourly') }} where day = date '{{ var("day") }}') s
where b.n <> s.n or b.n = 0
