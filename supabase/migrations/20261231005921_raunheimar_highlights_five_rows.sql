CREATE OR REPLACE FUNCTION public.get_raunheimar_highlights()
 RETURNS TABLE(id uuid, title text, category text, thumb_url text, is_spoiler boolean, likes_count integer, replies_count integer, created_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select
    t.id,
    t.title,
    t.category,
    t.thumb_url,
    t.is_spoiler,
    coalesce(v.likes, 0)::integer as likes_count,
    coalesce(r.replies, 0)::integer as replies_count,
    t.created_at
  from public.forum_threads t
  left join lateral (
    select sum(fv.value)::integer as likes
    from public.forum_votes fv
    where fv.thread_id = t.id
  ) v on true
  left join lateral (
    select count(*)::integer as replies
    from public.forum_replies fr
    where fr.thread_id = t.id
  ) r on true
  where t.category <> 'Í Beinni'
  order by
    (greatest(coalesce(v.likes, 0), 0) + coalesce(r.replies, 0)) desc,
    (t.thumb_url is not null) desc,
    t.created_at desc,
    t.id desc
  limit 5;
$function$;
