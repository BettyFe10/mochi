-- =========================================================
-- MOCHI - Il proprietario di una voce non si cambia a mano (dall'audit di sicurezza, F16/F6/F26)
-- Problema: il trigger voci_autore lasciava a chi ha creato una voce condivisa la possibilita' di passarla a un'altra persona
-- della lista, con una chiamata diretta all'API. Serviva solo all'eliminazione dell'account, ma valeva sempre. Poiche' i
-- limiti (5000 voci, 20 MB) contano su user_id e non scattano quando cambia solo user_id, si poteva scaricare le proprie voci
-- sulla quota di un'altra persona e ripartire da zero.
-- Ora il passaggio e' permesso SOLO dentro elimina_il_mio_account(), che accende un segnale valido per quella sola transazione
-- (mochi.eredita). Restano tutte le condizioni di prima (chi passa e' l'autore, la voce e' in una lista, chi riceve ne e' membro).
-- Chi usa la app normalmente non nota niente: la app non cambia mai il proprietario di una voce. L'eliminazione dell'account
-- si comporta come prima (stessi passaggi, stessi eredi). Non cambia nessun dato. Si puo' rilanciare.
-- Non serve una versione nuova della app. Incolla tutto in Supabase > SQL Editor > Run. (E' incluso anche in schema.sql, punto 29.)
-- =========================================================

create or replace function public.voci_autore() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if auth.uid() is not null then new.user_id := auth.uid(); end if;
    new.done_by := case when new.done then coalesce(auth.uid(), new.user_id) else null end;
  else
    -- L'autore non si cambia. Unica eccezione: l'eliminazione dell'account (segnale mochi.eredita, acceso solo da
    -- elimina_il_mio_account() per la durata della sua transazione) passa le voci condivise a un'altra persona della stessa lista.
    if not (coalesce(current_setting('mochi.eredita', true), '') = 'on'
            and new.user_id is distinct from old.user_id and auth.uid() = old.user_id and new.lista_id is not null
            and exists (select 1 from public.liste_membri m where m.lista_id = new.lista_id and m.user_id = new.user_id)) then
      new.user_id := old.user_id;
    end if;
    if new.done and not old.done then new.done_by := coalesce(auth.uid(), new.user_id);
    elsif not new.done then new.done_by := null;
    else new.done_by := old.done_by; end if;
  end if;
  return new;
end $$;
revoke all on function public.voci_autore() from public, anon, authenticated;

-- Eliminazione account: come prima (versione del punto 28 / aggiornamento 21), con il segnale acceso solo mentre passa le voci.
create or replace function public.elimina_il_mio_account() returns void
language plpgsql security definer set search_path = public, auth as $$
declare uid uuid := auth.uid(); l record; erede uuid;
begin
  if uid is null then raise exception 'Non autenticato'; end if;
  if not public.origine_consentita() then raise exception 'Origine non consentita'; end if;
  perform set_config('mochi.eredita', 'on', true);   -- vale solo per questa transazione
  for l in select lista_id from public.liste_membri where user_id = uid loop
    select user_id into erede from public.liste_membri where lista_id = l.lista_id and user_id <> uid order by entrata_at, user_id limit 1;
    if erede is not null then
      update public.items set user_id = erede, animale_id = null where lista_id = l.lista_id and user_id = uid;
      update public.liste set proprietaria = erede where id = l.lista_id and proprietaria = uid;
    end if;
  end loop;
  -- Voci create in liste da cui sei GIA' uscita/o: passano al membro piu' anziano di ogni lista (come nell'aggiornamento 21).
  update public.items i
     set user_id = (select m.user_id from public.liste_membri m where m.lista_id = i.lista_id order by m.entrata_at, m.user_id limit 1),
         animale_id = null
   where i.user_id = uid and i.lista_id is not null
     and not exists (select 1 from public.liste_membri m where m.lista_id = i.lista_id and m.user_id = uid)
     and exists (select 1 from public.liste_membri m where m.lista_id = i.lista_id);
  perform set_config('mochi.eredita', '', true);     -- spento prima di cancellare l'account
  delete from auth.users where id = uid;
end $$;
revoke all on function public.elimina_il_mio_account() from public, anon;
grant execute on function public.elimina_il_mio_account() to authenticated;

-- CONTROLLO (dopo averlo lanciato, incolla e lancia questa query: deve rispondere true, true, true)
select (select prosrc like '%mochi.eredita%' from pg_proc where oid = 'public.voci_autore()'::regprocedure) as voci_autore_protetta,
       (select prosrc like '%mochi.eredita%' from pg_proc where oid = 'public.elimina_il_mio_account()'::regprocedure) as account_acceso,
       has_function_privilege('authenticated', 'public.elimina_il_mio_account()', 'execute')
         and not has_function_privilege('anon', 'public.elimina_il_mio_account()', 'execute')
         and not has_function_privilege('authenticated', 'public.voci_autore()', 'execute') as permessi_ok;
