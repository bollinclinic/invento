-- A page from before Bookings (a device not refreshed since the release) knows nothing about
-- lists: it saves a day without a "lists" key, and its people without their "list". Without this,
-- such a save would quietly break up the day's lists (everyone left "not in a list").
-- So: when a save carries no "lists" key at all, the day keeps the lists it has, and anyone the
-- page sends back without a list (and still with no room) is put back on the list they were on,
-- matched by their id. A save from the current page always sends "lists" (even []) and is
-- unchanged. Same function as 20261129100000_rota_bookings.sql otherwise.
create or replace function rota_save_day_v2(p_date date, p_expected_updated_at timestamptz, p_day jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_day_id uuid;
  v_current timestamptz;
  v_old_people jsonb;
  v_old_lists jsonb;
  v_people jsonb;
  v_lists jsonb;
  v_rooms jsonb := coalesce(p_day->'rooms', '{}'::jsonb);
  v_room jsonb;
  v_running boolean;
  v_count int := 0;
  v_new rota_days%rowtype;
  v_tags text[];
  n int;
begin
  if not app_can('rota.manage') then
    raise exception 'insufficient privilege' using errcode = '42501';
  end if;
  if p_date is null then raise exception 'Date required'; end if;
  v_people := rota_valid_people(p_day->'people');
  v_lists := rota_valid_lists(p_day->'lists');
  if jsonb_typeof(v_rooms) <> 'object' then raise exception 'Rooms must be an object'; end if;

  select id, updated_at, people, lists into v_day_id, v_current, v_old_people, v_old_lists
    from rota_days where date = p_date for update;
  if v_day_id is not null and (p_expected_updated_at is null or v_current <> p_expected_updated_at) then
    raise exception 'ROTA_CONFLICT' using errcode = 'P0001',
      detail = 'This day was changed by someone else since you started editing.';
  end if;

  -- an old page (no "lists" key): keep the day's lists and who is on them
  if not (coalesce(p_day, '{}'::jsonb) ? 'lists') and v_day_id is not null
     and jsonb_typeof(v_old_lists) = 'array' and jsonb_array_length(v_old_lists) > 0 then
    v_lists := v_old_lists;
    select coalesce(jsonb_agg(
             case when not (e ? 'list') and jsonb_array_length(e->'rooms') = 0
                       and e->>'role' in ('surgeon','anaesthetist','sfa','odp','scrub','recovery','theatre_hca')
                  then e || coalesce((select jsonb_build_object('list', o->>'list') from jsonb_array_elements(coalesce(v_old_people, '[]'::jsonb)) o
                                      where o->>'id' = e->>'id' and o ? 'list' limit 1), '{}'::jsonb)
                  else e end order by ord), '[]'::jsonb)
      into v_people from jsonb_array_elements(v_people) with ordinality a(e, ord);
  end if;

  -- someone whose list is not on the day has no list
  select coalesce(jsonb_agg(case when e ? 'list' and not exists (select 1 from jsonb_array_elements(v_lists) l where l->>'id' = e->>'list')
                                 then e - 'list' else e end order by ord), '[]'::jsonb)
    into v_people from jsonb_array_elements(v_people) with ordinality a(e, ord);

  -- a room runs if it is switched on, or a surgeon is allocated to it
  for n in 1..3 loop
    v_room := coalesce(v_rooms -> n::text, '{}'::jsonb);
    v_running := coalesce((v_room->>'running')::boolean, false)
      or exists (select 1 from jsonb_array_elements(v_people) e
                 where e->>'role' = 'surgeon' and (e->'rooms') @> jsonb_build_array(n));
    if v_running then v_count := v_count + 1; end if;
  end loop;

  insert into rota_days (date, theatres, people, notes, acks, times, lists)
  values (p_date, v_count, v_people, nullif(p_day->>'notes', ''),
          case when jsonb_typeof(p_day->'acks') = 'object' then p_day->'acks' else '{}'::jsonb end,
          case when jsonb_typeof(p_day->'times') = 'object' then p_day->'times' else '{}'::jsonb end,
          v_lists)
  on conflict (date) do update set
    theatres = excluded.theatres, people = excluded.people, notes = excluded.notes,
    acks = excluded.acks, times = excluded.times, lists = excluded.lists
  returning * into v_new;

  for n in 1..3 loop
    v_room := coalesce(v_rooms -> n::text, '{}'::jsonb);
    v_running := coalesce((v_room->>'running')::boolean, false)
      or exists (select 1 from jsonb_array_elements(v_people) e
                 where e->>'role' = 'surgeon' and (e->'rooms') @> jsonb_build_array(n));
    select coalesce(array_agg(distinct btrim(x)) filter (where btrim(x) <> ''), '{}') into v_tags
      from jsonb_array_elements_text(case when jsonb_typeof(v_room->'tags') = 'array' then v_room->'tags' else '[]'::jsonb end) x;
    insert into rota_theatres (day_id, theatre_number, running, tags, la_no_anaesthetist, type, detail, colour,
                               cases, start_time)
    values (v_new.id, n, v_running, v_tags, coalesce((v_room->>'laNoAnaesthetist')::boolean, false),
            case when 'LA' = any(v_tags) and not ('GA' = any(v_tags)) then 'LA' else 'GA' end,
            nullif(v_room->>'detail', ''), nullif(v_room->>'colour', ''),
            case when jsonb_typeof(v_room->'cases') = 'array' then v_room->'cases' else '[]'::jsonb end,
            case when coalesce(v_room->>'startTime', '') ~ '^[0-2][0-9]:[0-5][0-9]$' then (v_room->>'startTime')::time end)
    on conflict (day_id, theatre_number) do update set
      running = excluded.running, tags = excluded.tags, la_no_anaesthetist = excluded.la_no_anaesthetist,
      type = excluded.type, detail = excluded.detail, colour = excluded.colour,
      cases = excluded.cases, start_time = excluded.start_time;
  end loop;

  return jsonb_build_object('ok', true, 'updated_at', v_new.updated_at, 'people', v_people, 'lists', v_lists, 'theatres', v_count);
end;
$$;
revoke execute on function rota_save_day_v2(date, timestamptz, jsonb) from public, anon;
grant execute on function rota_save_day_v2(date, timestamptz, jsonb) to authenticated;
