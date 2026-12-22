-- HortiBom: agendamento de backup diário às 03:00 UTC.
-- Execute somente depois de implantar a Edge Function e cadastrar BACKUP_TRIGGER_SECRET
-- nos secrets da função com o mesmo valor usado abaixo no Vault.

create extension if not exists pg_cron with schema pg_catalog;
create extension if not exists pg_net with schema extensions;
create extension if not exists supabase_vault with schema vault;

select vault.create_secret(
  'COLOQUE_AQUI_UM_SEGREDO_FORTE_E_ALEATORIO',
  'hortibom_backup_trigger_secret',
  'Segredo usado pelo agendamento do backup HortiBom'
);

select cron.schedule(
  'hortibom-backup-diario',
  '0 3 * * *',
  $$
  select net.http_post(
    url := 'https://gaemrcrtlkyxxdhscfdp.supabase.co/functions/v1/hortibom-backup',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-backup-secret', (
        select decrypted_secret
        from vault.decrypted_secrets
        where name = 'hortibom_backup_trigger_secret'
        limit 1
      )
    ),
    body := '{}'::jsonb
  );
  $$
);
