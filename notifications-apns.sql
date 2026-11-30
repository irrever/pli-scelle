-- Pli Scellé : notifications natives (APNs) pour l’appli de l’App Store.
-- À lancer une fois dans l’éditeur SQL du projet, APRÈS notifications.sql.
-- Un appareil Apple s’inscrit avec { "apns": "<jeton de l’appareil, en hexadécimal>" } ;
-- un navigateur garde { "endpoint": "https://…", … } comme avant.

-- Enregistrer (ou remplacer) l’abonnement d’une boîte : le secret de la boîte est obligatoire
create or replace function public.pli_push_put(p_mailbox text, p_secret text, p_sub jsonb)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if p_mailbox !~ '^[0-9a-f]{64}$' then raise exception 'boîte invalide'; end if;
  if not public.box_check(p_mailbox, p_secret) then raise exception 'accès refusé'; end if;
  if jsonb_typeof(p_sub) <> 'object' or octet_length(p_sub::text) > 2000 then
    raise exception 'abonnement invalide';
  end if;
  if p_sub->>'apns' is not null then
    if p_sub->>'apns' !~ '^[0-9a-f]{32,200}$' then raise exception 'abonnement invalide'; end if;
  elsif p_sub->>'endpoint' is null or p_sub->>'endpoint' !~ '^https://' then
    raise exception 'abonnement invalide';
  end if;
  insert into public.push_subscriptions (mailbox, subscription, updated_at)
  values (p_mailbox, p_sub, now())
  on conflict (mailbox) do update set subscription = excluded.subscription, updated_at = now();
end;
$$;

-- Droits : inchangés (l’appli peut appeler pli_push_put et pli_push_delete, rien d’autre)
revoke execute on function public.pli_push_put(text, text, jsonb) from public;
grant execute on function public.pli_push_put(text, text, jsonb) to anon, authenticated;
