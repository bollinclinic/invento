-- Theatre Utilization report (Records). Developer only until someone is ticked in Security group.
--
--   util_categories        : the procedure groups (editable). A procedure goes in ONE group: Locals
--                            (anything under local anaesthetic) first, then keyword groups; two main
--                            groups at once is "Combined"; an add-on group (e.g. liposuction) only
--                            counts when no main group matches.
--   util_anaes_decisions   : "these two anaesthetist names are the same person / different people".
--   util_rota_starts()     : each theatre's "List starts" from the rota, for time lost before the first
--                            patient, and theatres booked with no patients.
-- Tables have row level security on and NO policies: they are reached only through the functions
-- below, which check app_can('util.view').

insert into app_permissions (sort, key, grp, label, kind, min_rank, locked, server, detail) values
  (256, 'util.view', 'Records', 'Theatre Utilization', 'view', 4, false, true,
   'Theatre times, utilisation and data completeness, and correcting anaesthetist names in the theatre sheet');

create table util_categories (
  id uuid primary key default gen_random_uuid(),
  name text not null check (btrim(name) <> '' and length(name) <= 60),
  keywords text[] not null default '{}',
  addon boolean not null default false,
  sort int not null default 0,
  updated_at timestamptz not null default clock_timestamp()
);
create unique index util_categories_name_uq on util_categories (lower(btrim(name)));

create table util_anaes_decisions (
  id uuid primary key default gen_random_uuid(),
  name_a text not null,
  name_b text not null,
  decision text not null check (decision in ('same', 'different')),
  canonical text,
  set_by text,
  created_at timestamptz not null default clock_timestamp(),
  unique (name_a, name_b),
  check (name_a < name_b),
  check (decision = 'different' or canonical is not null)
);

do $$
declare t text;
begin
  foreach t in array array['util_categories', 'util_anaes_decisions'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from public, anon, authenticated', t);
  end loop;
end $$;

-- the starting groups; all of them can be changed on the page
insert into util_categories (name, keywords, addon, sort) values
  ('Breast', array['breast','breat','augment','augmentation','mastopexy','masto','reduction','bba','bbr','ba','implant','implants',
                   'capsulectomy','gynaecomastia','gynecomastia','nipple','gigantamastia','gigantomastia','uplift','chest'], false, 10),
  ('Abdominal', array['abdominoplasty','abdo','tummy','fdl','fleur','abdomen','umbilicoplasty','umbilical','mesh'], false, 20),
  ('Face and neck', array['facelift','face','necklift','neck','blepharoplasty','bleph','browlift','brow','chin','eyelid','eyelids'], false, 30),
  ('ENT', array['rhinoplasty','septoplasty','septorhinoplasty','otoplasty','pinnaplasty','nose','nasal','tonsil','tonsillectomy','sinus','turbinate'], false, 40),
  ('Gynae', array['labiaplasty','labia','vaginoplasty','clitoral'], false, 50),
  ('Body', array['liposuction','lipo','vaser','renuvion','brachioplasty','arm','arms','thigh','thighs','fat transfer','buttock','bbl','back'], true, 60);

create or replace function util_gate() returns text
language plpgsql stable security definer set search_path = public as $$
begin
  if not app_can('util.view') then
    raise exception 'insufficient privilege' using errcode = '42501';
  end if;
  return coalesce((select display_name from profiles where id = auth.uid()), 'unknown');
end;
$$;
revoke execute on function util_gate() from public, anon, authenticated;

-- Everything the page needs: the groups, the name decisions (anaesthetists here, and the surgeon ones
-- made in the TML Report), and each company's surgeon list (names only, no prices or terms).
create or replace function util_get_config() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform util_gate();
  return jsonb_build_object(
    'categories', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'keywords', to_jsonb(c.keywords), 'addon', c.addon, 'sort', c.sort)
                            order by c.sort, lower(c.name)) from util_categories c), '[]'::jsonb),
    'anaesNames', coalesce((select jsonb_agg(jsonb_build_object('a', d.name_a, 'b', d.name_b, 'decision', d.decision, 'canonical', d.canonical))
                            from util_anaes_decisions d), '[]'::jsonb),
    'surgeonNames', coalesce((select jsonb_agg(jsonb_build_object('a', n.name_a, 'b', n.name_b, 'decision', n.decision, 'canonical', n.canonical))
                              from tml_name_decisions n), '[]'::jsonb),
    'companies', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name,
                              'surgeons', coalesce((select jsonb_agg(s.surgeon order by lower(s.surgeon)) from tml_company_surgeons s where s.company_id = c.id), '[]'::jsonb))
                            order by lower(c.name)) from tml_companies c where c.active), '[]'::jsonb)
  );
end;
$$;

-- each theatre's List starts, and whether it was booked, from the rota
create or replace function util_rota_starts(p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform util_gate();
  return coalesce((select jsonb_agg(jsonb_build_object(
      'date', d.date, 'room', t.theatre_number, 'start', to_char(t.start_time, 'HH24:MI'),
      'running', coalesce(t.running, false)
                 or exists (select 1 from jsonb_array_elements(coalesce(d.people, '[]'::jsonb)) p
                            where p->>'role' = 'surgeon' and (p->'rooms') @> to_jsonb(t.theatre_number)))
      order by d.date, t.theatre_number)
    from rota_days d join rota_theatres t on t.day_id = d.id
    where d.date between p_from and p_to and t.theatre_number between 1 and 3), '[]'::jsonb);
end;
$$;

-- p: [{name, keywords:[...], addon}], in order. Replaces the whole set.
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
  delete from util_categories;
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

-- 'different' is remembered; 'same' is remembered with the correct name (the sheet is corrected by the
-- page through the Worker, one checked cell at a time).
create or replace function util_anaes_decide(p_a text, p_b text, p_decision text, p_canonical text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_by text := util_gate();
  v_a text := lower(regexp_replace(btrim(coalesce(p_a, '')), '\s+', ' ', 'g'));
  v_b text := lower(regexp_replace(btrim(coalesce(p_b, '')), '\s+', ' ', 'g'));
  v_name text := nullif(regexp_replace(btrim(coalesce(p_canonical, '')), '\s+', ' ', 'g'), '');
begin
  if v_a = '' or v_b = '' or v_a = v_b then raise exception 'Choose two different names'; end if;
  if p_decision not in ('same', 'different') then raise exception 'Unknown decision'; end if;
  if p_decision = 'same' and v_name is null then raise exception 'Choose the correct name'; end if;
  insert into util_anaes_decisions (name_a, name_b, decision, canonical, set_by)
  values (least(v_a, v_b), greatest(v_a, v_b), p_decision, case when p_decision = 'same' then v_name end, v_by)
  on conflict (name_a, name_b) do update
    set decision = excluded.decision, canonical = excluded.canonical, set_by = excluded.set_by, created_at = clock_timestamp();
  insert into activity_log (activity, name, by, note)
  values ('Anaesthetist names', p_a || ' / ' || p_b, v_by,
          case when p_decision = 'same' then 'Same person: ' || v_name else 'Different people' end);
end;
$$;

-- corrections made to the theatre sheet from this report, in the same log as the TML Report's
create or replace function util_log_fixes(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_by text := util_gate();
begin
  insert into tml_fix_log (by, on_date, pat, field, old_value, new_value)
  select v_by, x->>'date', x->>'pat', x->>'field', x->>'old', x->>'new'
  from jsonb_array_elements(coalesce(p, '[]'::jsonb)) x;
end;
$$;

do $$
declare f text;
begin
  foreach f in array array['util_get_config()', 'util_rota_starts(date,date)', 'util_categories_save(jsonb)',
    'util_anaes_decide(text,text,text,text)', 'util_log_fixes(jsonb)'] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
