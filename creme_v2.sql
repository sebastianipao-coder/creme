-- Creme v2: check settimanale della domenica, consumi per settimana, ricette con dosi, margine per crema.
-- Le richieste dei punti vendita non si usano più (ordinano dal gestionale): la tabella resta per lo storico.

-- margine di sicurezza sulla media dei consumi, crema per crema
alter table public.creme add column if not exists margine_pct numeric not null default 20 check (margine_pct between 0 and 300);
-- porzioni per sacchetto (bi-porzione = 2), solo informativo
alter table public.creme add column if not exists porzioni numeric not null default 2 check (porzioni > 0);

-- giorno a cui si riferisce il movimento (il check della domenica può essere inserito il lunedì)
alter table public.creme_mov add column if not exists giorno date not null default ((now() at time zone 'Europe/Rome')::date);
create index if not exists creme_mov_giorno on public.creme_mov (giorno);

-- ---------- ricetta: ingredienti per UN sacchetto ----------
create table if not exists public.creme_ingredienti (
  id uuid primary key default gen_random_uuid(),
  crema_id uuid not null references public.creme(id),
  nome text not null,
  qta numeric not null check (qta > 0),
  unita text not null default 'g',
  ordine int not null default 0,
  creato timestamptz not null default now()
);
create index if not exists creme_ingr_crema on public.creme_ingredienti (crema_id, ordine);
alter table public.creme_ingredienti enable row level security;
drop policy if exists creme_ingr_leggi on public.creme_ingredienti;
create policy creme_ingr_leggi on public.creme_ingredienti for select to authenticated using (public.hub_puo('creme'));
drop policy if exists creme_ingr_scrivi on public.creme_ingredienti;
create policy creme_ingr_scrivi on public.creme_ingredienti for all to authenticated
  using (public.hub_puo('creme') and coalesce(public.pv_ok('MC'), false))
  with check (public.hub_puo('creme') and coalesce(public.pv_ok('MC'), false));
grant select, insert, update, delete on public.creme_ingredienti to authenticated;

-- ---------- check settimanale ----------
create table if not exists public.creme_check (
  id uuid primary key default gen_random_uuid(),
  sede text not null check (sede in ('MC','BO','EP','PE','RU','SB')),
  giorno date not null,
  righe jsonb not null default '[]',   -- [{crema, rimaste, buttate, prima}] come scritto sul foglio
  nota text,
  chi uuid default auth.uid(),
  chi_email text,
  creato timestamptz not null default now()
);
create index if not exists creme_check_sede on public.creme_check (sede, giorno desc);
alter table public.creme_check enable row level security;
drop policy if exists creme_check_leggi on public.creme_check;
create policy creme_check_leggi on public.creme_check for select to authenticated using (public.hub_puo('creme') and coalesce(public.pv_ok(sede), false));
grant select on public.creme_check to authenticated;
revoke insert, update, delete on public.creme_check from anon, authenticated;

-- Il check: per ogni crema i sacchetti buttati in settimana (scarto) e quelli chiusi rimasti (conteggio).
-- Ogni check è un record nuovo; i movimenti portano il giorno del check.
create or replace function public.creme_check_settimanale(p_sede text, p_giorno date, p_righe jsonb, p_nota text default null)
returns uuid language plpgsql security definer set search_path to '' as $$
declare r jsonb; v_id uuid := gen_random_uuid(); v_g date := coalesce(p_giorno, (now() at time zone 'Europe/Rome')::date);
  v_righe jsonb := '[]'; v_crema uuid; v_butt numeric; v_rim numeric; v_prima numeric;
begin
  perform private.creme_check(p_sede);
  if v_g > (now() at time zone 'Europe/Rome')::date + 1 or v_g < (now() at time zone 'Europe/Rome')::date - 14 then raise exception 'data del check non valida'; end if;
  for r in select * from jsonb_array_elements(coalesce(p_righe, '[]')) loop
    v_crema := (r->>'crema')::uuid;
    v_butt := coalesce(nullif(r->>'buttate', '')::numeric, 0);
    v_rim := nullif(r->>'rimaste', '')::numeric;
    if v_butt < 0 or v_rim < 0 then raise exception 'quantità non valida'; end if;
    if v_butt = 0 and v_rim is null then continue; end if;
    select coalesce(sum(qta), 0) into v_prima from public.creme_mov where sede = p_sede and crema_id = v_crema;
    if v_butt > 0 then
      v_butt := least(v_butt, greatest(v_prima, 0)); -- non si butta più di quello che c'è
      if v_butt > 0 then perform public.creme_scarta(p_sede, v_crema, v_butt, null, 'check settimanale'); end if;
    end if;
    if v_rim is not null then perform public.creme_conta(p_sede, v_crema, v_rim, 'check settimanale'); end if;
    v_righe := v_righe || jsonb_build_object('crema', v_crema, 'rimaste', v_rim, 'buttate', v_butt, 'prima', v_prima);
  end loop;
  if jsonb_array_length(v_righe) = 0 then raise exception 'scrivi almeno una quantità'; end if;
  -- i movimenti appena creati (stessa transazione) portano il giorno del check
  update public.creme_mov set giorno = v_g where creato = now() and chi = auth.uid() and sede = p_sede and tipo in ('scarto','conteggio');
  insert into public.creme_check (id, sede, giorno, righe, nota, chi_email) values (v_id, p_sede, v_g, v_righe, nullif(trim(p_nota), ''), private.creme_mail());
  return v_id;
end $$;
revoke all on function public.creme_check_settimanale(text, date, jsonb, text) from public, anon;
grant execute on function public.creme_check_settimanale(text, date, jsonb, text) to authenticated;

-- ---------- consumi per settimana (lunedì-domenica) ----------
-- usate = differenza dei conteggi; buttate = scarti; arrivate = consegne ricevute (al netto degli storni)
create or replace view public.creme_consumi with (security_invoker = true) as
  select m.sede, m.crema_id, date_trunc('week', m.giorno)::date as settimana,
    -sum(case when m.tipo = 'conteggio' then m.qta else 0 end) as usate,
    -sum(case when m.tipo = 'scarto' then m.qta else 0 end) as buttate,
    sum(case when m.tipo = 'entrata' or (m.tipo = 'storno' and o.tipo = 'entrata') then m.qta else 0 end) as arrivate,
    sum(case when m.tipo = 'produzione' or (m.tipo = 'storno' and o.tipo = 'produzione') then m.qta else 0 end) as prodotte,
    bool_or(m.tipo = 'conteggio' or (m.tipo = 'scarto' and m.nota = 'check settimanale')) as contata
  from public.creme_mov m left join public.creme_mov o on m.tipo = 'storno' and o.id = m.rif
  group by m.sede, m.crema_id, date_trunc('week', m.giorno);
grant select on public.creme_consumi to authenticated;
revoke all on public.creme_consumi from anon;

-- settimane con check fatto per punto vendita (anche se tutto tornava e non ci sono movimenti)
create or replace view public.creme_check_settimane with (security_invoker = true) as
  select sede, date_trunc('week', giorno)::date as settimana, max(giorno) as giorno, max(creato) as creato, count(*) as volte
  from public.creme_check group by sede, date_trunc('week', giorno);
grant select on public.creme_check_settimane to authenticated;
revoke all on public.creme_check_settimane from anon;
