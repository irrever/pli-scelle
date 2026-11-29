-- Pli Scellé : ménage automatique, quotas et réglages du relais.
-- À lancer une fois, dans l’éditeur SQL du projet, après fichiers-prives.sql et boites-fermees.sql.
-- Il remplace pli_send, pli_send_auth, pli_inv_put et pli_piece_put. Ils gardent tous leurs contrôles, et ajoutent :
--   - les messages non lus sont effacés au bout de 30 jours ;
--   - les invitations sont effacées une semaine après leur expiration ;
--   - une boîte garde au plus 500 messages en attente (réglage « messages_par_boite ») ;
--   - quand la base dépasse la taille réglée (400 Mo par défaut, sous les 500 Mo du plan gratuit), les nouveaux
--     messages, photos et invitations sont refusés, le temps qu’elle se vide.
-- L’appli n’appelle aucune nouvelle fonction : ce script peut être lancé avant ou après la publication.
-- On peut le relancer sans risque.

-- 1) Réglages. Ils se changent dans l’éditeur SQL, sans republier l’appli.
--    Après le passage au plan Pro, mettre octets_base_max à 6000000000 (6 Go, sous les 8 Go du disque) :
--      update public.pli_reglages set valeur = 6000000000 where cle = 'octets_base_max';
create table if not exists public.pli_reglages (
  cle text primary key,
  valeur bigint not null
);
alter table public.pli_reglages enable row level security;
revoke all on public.pli_reglages from public, anon, authenticated;

insert into public.pli_reglages (cle, valeur) values
  ('messages_par_boite', 500),
  ('octets_base_max', 400000000)
on conflict (cle) do nothing;

create or replace function public.pli_reglage(p_cle text, p_defaut bigint)
returns bigint
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce((select r.valeur from public.pli_reglages r where r.cle = p_cle), p_defaut);
$$;

-- 2) La base est-elle pleine ?
create or replace function public.pli_relais_plein()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select pg_database_size(current_database()) > public.pli_reglage('octets_base_max', 400000000);
$$;

-- 3) Ménage. Une invitation expirée reste une semaine, pour que l’appli réponde « expirée » et non « introuvable ».
alter table public.invitations add column if not exists expire_le timestamptz;
update public.invitations
  set expire_le = to_timestamp((data->>'exp')::float8 / 1000)
  where expire_le is null and (data->>'exp') ~ '^[0-9]+$';
create index if not exists invitations_expire_idx on public.invitations (expire_le);
create index if not exists messages_created_idx on public.messages (created_at);

create or replace function public.pli_menage()
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  delete from public.messages where created_at < now() - interval '30 days';
  delete from public.invitations where expire_le < now() - interval '7 days';
  perform public.pli_pieces_purge();
end;
$$;

-- 4) Envois. Mêmes contrôles qu’avant (boîte fermée, taille, expéditeur), puis ménage, plafond par boîte et place de la base.
create or replace function public.pli_send(p_mailbox text, p_payload jsonb)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_id uuid; v_max bigint; v_n bigint;
begin
  if p_mailbox !~ '^[0-9a-f]{64}$' then raise exception 'boîte invalide'; end if;
  if octet_length(p_payload::text) > 30000 then raise exception 'message trop long'; end if;
  if exists (select 1 from public.boites_fermees f where f.mailbox = p_mailbox) then raise exception 'boite fermee'; end if;
  perform public.pli_menage();
  if public.pli_relais_plein() then raise exception 'relais saturé, réessayez plus tard'; end if;
  v_max := public.pli_reglage('messages_par_boite', 500);
  select count(*) into v_n from (select 1 from public.messages m where m.mailbox = p_mailbox limit v_max) s;
  if v_n >= v_max then raise exception 'boîte pleine'; end if;
  insert into public.messages (mailbox, payload) values (p_mailbox, p_payload - 'auth')
  returning id into v_id;
  return v_id;
end;
$$;

create or replace function public.pli_send_auth(p_mailbox text, p_payload jsonb, p_secret text)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_from text; v_b64 text; v_box text; v_id uuid; v_max bigint; v_n bigint;
begin
  if p_mailbox !~ '^[0-9a-f]{64}$' then raise exception 'boîte invalide'; end if;
  v_from := p_payload->>'from';
  if v_from is null or v_from !~ '^[A-Za-z0-9_-]{40,200}$' then raise exception 'expéditeur invalide'; end if;
  -- La boîte d’un expéditeur est l’empreinte SHA-256 de son identité (même calcul que dans l’appli)
  v_b64 := translate(v_from, '-_', '+/');
  v_b64 := rpad(v_b64, length(v_b64) + ((4 - length(v_b64) % 4) % 4), '=');
  v_box := encode(sha256(decode(v_b64, 'base64')), 'hex');
  if not public.box_check(v_box, p_secret) then raise exception 'accès refusé'; end if;
  if octet_length(p_payload::text) > 30000 then raise exception 'message trop long'; end if;
  if exists (select 1 from public.boites_fermees f where f.mailbox = p_mailbox) then raise exception 'boite fermee'; end if;
  perform public.pli_menage();
  if public.pli_relais_plein() then raise exception 'relais saturé, réessayez plus tard'; end if;
  v_max := public.pli_reglage('messages_par_boite', 500);
  select count(*) into v_n from (select 1 from public.messages m where m.mailbox = p_mailbox limit v_max) s;
  if v_n >= v_max then raise exception 'boîte pleine'; end if;
  insert into public.messages (mailbox, payload)
  values (p_mailbox, (p_payload - 'auth') || jsonb_build_object('auth', true))
  returning id into v_id;
  return v_id;
end;
$$;

-- 5) Invitations. L’expiration sert au ménage : elle doit être un nombre (millisecondes, comme dans l’appli).
create or replace function public.pli_inv_put(p_id text, p_data jsonb)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_exp timestamptz;
begin
  if p_id !~ '^[a-z0-9]{8,24}$' then raise exception 'invitation invalide'; end if;
  if octet_length(p_data::text) > 4000 then raise exception 'invitation trop longue'; end if;
  if jsonb_typeof(p_data->'exp') is distinct from 'number' then raise exception 'invitation invalide'; end if;
  v_exp := to_timestamp((p_data->>'exp')::float8 / 1000);
  perform public.pli_menage();
  if public.pli_relais_plein() then raise exception 'relais saturé, réessayez plus tard'; end if;
  insert into public.invitations (id, data, expire_le) values (p_id, p_data, v_exp)
  on conflict (id) do update set data = excluded.data, expire_le = excluded.expire_le;
end;
$$;

-- 6) Photos et documents : mêmes contrôles qu’avant, plus la place de la base.
create or replace function public.pli_piece_put(p_from text, p_secret text, p_destinataire text, p_id text, p_idx integer, p_total integer, p_data text)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_b64 text; v_box text;
begin
  if p_from is null or p_from !~ '^[A-Za-z0-9_-]{40,200}$' then raise exception 'expéditeur invalide'; end if;
  v_b64 := translate(p_from, '-_', '+/');
  v_b64 := rpad(v_b64, length(v_b64) + ((4 - length(v_b64) % 4) % 4), '=');
  v_box := encode(sha256(decode(v_b64, 'base64')), 'hex');
  if not public.box_check(v_box, p_secret) then raise exception 'accès refusé'; end if;
  if p_destinataire !~ '^[0-9a-f]{64}$' then raise exception 'destinataire invalide'; end if;
  if p_total < 1 or p_total > 400 or p_idx < 0 or p_idx >= p_total then raise exception 'morceau invalide'; end if;
  if length(p_data) > 400000 then raise exception 'morceau trop gros'; end if;
  perform public.pli_pieces_purge();
  if public.pli_relais_plein() then raise exception 'relais saturé, réessayez plus tard'; end if;
  -- Un identifiant appartient à un seul envoi : même expéditeur, même destinataire, même nombre de morceaux.
  if exists (select 1 from public.pli_pieces p where p.id = p_id and (p.expediteur <> v_box or p.destinataire <> p_destinataire or p.total <> p_total)) then
    raise exception 'identifiant déjà utilisé';
  end if;
  insert into public.pli_pieces (id, idx, total, destinataire, expediteur, data)
  values (p_id, p_idx, p_total, p_destinataire, v_box, p_data)
  on conflict (id, idx) do update set data = excluded.data;
end;
$$;

-- 7) Droits. Les fonctions internes ne sont ouvertes à personne ; les envois gardent leurs droits.
revoke execute on function public.pli_reglage(text, bigint) from public, anon, authenticated;
revoke execute on function public.pli_relais_plein() from public, anon, authenticated;
revoke execute on function public.pli_menage() from public, anon, authenticated;
grant execute on function public.pli_send(text, jsonb) to anon, authenticated;
grant execute on function public.pli_send_auth(text, jsonb, text) to anon, authenticated;
grant execute on function public.pli_inv_put(text, jsonb) to anon, authenticated;
grant execute on function public.pli_piece_put(text, text, text, text, integer, integer, text) to anon, authenticated;

-- Facultatif : vider aussi quand personne n’envoie (extension pg_cron, une fois par jour).
-- select cron.schedule('menage-relais', '30 3 * * *', $$ select public.pli_menage(); $$);
