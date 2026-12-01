-- Creme: produzione nel magazzino centrale (MC), consegne ai punti vendita, conteggi e scarti.
-- Stesso progetto Supabase delle altre app. Regole: hub_puo('creme') + pv_ok(sede).
-- Niente sovrascritture: ogni operazione è un movimento nuovo (quantità +/-),
-- le giacenze sono la somma dei movimenti, le correzioni sono storni (movimenti opposti).

-- ---------- anagrafica ----------
create table if not exists public.creme (
  id uuid primary key default gen_random_uuid(),
  nome text not null,
  unita text not null default 'vaschette',
  giorni_scadenza int not null default 5 check (giorni_scadenza between 0 and 365),
  scorta_min numeric not null default 0 check (scorta_min >= 0),
  attiva boolean not null default true,
  note text,
  creato timestamptz not null default now(),
  aggiornato timestamptz not null default now()
);
create unique index if not exists creme_nome_uq on public.creme (lower(nome));
alter table public.creme enable row level security;
drop policy if exists creme_leggi on public.creme;
create policy creme_leggi on public.creme for select to authenticated using (public.hub_puo('creme'));
drop policy if exists creme_nuova on public.creme;
create policy creme_nuova on public.creme for insert to authenticated with check (public.hub_puo('creme') and public.pv_ok('MC'));
drop policy if exists creme_modifica on public.creme;
create policy creme_modifica on public.creme for update to authenticated
  using (public.hub_puo('creme') and public.pv_ok('MC')) with check (public.hub_puo('creme') and public.pv_ok('MC'));
revoke delete on public.creme from anon, authenticated; -- non si cancella: si disattiva
create or replace function private.creme_aggiornato() returns trigger language plpgsql set search_path to '' as $$
begin new.aggiornato := now(); new.creato := old.creato; return new; end $$;
drop trigger if exists creme_aggiornato on public.creme;
create trigger creme_aggiornato before update on public.creme for each row execute function private.creme_aggiornato();

-- ---------- movimenti (solo inserimenti, tramite le funzioni qui sotto) ----------
create table if not exists public.creme_mov (
  id uuid primary key default gen_random_uuid(),
  crema_id uuid not null references public.creme(id),
  sede text not null check (sede in ('MC','BO','EP','PE','RU','SB')),
  tipo text not null check (tipo in ('produzione','uscita','entrata','conteggio','scarto','storno')),
  qta numeric not null check (qta <> 0),
  lotto text not null,
  scadenza date,
  rif uuid,             -- lega uscita MC ed entrata al punto vendita; per gli storni, il movimento stornato
  nota text,
  chi uuid default auth.uid(),
  chi_email text,
  creato timestamptz not null default now()
);
create index if not exists creme_mov_sede on public.creme_mov (sede, crema_id, lotto);
create index if not exists creme_mov_creato on public.creme_mov (creato desc);
create index if not exists creme_mov_rif on public.creme_mov (rif);
alter table public.creme_mov enable row level security;
drop policy if exists creme_mov_leggi on public.creme_mov;
create policy creme_mov_leggi on public.creme_mov for select to authenticated using (public.hub_puo('creme') and public.pv_ok(sede));
revoke insert, update, delete on public.creme_mov from anon, authenticated;

-- giacenza per punto, crema e lotto (rispetta le regole di chi legge)
create or replace view public.creme_giacenze with (security_invoker = true) as
  select sede, crema_id, lotto, min(scadenza) as scadenza, sum(qta) as qta, max(creato) as ultimo
  from public.creme_mov group by sede, crema_id, lotto having sum(qta) <> 0;
grant select on public.creme_giacenze to authenticated;
revoke all on public.creme_giacenze from anon;

-- ---------- richieste dei punti vendita ----------
create table if not exists public.creme_richieste (
  id uuid primary key default gen_random_uuid(),
  sede text not null check (sede in ('BO','EP','PE','RU','SB')),
  crema_id uuid not null references public.creme(id),
  qta numeric not null check (qta > 0),
  nota text,
  stato text not null default 'aperta' check (stato in ('aperta','evasa','annullata')),
  consegna uuid,
  chi uuid default auth.uid(),
  chi_email text,
  creato timestamptz not null default now(),
  chiusa timestamptz
);
create index if not exists creme_rich_aperte on public.creme_richieste (stato, sede);
alter table public.creme_richieste enable row level security;
drop policy if exists creme_rich_leggi on public.creme_richieste;
create policy creme_rich_leggi on public.creme_richieste for select to authenticated using (public.hub_puo('creme') and public.pv_ok(sede));
revoke insert, update, delete on public.creme_richieste from anon, authenticated;

-- ---------- funzioni ----------
create or replace function private.creme_check(p_sede text) returns void
language plpgsql stable security definer set search_path to '' as $$
begin
  if not coalesce(public.hub_puo('creme'), false) then raise exception 'non autorizzato'; end if;
  if p_sede is null or p_sede not in ('MC','BO','EP','PE','RU','SB') then raise exception 'punto vendita non valido'; end if;
  -- pv_ok può restituire null (gestore senza sede in Garage): null = no
  if not coalesce(public.pv_ok(p_sede), false) then raise exception 'non autorizzato per %', case when p_sede = 'MC' then 'il magazzino centrale' else p_sede end; end if;
end $$;

create or replace function private.creme_mail() returns text
language sql stable security definer set search_path to '' as $$ select email::text from auth.users where id = auth.uid() $$;

-- Produzione nel magazzino centrale: crea il lotto (AAMMGG-n) con la sua scadenza
create or replace function public.creme_produci(p_crema uuid, p_qta numeric, p_data date default null, p_nota text default null)
returns text language plpgsql security definer set search_path to '' as $$
declare c record; d date := coalesce(p_data, (now() at time zone 'Europe/Rome')::date); n int; v_lotto text;
begin
  perform private.creme_check('MC');
  if coalesce(p_qta, 0) <= 0 then raise exception 'quantità non valida'; end if;
  select * into c from public.creme where id = p_crema;
  if not found then raise exception 'crema non trovata'; end if;
  perform pg_advisory_xact_lock(hashtext('creme:' || p_crema::text));
  select count(distinct lotto) + 1 into n from public.creme_mov where crema_id = p_crema and tipo = 'produzione' and lotto like to_char(d, 'YYMMDD') || '-%';
  v_lotto := to_char(d, 'YYMMDD') || '-' || n;
  insert into public.creme_mov (crema_id, sede, tipo, qta, lotto, scadenza, nota, chi_email)
    values (p_crema, 'MC', 'produzione', p_qta, v_lotto, d + c.giorni_scadenza, nullif(trim(p_nota), ''), private.creme_mail());
  return v_lotto;
end $$;

-- toglie p_qta da un punto prendendo prima i lotti che scadono prima; restituisce i pezzi presi
create or replace function private.creme_preleva(p_sede text, p_crema uuid, p_qta numeric, p_lotto text default null)
returns table(lotto text, scadenza date, qta numeric) language plpgsql security definer set search_path to '' as $$
declare r record; resto numeric := p_qta; prendo numeric;
begin
  perform pg_advisory_xact_lock(hashtext('creme:' || p_crema::text));
  for r in select m.lotto, min(m.scadenza) sc, sum(m.qta) q from public.creme_mov m
           where m.sede = p_sede and m.crema_id = p_crema and (p_lotto is null or m.lotto = p_lotto)
           group by m.lotto having sum(m.qta) > 0 order by min(m.scadenza) nulls last, m.lotto loop
    exit when resto <= 0;
    prendo := least(resto, r.q); resto := resto - prendo;
    lotto := r.lotto; scadenza := r.sc; qta := prendo; return next;
  end loop;
  if resto > 0 then
    raise exception 'non basta: di % mancano % (%)', (select nome from public.creme where id = p_crema), resto, case when p_sede = 'MC' then 'magazzino centrale' else p_sede end;
  end if;
end $$;

-- Consegna dal magazzino centrale a un punto vendita: righe [{crema, qta}], chiude le richieste indicate
create or replace function public.creme_consegna(p_sede text, p_righe jsonb, p_richieste uuid[] default '{}', p_nota text default null)
returns uuid language plpgsql security definer set search_path to '' as $$
declare v_id uuid := gen_random_uuid(); r jsonb; p record; v_mail text := private.creme_mail(); n int := 0;
begin
  perform private.creme_check('MC');
  if p_sede not in ('BO','EP','PE','RU','SB') then raise exception 'punto vendita non valido'; end if;
  for r in select * from jsonb_array_elements(coalesce(p_righe, '[]')) loop
    if coalesce((r->>'qta')::numeric, 0) <= 0 then continue; end if;
    for p in select * from private.creme_preleva('MC', (r->>'crema')::uuid, (r->>'qta')::numeric) loop
      insert into public.creme_mov (crema_id, sede, tipo, qta, lotto, scadenza, rif, nota, chi_email) values
        ((r->>'crema')::uuid, 'MC', 'uscita', -p.qta, p.lotto, p.scadenza, v_id, coalesce(nullif(trim(p_nota), ''), 'a ' || p_sede), v_mail),
        ((r->>'crema')::uuid, p_sede, 'entrata', p.qta, p.lotto, p.scadenza, v_id, nullif(trim(p_nota), ''), v_mail);
      n := n + 1;
    end loop;
  end loop;
  if n = 0 then raise exception 'niente da consegnare'; end if;
  update public.creme_richieste set stato = 'evasa', consegna = v_id, chiusa = now()
    where id = any(coalesce(p_richieste, '{}')) and sede = p_sede and stato = 'aperta';
  return v_id;
end $$;

-- Conteggio: dico quante ce ne sono, il database registra la differenza (consumo o eccedenza)
create or replace function public.creme_conta(p_sede text, p_crema uuid, p_contate numeric, p_nota text default null)
returns numeric language plpgsql security definer set search_path to '' as $$
declare att numeric; diff numeric; p record; v_mail text := private.creme_mail(); v_lotto text; v_sc date;
begin
  perform private.creme_check(p_sede);
  if p_contate is null or p_contate < 0 then raise exception 'quantità non valida'; end if;
  perform pg_advisory_xact_lock(hashtext('creme:' || p_crema::text));
  select coalesce(sum(qta), 0) into att from public.creme_mov where sede = p_sede and crema_id = p_crema;
  diff := p_contate - att;
  if diff < 0 then -- consumate: tolgo dai lotti che scadono prima
    for p in select * from private.creme_preleva(p_sede, p_crema, -diff) loop
      insert into public.creme_mov (crema_id, sede, tipo, qta, lotto, scadenza, nota, chi_email)
        values (p_crema, p_sede, 'conteggio', -p.qta, p.lotto, p.scadenza, nullif(trim(p_nota), ''), v_mail);
    end loop;
  elsif diff > 0 then -- ce ne sono più del previsto: le aggiungo all'ultimo lotto arrivato
    select m.lotto, max(m.scadenza) into v_lotto, v_sc from public.creme_mov m where m.sede = p_sede and m.crema_id = p_crema
      group by m.lotto order by max(m.creato) desc limit 1;
    insert into public.creme_mov (crema_id, sede, tipo, qta, lotto, scadenza, nota, chi_email)
      values (p_crema, p_sede, 'conteggio', diff, coalesce(v_lotto, 'senza lotto'), v_sc, coalesce(nullif(trim(p_nota), ''), 'più del previsto'), v_mail);
  end if;
  return diff;
end $$;

-- Scarto (scaduta, rovinata…): da un lotto preciso o dai primi in scadenza
create or replace function public.creme_scarta(p_sede text, p_crema uuid, p_qta numeric, p_lotto text default null, p_nota text default null)
returns void language plpgsql security definer set search_path to '' as $$
declare p record; v_mail text := private.creme_mail();
begin
  perform private.creme_check(p_sede);
  if coalesce(p_qta, 0) <= 0 then raise exception 'quantità non valida'; end if;
  for p in select * from private.creme_preleva(p_sede, p_crema, p_qta, nullif(p_lotto, '')) loop
    insert into public.creme_mov (crema_id, sede, tipo, qta, lotto, scadenza, nota, chi_email)
      values (p_crema, p_sede, 'scarto', -p.qta, p.lotto, p.scadenza, nullif(trim(p_nota), ''), v_mail);
  end loop;
end $$;

-- Storno: annulla un movimento sbagliato aggiungendo il movimento opposto (le consegne si stornano intere)
create or replace function public.creme_storna(p_mov uuid, p_nota text default null)
returns int language plpgsql security definer set search_path to '' as $$
declare m record; x record; n int := 0; v_mail text := private.creme_mail();
begin
  perform private.creme_check('MC');
  select * into m from public.creme_mov where id = p_mov;
  if not found then raise exception 'movimento non trovato'; end if;
  if m.tipo = 'storno' then raise exception 'uno storno non si storna'; end if;
  perform pg_advisory_xact_lock(hashtext('creme:' || m.crema_id::text));
  for x in select * from public.creme_mov where (case when m.tipo in ('uscita','entrata') then rif = m.rif and tipo in ('uscita','entrata') else id = m.id end) loop
    if exists (select 1 from public.creme_mov where tipo = 'storno' and rif = x.id) then raise exception 'già stornato'; end if;
    insert into public.creme_mov (crema_id, sede, tipo, qta, lotto, scadenza, rif, nota, chi_email)
      values (x.crema_id, x.sede, 'storno', -x.qta, x.lotto, x.scadenza, x.id, coalesce(nullif(trim(p_nota), ''), 'storno ' || x.tipo), v_mail);
    n := n + 1;
  end loop;
  if m.tipo in ('uscita','entrata') then
    update public.creme_richieste set stato = 'aperta', consegna = null, chiusa = null where consegna = m.rif and stato = 'evasa';
  end if;
  return n;
end $$;

-- Richieste del punto vendita: righe [{crema, qta}]
create or replace function public.creme_richiedi(p_sede text, p_righe jsonb, p_nota text default null)
returns int language plpgsql security definer set search_path to '' as $$
declare r jsonb; n int := 0; v_mail text := private.creme_mail();
begin
  perform private.creme_check(p_sede);
  if p_sede = 'MC' then raise exception 'scegli il punto vendita'; end if;
  for r in select * from jsonb_array_elements(coalesce(p_righe, '[]')) loop
    if coalesce((r->>'qta')::numeric, 0) <= 0 then continue; end if;
    if not exists (select 1 from public.creme where id = (r->>'crema')::uuid and attiva) then raise exception 'crema non disponibile'; end if;
    insert into public.creme_richieste (sede, crema_id, qta, nota, chi_email) values (p_sede, (r->>'crema')::uuid, (r->>'qta')::numeric, nullif(trim(p_nota), ''), v_mail);
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'niente da richiedere'; end if;
  return n;
end $$;

create or replace function public.creme_annulla_richiesta(p_id uuid)
returns void language plpgsql security definer set search_path to '' as $$
declare v_sede text;
begin
  select sede into v_sede from public.creme_richieste where id = p_id and stato = 'aperta';
  if not found then raise exception 'richiesta non più aperta'; end if;
  perform private.creme_check(v_sede);
  update public.creme_richieste set stato = 'annullata', chiusa = now() where id = p_id and stato = 'aperta';
end $$;

revoke all on function private.creme_check(text), private.creme_mail(), private.creme_preleva(text, uuid, numeric, text) from public, anon, authenticated;
revoke all on function public.creme_produci(uuid, numeric, date, text), public.creme_consegna(text, jsonb, uuid[], text),
  public.creme_conta(text, uuid, numeric, text), public.creme_scarta(text, uuid, numeric, text, text), public.creme_storna(uuid, text),
  public.creme_richiedi(text, jsonb, text), public.creme_annulla_richiesta(uuid) from public, anon;
grant execute on function public.creme_produci(uuid, numeric, date, text), public.creme_consegna(text, jsonb, uuid[], text),
  public.creme_conta(text, uuid, numeric, text), public.creme_scarta(text, uuid, numeric, text, text), public.creme_storna(uuid, text),
  public.creme_richiedi(text, jsonb, text), public.creme_annulla_richiesta(uuid) to authenticated;

-- ---------- "Le mie app": Creme tra le app che si possono dare ----------
create or replace function public.hub_imposta(p_user uuid, p_approvato boolean, p_apps text[], p_sede text, p_ruolo_garage text default null)
returns void language plpgsql security definer set search_path to '' as $$
declare v_apps text[]; v_admin boolean;
begin
  if not public.hub_is_admin() then raise exception 'non autorizzato'; end if;
  if p_user = auth.uid() and not p_approvato then raise exception 'non puoi togliere l''accesso a te stesso'; end if;
  if p_sede is not null and p_sede not in ('BO','EP','PE','RU','SB') then raise exception 'punto vendita non valido'; end if;
  select coalesce(admin, false) into v_admin from private.hub_permessi where user_id = p_user;
  if coalesce(v_admin, false) then p_sede := null; p_ruolo_garage := 'admin'; end if;
  select coalesce(array_agg(distinct a), '{}') into v_apps from unnest(coalesce(p_apps, '{}')) a where a in ('garage','prenotazioni','giornate','budget','creme');
  if not p_approvato then v_apps := '{}'; end if;
  insert into private.hub_permessi (user_id, approvato, apps, sede, aggiornato) values (p_user, p_approvato, v_apps, p_sede, now())
  on conflict (user_id) do update set approvato = excluded.approvato, apps = excluded.apps, sede = excluded.sede, aggiornato = now();
  perform private.allinea_garage(p_user, 'garage' = any(v_apps), p_sede, p_ruolo_garage);
end $$;

create or replace function public.hub_io() returns jsonb
language sql stable security definer set search_path to '' as $$
  select jsonb_build_object(
    'email', (select email from auth.users where id = auth.uid()),
    'approvato', coalesce(p.approvato, false) or m.user_id is not null,
    'admin', coalesce(p.admin and p.approvato, false),
    'sede', coalesce(p.sede, m.sede),
    'apps', (select coalesce(array_agg(distinct a), '{}') from unnest(
              case when coalesce(p.approvato, false) then case when p.admin then array['prenotazioni','giornate','budget','creme'] else p.apps end else '{}'::text[] end
              || case when m.user_id is not null then array['garage'] else '{}'::text[] end) a
              where a <> 'garage' or m.user_id is not null),
    'garage', case when m.user_id is null then null else jsonb_build_object('ruolo', m.ruolo, 'sede', m.sede) end)
  from (select auth.uid() as uid) x
  left join private.hub_permessi p on p.user_id = x.uid
  left join public.membri m on m.user_id = x.uid
  where x.uid is not null;
$$;

-- permessi sulle tabelle (in questo progetto non sono dati in automatico)
grant select, insert, update on public.creme to authenticated;
grant select on public.creme_mov, public.creme_richieste to authenticated;
