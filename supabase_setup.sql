-- =====================================================================
-- 자매톡 Supabase 초기 설정 (한 번만 실행)
--   Supabase 대시보드 → SQL Editor → New query → 아래 전체 붙여넣기 → Run
--
-- 확인된 실제 스키마 (2026-12-10, REST 오류코드 42703 프로브로 확인)
--   public.profiles     (id uuid PK, display_name text, created_at timestamptz)
--   public.rooms        (id uuid PK, name text, created_at timestamptz)
--   public.room_members (room_id uuid, user_id uuid, role text, joined_at timestamptz)
--   public.messages     (id, room_id uuid, sender_id uuid, content text, created_at timestamptz)
--
-- 지금 상태: publishable(anon) 키로 조회하면
--   "permission denied for table messages" (42501)
--   → 테이블 권한(GRANT)과 RLS 정책이 없어서 로그인해도 읽기/쓰기가 막힙니다.
-- 이 스크립트는 그 권한과 정책만 채워 넣습니다. 기존 데이터는 건드리지 않습니다.
-- =====================================================================

-- 1) 테이블 권한 ------------------------------------------------------
grant usage on schema public to anon, authenticated;

grant select, insert, update, delete on public.profiles      to authenticated;
grant select, insert, update, delete on public.rooms         to authenticated;
grant select, insert, update, delete on public.room_members  to authenticated;
grant select, insert, update, delete on public.messages      to authenticated;

-- (선택) 로그인 전 화면에서도 방 이름만 보여주고 싶으면 아래 주석을 풀어 쓰세요.
-- grant select on public.rooms to anon;

-- 2) RLS 켜기 ---------------------------------------------------------
alter table public.profiles      enable row level security;
alter table public.rooms         enable row level security;
alter table public.room_members  enable row level security;
alter table public.messages      enable row level security;

-- 3) 멤버 확인 도우미 (정책 안에서 자기 자신을 참조하는 재귀 방지용) -----
create or replace function public.jt_is_member(p_room uuid, p_user uuid)
returns boolean
language sql
security definer
stable
set search_path = public
as $$
  select exists (
    select 1 from public.room_members m
    where m.room_id = p_room and m.user_id = p_user
  );
$$;

grant execute on function public.jt_is_member(uuid, uuid) to authenticated;

-- 4) 정책 -------------------------------------------------------------
-- profiles: 로그인한 사람은 모두 읽고, 자기 것만 만들고 고칠 수 있음
drop policy if exists jt_profiles_select on public.profiles;
create policy jt_profiles_select on public.profiles
  for select to authenticated using (true);

drop policy if exists jt_profiles_insert on public.profiles;
create policy jt_profiles_insert on public.profiles
  for insert to authenticated with check (id = auth.uid());

drop policy if exists jt_profiles_update on public.profiles;
create policy jt_profiles_update on public.profiles
  for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- rooms: 내가 들어 있는 방만 보임
drop policy if exists jt_rooms_select on public.rooms;
create policy jt_rooms_select on public.rooms
  for select to authenticated
  using (public.jt_is_member(id, auth.uid()));

-- room_members: 같은 방 사람들 목록은 보이고, 내 행은 내가 넣고 뺄 수 있음
drop policy if exists jt_room_members_select on public.room_members;
create policy jt_room_members_select on public.room_members
  for select to authenticated
  using (public.jt_is_member(room_id, auth.uid()));

drop policy if exists jt_room_members_insert on public.room_members;
create policy jt_room_members_insert on public.room_members
  for insert to authenticated with check (user_id = auth.uid());

drop policy if exists jt_room_members_delete on public.room_members;
create policy jt_room_members_delete on public.room_members
  for delete to authenticated using (user_id = auth.uid());

-- messages: 같은 방 사람만 읽고, 내 이름으로만 쓸 수 있음
drop policy if exists jt_messages_select on public.messages;
create policy jt_messages_select on public.messages
  for select to authenticated
  using (public.jt_is_member(room_id, auth.uid()));

drop policy if exists jt_messages_insert on public.messages;
create policy jt_messages_insert on public.messages
  for insert to authenticated
  with check (sender_id = auth.uid() and public.jt_is_member(room_id, auth.uid()));

-- 5) 가입하면 프로필 자동 생성 (이미 있으면 건너뜀) ---------------------
create or replace function public.jt_handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, display_name)
  values (new.id, coalesce(nullif(new.raw_user_meta_data->>'display_name', ''), split_part(new.email, '@', 1)))
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists jt_on_auth_user_created on auth.users;
create trigger jt_on_auth_user_created
  after insert on auth.users
  for each row execute function public.jt_handle_new_user();

-- 6) 실시간(realtime) 등록 확인 ---------------------------------------
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'messages'
  ) then
    alter publication supabase_realtime add table public.messages;
  end if;
end $$;

-- 확인용: 아래를 실행하면 방과 멤버가 보입니다.
-- select r.name, count(m.user_id) as members from public.rooms r
--   left join public.room_members m on m.room_id = r.id group by r.name;
