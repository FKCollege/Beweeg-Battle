-- Veilig opnieuw uit te voeren. Bestaande accounts, spellen en punten blijven bewaard.
begin;
create or replace function public.dashboard() returns jsonb language plpgsql security definer set search_path=public as $$
declare p profiles; c classes; result jsonb;
begin
 if auth.uid() is null then raise exception 'Log eerst in.'; end if;
 select * into p from profiles where id=auth.uid();
 if p.id is null then return null; end if;
 select * into c from classes where id=p.class_id;
 select jsonb_build_object('profile',to_jsonb(p),'class',to_jsonb(c),'school',(select to_jsonb(s) from schools s where id=c.school_id),'ranking',coalesce((select jsonb_agg(x order by (x->>'points')::int desc,x->>'team') from (select to_jsonb(k)||jsonb_build_object('points',coalesce((select sum(awarded) from rounds where class_id=k.id),0)) x from classes k where k.school_id=c.school_id and k.category=c.category) t),'[]'::jsonb),'round',(select to_jsonb(r)||jsonb_build_object('server_now',now()) from rounds r where class_id=c.id and completed_at is null)) into result;
 return result || jsonb_build_object('activity',coalesce((
  select jsonb_agg(to_jsonb(a) order by a.completed_at desc,a.id desc) from (
   select r.id,r.game_id,r.awarded,r.completed_at,k.grade,k.letter,k.team,k.category
   from rounds r join classes k on k.id=r.class_id
   where k.school_id=c.school_id and k.category=c.category
     and r.completed_at is not null and r.awarded>0
   order by r.completed_at desc,r.id desc limit 50
  ) a
 ),'[]'::jsonb));
end $$;

revoke all on function public.dashboard() from public,anon;
grant execute on function public.dashboard() to authenticated;
commit;
