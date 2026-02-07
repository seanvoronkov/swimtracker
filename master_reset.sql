    -- MASTER RESET SCRIPT
    -- This script will reset your application tables to a clean, working state.
    -- It preserves your User Accounts (Auth) but resets application data to ensure schema consistency.

    -- ==========================================
    -- 1. CLEANUP (Drop existing tables)
    -- ==========================================
    -- Use CASCADE to remove dependent foreign keys and policies automatically
    drop table if exists fitness_drills cascade;
    drop table if exists fitness_sessions cascade;
    drop table if exists club_members cascade;
    drop table if exists clubs cascade;
    drop table if exists race_logs cascade;
    -- We do NOT drop profiles to prevent losing user profile data, but we will ensure it exists.

    -- ==========================================
    -- 2. PROFILES (Ensure structure)
    -- ==========================================
    create table if not exists profiles (
      id uuid references auth.users not null primary key,
      updated_at timestamp with time zone,
      username text unique,
      full_name text,
  avatar_url text,
  website text,
  birthdate date,
  constraint username_length check (char_length(username) >= 3)
);

    -- Enable RLS
    alter table profiles enable row level security;

    -- Policies
    drop policy if exists "Public profiles are viewable by everyone." on profiles;
    create policy "Public profiles are viewable by everyone." on profiles for select using ( true );

    drop policy if exists "Users can insert their own profile." on profiles;
    create policy "Users can insert their own profile." on profiles for insert with check ( auth.uid() = id );

    drop policy if exists "Users can update own profile." on profiles;
    create policy "Users can update own profile." on profiles for update using ( auth.uid() = id );

    -- Backfill profiles for existing users (Safe insert)
    insert into public.profiles (id)
    select id from auth.users
    where id not in (select id from public.profiles);

    -- ==========================================
    -- 3. CLUBS
    -- ==========================================
    create table clubs (
      id uuid default gen_random_uuid() primary key,
      name text not null,
      description text,
      logo_url text,
      pool_type text, -- 'LCM', 'SCM', 'Both'
      location text,
      coach_name text,
      invite_code text unique,
      created_by uuid references auth.users not null,
      created_at timestamp with time zone default timezone('utc'::text, now()) not null
    );

    -- Enable RLS
    alter table clubs enable row level security;

    -- Policies
    create policy "Clubs are viewable by everyone." 
      on clubs for select 
      using ( true );

    create policy "Users can create clubs." 
      on clubs for insert 
      with check ( auth.uid() = created_by );

    create policy "Club admins can update their club." 
      on clubs for update 
      using ( auth.uid() = created_by );

    -- ==========================================
    -- 4. CLUB MEMBERS
    -- ==========================================
    create table club_members (
      id uuid default gen_random_uuid() primary key,
      club_id uuid references clubs on delete cascade not null,
      user_id uuid references public.profiles(id) not null,
      role text default 'member', -- 'admin', 'member'
      joined_at timestamp with time zone default timezone('utc'::text, now()) not null,
      unique(club_id, user_id)
    );

    -- Enable RLS
    alter table club_members enable row level security;

    -- Policies
    create policy "Club members are viewable by everyone." 
      on club_members for select 
      using ( true );

    create policy "Users can join clubs." 
      on club_members for insert 
      with check ( auth.uid() = user_id );

    create policy "Club admins can update members." 
      on club_members for update 
      using ( 
        exists (
          select 1 from clubs 
          where id = club_members.club_id 
          and created_by = auth.uid()
        )
      );

    -- ==========================================
    -- 5. RACE LOGS (Personal Bests)
    -- ==========================================
    create table race_logs (
      id uuid default gen_random_uuid() primary key,
      user_id uuid references public.profiles(id) not null,
      event_date date not null,
      meet_name text,
      distance text not null, -- '50m', '100m'
      stroke text not null,   -- 'Freestyle', 'Butterfly'
      course text not null default 'LCM',   -- 'LCM', 'SCM'
      time_ms integer not null,
      time_display text not null,
      notes text,
      created_at timestamp with time zone default timezone('utc'::text, now()) not null
    );

    -- Enable RLS
    alter table race_logs enable row level security;

    -- Policies
    create policy "Users can insert their own race logs."
      on race_logs for insert
      with check ( auth.uid() = user_id );

    create policy "Users can update their own race logs."
      on race_logs for update
      using ( auth.uid() = user_id );

    create policy "Users can delete their own race logs."
      on race_logs for delete
      using ( auth.uid() = user_id );

    -- Select Policy: Users see their own logs OR logs of people in their club
    -- NOTE: This policy depends on club_members existing, which is why we create race_logs AFTER club_members
    create policy "Users can view race logs"
      on race_logs for select
      using (
        -- 1. My own logs
        auth.uid() = user_id
        OR 
        -- 2. Logs of my club members
        exists (
          select 1 from club_members cm1
          join club_members cm2 on cm1.club_id = cm2.club_id
          where cm1.user_id = auth.uid()      -- I am in the club
          and cm2.user_id = race_logs.user_id -- The log owner is in the same club
        )
      );

    -- ==========================================
    -- 6. FITNESS (Drills & Sessions)
    -- ==========================================
    create table fitness_sessions (
      id uuid default gen_random_uuid() primary key,
      user_id uuid references public.profiles(id) not null,
      event_date date not null,
      activity_type text not null,
      duration_minutes integer,
      notes text,
      created_at timestamp with time zone default timezone('utc'::text, now()) not null
    );

    alter table fitness_sessions enable row level security;

    create policy "Users can manage their own sessions."
      on fitness_sessions for all
      using ( auth.uid() = user_id );

    create table fitness_drills (
      id uuid default gen_random_uuid() primary key,
      session_id uuid references fitness_sessions on delete cascade not null,
      user_id uuid references public.profiles(id) not null,
      name text not null,
      weight text,
      sets integer,
      reps integer,
      created_at timestamp with time zone default timezone('utc'::text, now()) not null
    );

    alter table fitness_drills enable row level security;

    create policy "Users can manage their own drills."
      on fitness_drills for all
      using ( auth.uid() = user_id );

    -- ==========================================
    -- 7. REALTIME
    -- ==========================================
    -- Drop existing publication to reset
    drop publication if exists supabase_realtime;
    create publication supabase_realtime;

    alter publication supabase_realtime add table race_logs;
    alter publication supabase_realtime add table clubs;
    alter publication supabase_realtime add table club_members;
    alter publication supabase_realtime add table fitness_sessions;
    alter publication supabase_realtime add table fitness_drills;

    -- ==========================================
    -- 8. TRIGGERS
    -- ==========================================
    -- Auto-create profile on signup
    create or replace function public.handle_new_user()
    returns trigger as $$
    begin
      insert into public.profiles (id, username, full_name, avatar_url)
      values (new.id, new.raw_user_meta_data->>'username', new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'avatar_url');
      return new;
    end;
    $$ language plpgsql security definer;

    -- Safely recreate trigger
    drop trigger if exists on_auth_user_created on auth.users;
    create trigger on_auth_user_created
      after insert on auth.users
      for each row execute procedure public.handle_new_user();
-- ==========================================
-- STORAGE BUCKETS
-- ==========================================

-- 1. Create the 'avatars' bucket if it doesn't exist
insert into storage.buckets (id, name, public)
values ('avatars', 'avatars', true)
on conflict (id) do nothing;

-- 2. Enable RLS on storage.objects (it usually is by default, but good to be safe)
-- storage.objects is in the storage schema, usually managed by Supabase extensions. 
-- We typically just add policies.

-- 3. Policies for 'avatars' bucket

-- A. Public view access
drop policy if exists "Avatar images are publicly accessible" on storage.objects;
create policy "Avatar images are publicly accessible"
  on storage.objects for select
  using ( bucket_id = 'avatars' );

-- B. Authenticated users can upload
drop policy if exists "Authenticated users can upload avatars" on storage.objects;
create policy "Authenticated users can upload avatars"
  on storage.objects for insert
  with check ( bucket_id = 'avatars' and auth.role() = 'authenticated' );

-- C. Users can update/delete their own files
-- We will assume files are stored as 'avatars/{user_id}/filename'
drop policy if exists "Users can update their own avatars" on storage.objects;
create policy "Users can update their own avatars"
  on storage.objects for update
  using ( bucket_id = 'avatars' and auth.uid()::text = (storage.foldername(name))[1] );

drop policy if exists "Users can delete their own avatars" on storage.objects;
create policy "Users can delete their own avatars"
  on storage.objects for delete
  using ( bucket_id = 'avatars' and auth.uid()::text = (storage.foldername(name))[1] );
