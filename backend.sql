-- Eenmalig uitvoeren in de Supabase SQL Editor op een nieuw project.
begin;
create table public.schools(id uuid primary key default gen_random_uuid(), name text not null check(length(name) between 2 and 120), city text not null check(length(city) between 2 and 120));
create unique index school_name_city on public.schools(lower(trim(name)), lower(trim(city)));
create table public.classes(id uuid primary key default gen_random_uuid(), school_id uuid not null references public.schools(id), category text not null check(category in ('1-2','3-5','6-8')), grade int not null check(grade between 1 and 8), letter text not null default '' check(length(letter)<=10), team text not null check(length(team) between 2 and 60), check(category=case when grade<=2 then '1-2' when grade<=5 then '3-5' else '6-8' end));
create unique index class_identity on public.classes(school_id,grade,lower(trim(letter)));
create table public.profiles(id uuid primary key references auth.users(id) on delete cascade, name text not null check(length(name) between 1 and 100), class_id uuid not null references public.classes(id));
create table public.games(id int primary key, category text not null, seconds int not null check(seconds>0), points int not null check(points in (3,5,8)));
create table public.rounds(id uuid primary key default gen_random_uuid(), class_id uuid not null references public.classes(id), user_id uuid not null references auth.users(id) on delete cascade, game_id int not null references public.games(id), remaining double precision not null, running_since timestamptz, completed_at timestamptz, awarded int not null default 0 check(awarded in (0,3,5,8)));
create unique index one_active_round on public.rounds(class_id) where completed_at is null;
alter table public.schools enable row level security;
alter table public.classes enable row level security;
alter table public.profiles enable row level security;
alter table public.games enable row level security;
alter table public.rounds enable row level security;
-- Geen directe tabeltoegang; uitsluitend onderstaande begrensde functies.
revoke all on public.schools,public.classes,public.profiles,public.games,public.rounds from anon,authenticated;

create function public.search_schools(query text) returns setof public.schools language plpgsql security definer set search_path=public as $$
begin
 if auth.uid() is null then raise exception 'Log eerst in.'; end if;
 return query select s.* from schools s where s.name ilike '%'||left(query,100)||'%' or s.city ilike '%'||left(query,100)||'%' order by s.name,s.city limit 50;
end $$;

create function public.setup_account(school uuid, school_name text, city_name text, category_value text, grade_value int, letter_value text, team_name text) returns void language plpgsql security definer set search_path=public as $$
declare sid uuid; cid uuid; uname text;
begin
 if auth.uid() is null then raise exception 'Log eerst in.'; end if;
 perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
 if exists(select 1 from profiles where id=auth.uid()) then raise exception 'Je klas is al ingesteld.'; end if;
 if school is null then
  insert into schools(name,city) values(trim(school_name),trim(city_name)) on conflict do nothing;
  select id into sid from schools where lower(trim(name))=lower(trim(school_name)) and lower(trim(city))=lower(trim(city_name));
 else select id into sid from schools where id=school;
 end if;
 if sid is null then raise exception 'Kies een geldige school.'; end if;
 insert into classes(school_id,category,grade,letter,team) values(sid,category_value,grade_value,upper(trim(letter_value)),trim(team_name)) on conflict do nothing;
 select id into cid from classes where school_id=sid and grade=grade_value and lower(trim(letter))=lower(trim(letter_value));
 if not exists(select 1 from classes where id=cid and category=category_value) then raise exception 'De groep past niet bij de categorie.'; end if;
 select left(coalesce(raw_user_meta_data->>'name','Leerkracht'),100) into uname from auth.users where id=auth.uid();
 insert into profiles(id,name,class_id) values(auth.uid(),uname,cid);
end $$;

create function public.dashboard() returns jsonb language plpgsql security definer set search_path=public as $$
declare p profiles; c classes; result jsonb;
begin
 if auth.uid() is null then raise exception 'Log eerst in.'; end if;
 select * into p from profiles where id=auth.uid();
 if p.id is null then return null; end if;
 select * into c from classes where id=p.class_id;
 select jsonb_build_object('profile',to_jsonb(p),'class',to_jsonb(c),'school',(select to_jsonb(s) from schools s where id=c.school_id),'ranking',coalesce((select jsonb_agg(x order by (x->>'points')::int desc,x->>'team') from (select to_jsonb(k)||jsonb_build_object('points',coalesce((select sum(awarded) from rounds where class_id=k.id),0)) x from classes k where k.school_id=c.school_id and k.category=c.category) t),'[]'::jsonb),'round',(select to_jsonb(r)||jsonb_build_object('server_now',now()) from rounds r where class_id=c.id and completed_at is null)) into result;
 return result;
end $$;

create function public.start_round(game integer) returns jsonb language plpgsql security definer set search_path=public as $$
declare cid uuid; g games; r rounds;
begin
 select class_id into cid from profiles where id=auth.uid();
 if cid is null then raise exception 'Stel eerst je klas in.'; end if;
 perform 1 from classes where id=cid for update;
 select * into g from games where id=game and category=(select category from classes where id=cid);
 if g.id is null then raise exception 'Dit spel hoort niet bij jouw categorie.'; end if;
 select * into r from rounds where class_id=cid and completed_at is null;
 if r.id is not null then
  if r.game_id<>game then raise exception 'Rond het actieve spel eerst af of annuleer het.'; end if;
 else
  insert into rounds(class_id,user_id,game_id,remaining,running_since) values(cid,auth.uid(),game,g.seconds,now()) returning * into r;
 end if;
 return to_jsonb(r)||jsonb_build_object('server_now',now());
end $$;

create function public.control_round(round_id uuid, action text) returns jsonb language plpgsql security definer set search_path=public as $$
declare r rounds; elapsed double precision;
begin
 select * into r from rounds where id=round_id and class_id=(select class_id from profiles where id=auth.uid()) for update;
 if r.id is null or r.completed_at is not null then raise exception 'Deze ronde is niet meer actief.'; end if;
 if action='cancel' then delete from rounds where id=r.id; return null; end if;
 elapsed:=case when r.running_since is null then 0 else extract(epoch from now()-r.running_since) end;
 if action='pause' then r.remaining:=greatest(0,r.remaining-elapsed); r.running_since:=null;
 elsif action='resume' then if r.running_since is null then r.running_since:=now(); end if;
 elsif action='reset' then select seconds into r.remaining from games where id=r.game_id; r.running_since:=null;
 else raise exception 'Onbekende actie.';
 end if;
 update rounds set remaining=r.remaining,running_since=r.running_since where id=r.id;
 return to_jsonb(r)||jsonb_build_object('server_now',now());
end $$;

create function public.finish_round(round_id uuid) returns integer language plpgsql security definer set search_path=public as $$
declare r rounds; elapsed double precision; pts int;
begin
 select * into r from rounds where id=round_id and class_id=(select class_id from profiles where id=auth.uid()) for update;
 if r.id is null then raise exception 'Geen toegang tot deze ronde.'; end if;
 if r.completed_at is not null then return r.awarded; end if;
 elapsed:=case when r.running_since is null then 0 else extract(epoch from now()-r.running_since) end;
 if r.remaining-elapsed>0 then raise exception 'De timer is nog niet afgelopen.'; end if;
 select points into pts from games where id=r.game_id;
 update rounds set completed_at=now(),awarded=pts,remaining=0,running_since=null where id=r.id;
 return pts;
end $$;
revoke all on function public.search_schools(text),public.setup_account(uuid,text,text,text,int,text,text),public.dashboard(),public.start_round(int),public.control_round(uuid,text),public.finish_round(uuid) from public,anon;
grant execute on function public.search_schools(text),public.setup_account(uuid,text,text,text,int,text,text),public.dashboard(),public.start_round(int),public.control_round(uuid,text),public.finish_round(uuid) to authenticated;
insert into public.games(id,category,seconds,points) values (1,'1-2',300,3);
insert into public.games(id,category,seconds,points) values (2,'1-2',300,3);
insert into public.games(id,category,seconds,points) values (3,'1-2',900,5);
insert into public.games(id,category,seconds,points) values (4,'1-2',900,8);
insert into public.games(id,category,seconds,points) values (5,'1-2',600,3);
insert into public.games(id,category,seconds,points) values (6,'1-2',600,3);
insert into public.games(id,category,seconds,points) values (7,'3-5',600,3);
insert into public.games(id,category,seconds,points) values (8,'3-5',600,5);
insert into public.games(id,category,seconds,points) values (9,'3-5',600,5);
insert into public.games(id,category,seconds,points) values (10,'3-5',600,8);
insert into public.games(id,category,seconds,points) values (11,'3-5',900,5);
insert into public.games(id,category,seconds,points) values (12,'3-5',600,5);
insert into public.games(id,category,seconds,points) values (13,'6-8',900,5);
insert into public.games(id,category,seconds,points) values (14,'6-8',1200,8);
insert into public.games(id,category,seconds,points) values (15,'6-8',720,8);
insert into public.games(id,category,seconds,points) values (16,'6-8',900,8);
insert into public.games(id,category,seconds,points) values (17,'6-8',600,5);
insert into public.games(id,category,seconds,points) values (18,'6-8',1200,8);
commit;
