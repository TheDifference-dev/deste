-- deste v2: hesap sistemi (Supabase Auth) ve gizlilik — 30.11.2026
-- schema.sql'den sonra çalışır; tekrar çalıştırılabilir.
-- Özet:
--   * İlan belgesi (docs, ilanlar/<auth uid>) herkese açık okunur, yalnız giriş yapan sahibi yazar.
--   * İletişim notu, teklifler ve mesajlar ayrı tablolarda; yalnız ilgili iki taraf görür.
--   * İletişim notu yalnız kabul edilmiş teklifin karşı tarafına açılır.
--   * Her yazma işlemi dakikada en çok 40 kez (hiz tablosu, tetikleyici).
--   * Eski "gizli anahtar" ilanları anahtar_tasi() ile hesaba taşınır; eski yazma RPC'leri kapatılır.

-- ---------- hız sınırı ----------
create table if not exists public.hiz (uid text not null, t timestamptz not null default now());
create index if not exists hiz_uid_t on public.hiz(uid, t);
alter table public.hiz enable row level security; -- politika yok: API'den erişilemez

create or replace function public.hiz_kontrol() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v text := auth.uid()::text; n int;
begin
  if v is null then return coalesce(new, old); end if; -- SQL Editor / sunucu işlemleri sınırsız
  delete from public.hiz where uid = v and t < now() - interval '10 minutes';
  select count(*) into n from public.hiz where uid = v and t > now() - interval '1 minute';
  if n >= 40 then raise exception 'cok hizli' using errcode = 'P0429'; end if;
  insert into public.hiz(uid) values (v);
  return coalesce(new, old);
end $$;
revoke all on function public.hiz_kontrol() from public, anon, authenticated;

-- ---------- ilan belgeleri ----------
-- ilk kurulumdan kalan (schema.sql'de olmayan) eski kurallar kaldırılır; yoksa yenileriyle "veya" ile birleşir
drop policy if exists "kendi belgesini ekler" on public.docs;
drop policy if exists "kendi belgesini gunceller" on public.docs;
drop policy if exists "kendi belgesini siler" on public.docs;
drop policy if exists "sahibi siler" on public.docs;
create policy "sahibi siler" on public.docs for delete to authenticated using (owner = auth.uid() and path = 'ilanlar/' || auth.uid()::text);
drop policy if exists "herkes okur" on public.docs;
create policy "herkes okur" on public.docs for select to anon, authenticated using (col = 'ilanlar');
drop policy if exists "sahibi ekler" on public.docs;
create policy "sahibi ekler" on public.docs for insert to authenticated
  with check (col = 'ilanlar' and path = 'ilanlar/' || auth.uid()::text and owner = auth.uid() and not (data ? 'iletisim'));
drop policy if exists "sahibi gunceller" on public.docs;
create policy "sahibi gunceller" on public.docs for update to authenticated
  using (owner = auth.uid() and path = 'ilanlar/' || auth.uid()::text)
  with check (col = 'ilanlar' and owner = auth.uid() and path = 'ilanlar/' || auth.uid()::text and not (data ? 'iletisim'));
grant select on public.docs to anon, authenticated;
grant insert, update on public.docs to authenticated;
drop trigger if exists docs_hiz on public.docs;
create trigger docs_hiz before insert or update on public.docs for each row execute function public.hiz_kontrol();

-- ---------- fotoğraflar ----------
alter table public.foto drop constraint if exists foto_path;
alter table public.foto add constraint foto_path check (path ~ '^([a-f0-9]{40}|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/[A-Za-z0-9_.~:@+-]{1,120}$');
drop policy if exists "foto sahibi ekler" on public.foto;
create policy "foto sahibi ekler" on public.foto for insert to authenticated with check (split_part(path, '/', 1) = auth.uid()::text);
drop policy if exists "foto sahibi gunceller" on public.foto;
create policy "foto sahibi gunceller" on public.foto for update to authenticated
  using (split_part(path, '/', 1) = auth.uid()::text) with check (split_part(path, '/', 1) = auth.uid()::text);
drop policy if exists "foto sahibi siler" on public.foto;
create policy "foto sahibi siler" on public.foto for delete to authenticated using (split_part(path, '/', 1) = auth.uid()::text);
grant select on public.foto to anon, authenticated;
grant insert, update, delete on public.foto to authenticated;
drop trigger if exists foto_hiz on public.foto;
create trigger foto_hiz before insert or update or delete on public.foto for each row execute function public.hiz_kontrol();

-- ---------- teklifler ----------
create table if not exists public.teklif (
  id uuid primary key default gen_random_uuid(),
  alici text not null default auth.uid()::text,
  satici text not null,
  kart_id text not null,
  kart_baslik text not null default '',
  tip text not null check (tip in ('para', 'takas', 'karma')),
  tutar integer not null default 0 check (tutar >= 0 and tutar < 100000000),
  takas_kart_id text not null default '',
  takas_metin text not null default '',
  durum text not null default 'bekliyor' check (durum in ('bekliyor', 'kabul', 'red', 'iptal')),
  tarih timestamptz not null default now(),
  guncel timestamptz not null default now(),
  constraint teklif_taraf check (alici <> satici),
  constraint teklif_uzunluk check (length(satici) <= 120 and length(kart_id) <= 120 and length(kart_baslik) <= 120
    and length(takas_kart_id) <= 120 and length(takas_metin) <= 140)
);
create index if not exists teklif_alici on public.teklif(alici);
create index if not exists teklif_satici on public.teklif(satici);
create unique index if not exists teklif_tek_bekleyen on public.teklif(alici, satici, kart_id) where durum = 'bekliyor';
alter table public.teklif enable row level security;
drop policy if exists "taraflar gorur" on public.teklif;
create policy "taraflar gorur" on public.teklif for select to authenticated
  using (alici = auth.uid()::text or satici = auth.uid()::text);
drop policy if exists "alici gonderir" on public.teklif;
create policy "alici gonderir" on public.teklif for insert to authenticated
  with check (alici = auth.uid()::text and durum = 'bekliyor'
    and exists (select 1 from public.docs d where d.path = 'ilanlar/' || satici
      and d.data->'kartlar' @> jsonb_build_array(jsonb_build_object('id', kart_id))));
grant select, insert on public.teklif to authenticated;

create or replace function public.teklif_sinir() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select count(*) from public.teklif where alici = new.alici and durum = 'bekliyor') >= 60 then
    raise exception 'acik teklif siniri' using errcode = 'P0060';
  end if;
  return new;
end $$;
revoke all on function public.teklif_sinir() from public, anon, authenticated;
drop trigger if exists teklif_sinir on public.teklif;
create trigger teklif_sinir before insert on public.teklif for each row execute function public.teklif_sinir();
drop trigger if exists teklif_hiz on public.teklif;
create trigger teklif_hiz before insert or update on public.teklif for each row execute function public.hiz_kontrol();

-- durum değişikliği yalnız bu fonksiyonla: satıcı kabul/red, alıcı geri çeker; kabulde ilan "anlaşma var" olur
create or replace function public.teklif_durum(p_id uuid, p_durum text) returns void
language plpgsql security definer set search_path = '' as $$
declare t public.teklif; v text := auth.uid()::text;
begin
  if v is null then raise exception 'giris gerekli' using errcode = '42501'; end if;
  select * into t from public.teklif where id = p_id for update;
  if not found or (t.alici <> v and t.satici <> v) then raise exception 'teklif yok' using errcode = 'P0002'; end if;
  if t.durum <> 'bekliyor' then raise exception 'teklif yanitlanmis' using errcode = '22023'; end if;
  if not ((p_durum in ('kabul', 'red') and t.satici = v) or (p_durum = 'iptal' and t.alici = v)) then
    raise exception 'yetki yok' using errcode = '42501';
  end if;
  update public.teklif set durum = p_durum, guncel = now() where id = p_id;
  if p_durum = 'kabul' then
    update public.docs d set data = jsonb_set(d.data, '{kartlar}', (
      select coalesce(jsonb_agg(case when e.k->>'id' = t.kart_id then e.k || '{"rezerve": true}'::jsonb else e.k end order by e.i), '[]'::jsonb)
      from jsonb_array_elements(d.data->'kartlar') with ordinality as e(k, i)))
    where d.path = 'ilanlar/' || t.satici and jsonb_typeof(d.data->'kartlar') = 'array';
  end if;
end $$;
revoke all on function public.teklif_durum(uuid, text) from public, anon;
grant execute on function public.teklif_durum(uuid, text) to authenticated;

-- ---------- mesajlar ----------
create table if not exists public.mesaj (
  id bigint generated always as identity primary key,
  teklif_id uuid not null references public.teklif(id) on delete cascade,
  gonderen text not null default auth.uid()::text,
  metin text not null check (length(metin) between 1 and 300),
  tarih timestamptz not null default now()
);
create index if not exists mesaj_teklif on public.mesaj(teklif_id);
alter table public.mesaj enable row level security;
drop policy if exists "taraflar okur" on public.mesaj;
create policy "taraflar okur" on public.mesaj for select to authenticated
  using (exists (select 1 from public.teklif t where t.id = teklif_id and (t.alici = auth.uid()::text or t.satici = auth.uid()::text)));
drop policy if exists "taraflar yazar" on public.mesaj;
create policy "taraflar yazar" on public.mesaj for insert to authenticated
  with check (gonderen = auth.uid()::text and exists (select 1 from public.teklif t where t.id = teklif_id
    and (t.alici = auth.uid()::text or t.satici = auth.uid()::text) and t.durum in ('bekliyor', 'kabul')));
grant select, insert on public.mesaj to authenticated;
drop trigger if exists mesaj_hiz on public.mesaj;
create trigger mesaj_hiz before insert on public.mesaj for each row execute function public.hiz_kontrol();

-- ---------- iletişim notu ----------
create table if not exists public.iletisim (
  uid text primary key default auth.uid()::text,
  metin text not null default '' check (length(metin) <= 120),
  guncel timestamptz not null default now()
);
alter table public.iletisim enable row level security;
drop policy if exists "sahibi ve anlasan gorur" on public.iletisim;
create policy "sahibi ve anlasan gorur" on public.iletisim for select to authenticated
  using (uid = auth.uid()::text or exists (select 1 from public.teklif t where t.durum = 'kabul'
    and ((t.alici = auth.uid()::text and t.satici = iletisim.uid) or (t.satici = auth.uid()::text and t.alici = iletisim.uid))));
drop policy if exists "sahibi ekler" on public.iletisim;
create policy "sahibi ekler" on public.iletisim for insert to authenticated with check (uid = auth.uid()::text);
drop policy if exists "sahibi gunceller" on public.iletisim;
create policy "sahibi gunceller" on public.iletisim for update to authenticated
  using (uid = auth.uid()::text) with check (uid = auth.uid()::text);
grant select, insert, update on public.iletisim to authenticated;
drop trigger if exists iletisim_hiz on public.iletisim;
create trigger iletisim_hiz before insert or update on public.iletisim for each row execute function public.hiz_kontrol();

-- ---------- eski anahtarlı ilanları hesaba taşıma ----------
-- Tarayıcıda kalan 48 haneli anahtarla eski ilanlar/<sha256 ilk 40> belgesi yeni hesaba eklenir, fotoğraflar taşınır, eski belge silinir.
create or replace function public.anahtar_tasi(p_gizli text) returns integer
language plpgsql security definer set search_path = '' as $$
declare v text := auth.uid()::text; e text; d jsonb; h jsonb; yeni jsonb; n int;
begin
  if v is null then raise exception 'giris gerekli' using errcode = '42501'; end if;
  if p_gizli is null or p_gizli !~ '^[a-f0-9]{48}$' then raise exception 'gecersiz anahtar' using errcode = '22023'; end if;
  e := public.kimlik_kodu(p_gizli);
  select data into d from public.docs where path = 'ilanlar/' || e;
  if d is null then return 0; end if;
  select data into h from public.docs where path = 'ilanlar/' || v;
  h := coalesce(h, '{}'::jsonb) - 'iletisim' - 'yanitlar';
  if h->'takmaAd' is null and jsonb_typeof(d->'takmaAd') = 'string' then h := h || jsonb_build_object('takmaAd', d->'takmaAd'); end if;
  if h->'sehir' is null and jsonb_typeof(d->'sehir') = 'string' then h := h || jsonb_build_object('sehir', d->'sehir'); end if;
  select coalesce(jsonb_agg(k order by i), '[]'::jsonb) into yeni
    from jsonb_array_elements(case when jsonb_typeof(d->'kartlar') = 'array' then d->'kartlar' else '[]'::jsonb end) with ordinality as x(k, i)
    where not coalesce(h->'kartlar', '[]'::jsonb) @> jsonb_build_array(jsonb_build_object('id', k->'id'));
  n := jsonb_array_length(yeni);
  h := h || jsonb_build_object('kartlar', coalesce(h->'kartlar', '[]'::jsonb) || yeni, 'guncel', (extract(epoch from now()) * 1000)::bigint);
  insert into public.docs(path, col, owner, data) values ('ilanlar/' || v, 'ilanlar', auth.uid(), h)
    on conflict (path) do update set data = excluded.data, owner = excluded.owner;
  if coalesce(d->>'iletisim', '') <> '' then
    insert into public.iletisim(uid, metin) values (v, left(d->>'iletisim', 120)) on conflict (uid) do nothing;
  end if;
  update public.foto f set path = v || '/' || split_part(f.path, '/', 2)
    where split_part(f.path, '/', 1) = e and not exists (select 1 from public.foto g where g.path = v || '/' || split_part(f.path, '/', 2));
  delete from public.foto where split_part(path, '/', 1) = e;
  delete from public.docs where path in ('ilanlar/' || e, 'teklifler/' || e);
  return n;
end $$;
revoke all on function public.anahtar_tasi(text) from public, anon;
grant execute on function public.anahtar_tasi(text) to authenticated;

-- eski anahtarlı yazma yolu kapanır (fonksiyonlar dursun, çağrılamasın)
revoke execute on function public.belge_yaz(text, jsonb, text) from public, anon, authenticated;
revoke execute on function public.foto_yaz(text, text, text) from public, anon, authenticated;
revoke execute on function public.foto_sil(text, text) from public, anon, authenticated;
revoke execute on function public.kimlik_kodu(text) from public, anon, authenticated;

-- canlı güncellemeler (RLS'e uyar: herkes yalnız görebildiği satırların değişikliğini alır)
-- yetkileri daralt (Supabase yeni tablolara anon/authenticated için her yetkiyi varsayılan verir; RLS satırı korur, bu da tabloyu)
revoke all on public.teklif, public.mesaj, public.iletisim, public.hiz from anon;
revoke all on public.hiz from authenticated;
revoke update, delete, truncate, references, trigger on public.teklif, public.mesaj from authenticated;
revoke delete, truncate, references, trigger on public.iletisim from authenticated;
revoke insert, update, delete, truncate, references, trigger on public.docs, public.foto from anon;
revoke truncate, references, trigger on public.docs, public.foto from authenticated;

do $$ begin alter publication supabase_realtime add table public.teklif; exception when duplicate_object then null; end $$;
do $$ begin alter publication supabase_realtime add table public.mesaj; exception when duplicate_object then null; end $$;
