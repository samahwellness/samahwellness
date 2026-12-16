begin;

create table public.samah_package_reward_uses (
  request_id uuid primary key,
  package_id uuid not null references public.samah_packages(id),
  benefit text not null check (benefit in ('guest_pass', 'cafe_discount', 'workshop_discount')),
  used_on date not null,
  note text check (length(note) <= 250),
  recorded_at timestamptz not null default clock_timestamp(),
  recorded_by uuid not null
);
create unique index samah_package_one_guest_pass
  on public.samah_package_reward_uses (package_id) where benefit = 'guest_pass';
create index samah_package_reward_history
  on public.samah_package_reward_uses (package_id, used_on desc, recorded_at desc);

alter table public.samah_package_reward_uses enable row level security;
revoke all on public.samah_package_reward_uses from public, anon, authenticated;

create function public.samah_package_rewards(p_action text, p_data jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  student_id uuid;
  selected_package public.samah_packages%rowtype;
  use_id uuid;
  use_day date;
  purchase_day date;
  today date := (statement_timestamp() at time zone 'America/Mexico_City')::date;
  benefit_code text;
  use_note text;
begin
  if auth.uid() is null or public.samah_is_staff() is not true then
    raise insufficient_privilege;
  end if;

  student_id := (p_data->>'student')::uuid;
  if student_id is null then raise exception 'Selecciona una ficha de Rewards'; end if;

  if p_action = 'profile' then
    return coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', pkg.id,
        'purchased_on', (pkg.paid_at at time zone 'America/Mexico_City')::date,
        'valid_through', (pkg.paid_at at time zone 'America/Mexico_City')::date + 29,
        'uses', coalesce((
          select jsonb_agg(jsonb_build_object('benefit', u.benefit, 'used_on', u.used_on, 'note', u.note)
                           order by u.used_on desc, u.recorded_at desc, u.request_id)
          from public.samah_package_reward_uses u where u.package_id = pkg.id
        ), '[]'::jsonb)
      ) order by pkg.paid_at desc, pkg.id)
      from public.samah_packages pkg where pkg.student = student_id and pkg.plan = 'Paquete 9'
    ), '[]'::jsonb);
  end if;

  if p_action is distinct from 'record' then raise exception 'Acción de Rewards inválida'; end if;

  select * into selected_package
    from public.samah_packages
    where id = (p_data->>'package_id')::uuid and student = student_id and plan = 'Paquete 9'
    for update;
  if not found then raise exception 'Selecciona un paquete de 9 clases de esta ficha'; end if;

  use_id := (p_data->>'request_id')::uuid;
  use_day := (p_data->>'used_on')::date;
  benefit_code := p_data->>'benefit';
  use_note := nullif(btrim(p_data->>'note'), '');
  purchase_day := (selected_package.paid_at at time zone 'America/Mexico_City')::date;
  if use_id is null or benefit_code is null or benefit_code not in ('guest_pass', 'cafe_discount', 'workshop_discount')
    or coalesce(length(use_note), 0) > 250 then
    raise exception 'Revisa el beneficio y la nota';
  end if;
  if use_day is null or use_day < purchase_day or use_day > least(today, purchase_day + 29) then
    raise exception 'Usa la fecha real del canje, dentro de la vigencia del paquete';
  end if;

  if exists (
    select 1 from public.samah_package_reward_uses u
    where u.request_id = use_id and u.package_id = selected_package.id
      and u.benefit = benefit_code and u.used_on = use_day and u.note is not distinct from use_note
  ) then
    return jsonb_build_object('ok', true);
  end if;
  if benefit_code = 'guest_pass' and exists (
    select 1 from public.samah_package_reward_uses u
    where u.package_id = selected_package.id and u.benefit = 'guest_pass'
  ) then
    raise exception 'El pase de invitado de este paquete ya se canjeó';
  end if;

  insert into public.samah_package_reward_uses (request_id, package_id, benefit, used_on, note, recorded_by)
    values (use_id, selected_package.id, benefit_code, use_day, use_note, auth.uid());
  return jsonb_build_object('ok', true);
end;
$$;

revoke execute on function public.samah_package_rewards(text, jsonb) from public, anon, authenticated;
grant execute on function public.samah_package_rewards(text, jsonb) to authenticated;

notify pgrst, 'reload schema';
commit;
