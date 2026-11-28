-- Saving the procedure groups from the page failed: requests through the website run with Supabase's
-- "safeupdate" guard, which refuses a DELETE with no WHERE clause, even inside a function. Direct
-- database queries (and so the database tests) do not have the guard, so it only showed in the browser.
-- Same function, with an explicit WHERE.
create or replace function util_categories_save(p jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare v_by text := util_gate(); x jsonb; n int := 0;
begin
  if jsonb_typeof(p) <> 'array' or jsonb_array_length(p) = 0 then raise exception 'Keep at least one group'; end if;
  if jsonb_array_length(p) > 40 then raise exception 'Too many groups'; end if;
  for x in select * from jsonb_array_elements(p) loop
    if btrim(coalesce(x->>'name', '')) = '' then raise exception 'Every group needs a name'; end if;
    if lower(btrim(x->>'name')) in ('locals', 'combined', 'other') then
      raise exception '"%" is set by the report itself. Choose another name', btrim(x->>'name');
    end if;
  end loop;
  delete from util_categories where id is not null;
  for x in select * from jsonb_array_elements(p) loop
    n := n + 1;
    insert into util_categories (name, keywords, addon, sort)
    values (btrim(x->>'name'),
            coalesce((select array_agg(distinct lower(btrim(k))) from jsonb_array_elements_text(coalesce(x->'keywords', '[]'::jsonb)) k where btrim(k) <> ''), '{}'),
            coalesce((x->>'addon')::boolean, false), n * 10);
  end loop;
  insert into activity_log (activity, by, note) values ('Utilization groups saved', v_by, n || ' groups');
  return n;
end;
$$;
revoke execute on function util_categories_save(jsonb) from public, anon;
grant execute on function util_categories_save(jsonb) to authenticated;
