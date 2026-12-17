{#
  Incremental strategy "replace_partition": delete the rows for this unique_key
  and insert the new ones in ONE Iceberg commit.

  Why not the built-in delete+insert: on DuckDB + Iceberg it makes two commits.
  A crash between them leaves the day deleted, and readers can see it missing.
#}
{% macro get_incremental_replace_partition_sql(arg_dict) %}
  {%- set target = arg_dict["target_relation"] -%}
  {%- set temp = arg_dict["temp_relation"] -%}
  {%- set key = arg_dict["unique_key"] -%}
  {%- set cols = arg_dict["dest_columns"] | map(attribute="quoted") | join(", ") -%}
  begin transaction;
  delete from {{ target }} where {{ key }} in (select {{ key }} from {{ temp }});
  insert into {{ target }} ({{ cols }}) select {{ cols }} from {{ temp }};
  commit;
{% endmacro %}
