-- 공개 기록 v2: 신고·자동 숨김·욕설/링크/전화번호 차단
-- Supabase → SQL Editor에 붙여 넣고, Run은 직접 누르세요. 여러 번 실행해도 안전해요.
-- (이전 public-share.sql을 실행하지 않았어도 이 파일 하나로 전부 만들어져요)
-- 기존 reorder_records 표와 정책, contact_messages 표는 건드리지 않아요.

drop table if exists public.public_owner;

-- 1) 공개 기록 표
create table if not exists public.public_reviews (
  source_id  text primary key,
  store_name text not null check (char_length(store_name) between 1 and 60),
  menus      jsonb not null default '[]'::jsonb,
  is_public  boolean not null default true,
  shared_at  timestamptz not null default now()
);
alter table public.public_reviews enable row level security;   -- 만들자마자 RLS 켜기
alter table public.public_reviews add column if not exists pub_id uuid not null default gen_random_uuid();
alter table public.public_reviews add column if not exists hidden boolean not null default false;
create unique index if not exists public_reviews_pub_id on public.public_reviews(pub_id);

revoke all on public.public_reviews from anon, authenticated;
grant select (pub_id, store_name, menus, shared_at, is_public, hidden) on public.public_reviews to anon;

drop policy if exists "public rows readable by anyone" on public.public_reviews;
create policy "public rows readable by anyone"
  on public.public_reviews for select to anon
  using (is_public = true and hidden = false);

-- 2) 공개하면 안 되는 글: 욕설, 링크, 전화번호
create or replace function public.pub_text_bad(t text)
returns boolean language sql immutable as $$
  select coalesce(t, '') ~* '(https?://|www\.|[0-9]{2,3}[ .-]?[0-9]{3,4}[ .-]?[0-9]{4})'
      or regexp_replace(lower(coalesce(t, '')), '[^가-힣ㄱ-ㅎa-z]', '', 'g')
         ~ '(시발|씨발|씨빨|시바|ㅅㅂ|ㅆㅂ|병신|븅신|ㅂㅅ|새끼|ㅅㄲ|좆|존나|졸라|ㅈㄴ|지랄|ㅈㄹ|닥쳐|꺼져|엿먹|fuck|shit|bitch)'
$$;

-- 3) 기록이 저장될 때 공개 표를 맞추는 트리거
create or replace function public.sync_public_review()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_menus jsonb; v_name text; v_id text;
begin
  begin
    if tg_op = 'DELETE' then
      delete from public.public_reviews where source_id = old.id::text;
      return old;
    end if;
    v_id   := new.id::text;
    v_name := left(btrim(coalesce(new.record->>'name', '')), 60);

    -- 기록을 지웠으면 공개 표에서도 지움
    if coalesce(new.record->>'deleted', '') = 'true' or v_name = '' then
      delete from public.public_reviews where source_id = v_id;
      return new;
    end if;

    select coalesce(jsonb_agg(jsonb_build_object(
             'm', left(e.x->>'m', 60),
             't', ((e.x->>'t')::numeric)::int,
             'c', left(coalesce(e.x->>'c', ''), 300)) order by e.n), '[]'::jsonb)
      into v_menus
      from jsonb_array_elements(case when jsonb_typeof(new.record->'menus') = 'array'
                                     then new.record->'menus' else '[]'::jsonb end) with ordinality as e(x, n)
     where e.n <= 30 and coalesce(e.x->>'m', '') <> '' and (e.x->>'t') ~ '^[1-5](\.0+)?$';

    -- 공개를 껐거나, 보여 줄 메뉴가 없거나, 막힌 표현이 있으면 '비공개'로만 바꿈
    -- (행을 남겨 두어 신고로 숨겨진 상태가 껐다 켜기로 풀리지 않게 함)
    if coalesce(new.record->>'public', '') <> 'true'
       or jsonb_array_length(v_menus) = 0
       or public.pub_text_bad(v_name || ' ' || coalesce((select string_agg((x->>'m') || ' ' || (x->>'c'), ' ')
                                                  from jsonb_array_elements(v_menus) x), '')) then
      update public.public_reviews set is_public = false where source_id = v_id;
      return new;
    end if;

    insert into public.public_reviews (source_id, store_name, menus, is_public, shared_at)
    values (v_id, v_name, v_menus, true, now())
    on conflict (source_id) do update
      set store_name = excluded.store_name, menus = excluded.menus, is_public = true, shared_at = now();
  exception when others then
    raise warning 'sync_public_review 건너뜀: %', sqlerrm;
  end;
  return coalesce(new, old);
end; $$;
revoke all on function public.sync_public_review() from public, anon, authenticated;

drop trigger if exists trg_sync_public_review on public.reorder_records;
create trigger trg_sync_public_review
  after insert or update or delete on public.reorder_records
  for each row execute function public.sync_public_review();

-- 4) 신고 표: 누구나 '신고 넣기'만 가능, 읽기·수정·삭제는 불가
create table if not exists public.public_reports (
  id         bigint generated always as identity primary key,
  pub_id     uuid not null,
  reason     text not null default '' check (char_length(reason) <= 100),
  created_at timestamptz not null default now()
);
alter table public.public_reports enable row level security;   -- 만들자마자 RLS 켜기
revoke all on public.public_reports from anon, authenticated;
grant insert (pub_id, reason) on public.public_reports to anon;

drop policy if exists "anyone can report a visible public row" on public.public_reports;
create policy "anyone can report a visible public row"
  on public.public_reports for insert to anon
  with check (exists (select 1 from public.public_reviews p
                      where p.pub_id = public_reports.pub_id and p.is_public and not p.hidden));

-- 5) 신고가 3건 쌓이면 자동으로 숨김 (다시 보이게 하려면 Table Editor에서 hidden을 false로)
create or replace function public.hide_reported_review()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from public.public_reports where pub_id = new.pub_id) >= 3 then
    update public.public_reviews set hidden = true where pub_id = new.pub_id;
  end if;
  return new;
end; $$;
revoke all on function public.hide_reported_review() from public, anon, authenticated;

drop trigger if exists trg_hide_reported on public.public_reports;
create trigger trg_hide_reported after insert on public.public_reports
  for each row execute function public.hide_reported_review();
