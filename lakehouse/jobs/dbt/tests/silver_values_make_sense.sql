-- Percentages between 0 and 100, nothing negative, no hour with more samples than 5-minute steps.
select * from {{ ref('metric_hourly') }}
where day = date '{{ var("day") }}'
  and (max_value < -0.01 or samples > 12 or (metric like '%_pct' and max_value > 100.01) or (metric = 'up' and max_value > 1.01))
