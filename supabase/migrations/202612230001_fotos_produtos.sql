-- HortiBom: fotos dos produtos
begin;
alter table public.products add column if not exists image_url text;
insert into storage.buckets (id,name,public,file_size_limit,allowed_mime_types)
values ('hortibom-frutas','hortibom-frutas',true,5242880,array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public=true,file_size_limit=5242880,allowed_mime_types=array['image/jpeg','image/png','image/webp'];
drop policy if exists "Fotos HortiBom visiveis publicamente" on storage.objects;
create policy "Fotos HortiBom visiveis publicamente" on storage.objects for select using (bucket_id='hortibom-frutas');
drop policy if exists "Admin HortiBom envia fotos" on storage.objects;
create policy "Admin HortiBom envia fotos" on storage.objects for insert to authenticated
with check (bucket_id='hortibom-frutas' and exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='admin'));
drop policy if exists "Admin HortiBom atualiza fotos" on storage.objects;
create policy "Admin HortiBom atualiza fotos" on storage.objects for update to authenticated
using (bucket_id='hortibom-frutas' and exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='admin'))
with check (bucket_id='hortibom-frutas' and exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='admin'));
drop policy if exists "Admin HortiBom remove fotos" on storage.objects;
create policy "Admin HortiBom remove fotos" on storage.objects for delete to authenticated
using (bucket_id='hortibom-frutas' and exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='admin'));
commit;
