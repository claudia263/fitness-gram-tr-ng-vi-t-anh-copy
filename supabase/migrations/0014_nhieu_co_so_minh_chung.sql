-- Ảnh minh chứng CLB: thêm cơ sở Bình Tân để HLV bên đó không bị báo sai địa chỉ.
-- Chạy toàn bộ file trong Supabase Dashboard → SQL Editor.
-- Ảnh trong bán kính 1 km quanh một trong hai cơ sở được tính là trong khuôn viên.
-- Toạ độ Bình Tân: 7 Đường số 38A, P. Tân Tạo (Google Maps do nhà trường gửi).

begin;

update public.app_settings
   set value = value || jsonb_build_object(
         'radius', 1000,
         'sites', jsonb_build_array(jsonb_build_object(
           'name', 'Trường Việt Anh – CS Bình Tân',
           'address', '7 Đường số 38A, Tân Tạo, TP.HCM 700000',
           'match', 'Bình Tân',
           'lat', 10.75380,
           'lon', 106.60455,
           'radius', 1000))),
       updated_date = now()
 where key = 'school_location';

create or replace function public.submit_evidence(
  p_club uuid,
  p_path text,
  p_code text,
  p_device_time timestamptz,
  p_lat double precision,
  p_lon double precision,
  p_accuracy double precision
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_club public.clubs;
  v_loc jsonb;
  v_date date := (now() at time zone 'Asia/Ho_Chi_Minh')::date;
  v_session public.evidence_sessions;
  v_dist double precision;
  v_radius double precision;
  v_photo public.evidence_photos;
begin
  select * into v_club from public.clubs where id = p_club;
  if not found then
    raise exception 'Không tìm thấy CLB' using errcode = 'P0002';
  end if;
  if not (public.has_role(array['admin', 'lead']) or (public.has_role(array['teacher']) and v_club.teacher_id = auth.uid())) then
    raise exception 'Bạn không phụ trách CLB này' using errcode = '42501';
  end if;
  if split_part(p_path, '/', 1) <> auth.uid()::text
     or not exists (select 1 from storage.objects where bucket_id = 'evidence' and name = p_path) then
    raise exception 'Chưa tải ảnh lên kho' using errcode = '22023';
  end if;

  select value into v_loc from public.app_settings where key = 'school_location';
  -- Nhiều cơ sở: lấy cơ sở GẦN NHẤT (cơ sở chính + school_location.sites), ghi khoảng cách và bán kính của cơ sở đó
  if p_lat is not null and p_lon is not null and v_loc is not null then
    select 2 * 6371000 * asin(sqrt(
             power(sin(radians(p_lat - (site ->> 'lat')::float8) / 2), 2) +
             cos(radians((site ->> 'lat')::float8)) * cos(radians(p_lat)) *
             power(sin(radians(p_lon - (site ->> 'lon')::float8) / 2), 2))),
           coalesce((site ->> 'radius')::float8, (v_loc ->> 'radius')::float8, 150)
      into v_dist, v_radius
      from jsonb_array_elements(jsonb_build_array(v_loc) || coalesce(v_loc -> 'sites', '[]'::jsonb)) as site
     order by 1
     limit 1;
  end if;

  -- Buổi bị từ chối mà có ảnh mới → quay về chờ duyệt
  insert into public.evidence_sessions as es (club_id, session_date)
  values (p_club, v_date)
  on conflict (club_id, session_date) do update
    set status = case when es.status = 'rejected' then 'pending' else es.status end,
        reason = case when es.status = 'rejected' then null else es.reason end
  returning * into v_session;

  insert into public.evidence_photos (session_id, club_id, taken_by, device_time, lat, lon, accuracy_m, distance_m, inside_campus, storage_path, code)
  values (
    v_session.id, p_club, auth.uid(), p_device_time, p_lat, p_lon, p_accuracy, v_dist,
    case when v_dist is null then null else v_dist <= v_radius end,
    p_path, upper(p_code)
  )
  returning * into v_photo;

  return to_jsonb(v_photo) || jsonb_build_object('session_status', v_session.status);
end;
$$;

-- Ảnh ĐÃ CHỤP: tính lại theo cơ sở gần nhất để khi duyệt không còn báo sai. Chữ đã in trên ảnh giữ nguyên.
with site as (
  select (x ->> 'lat')::float8 as lat, (x ->> 'lon')::float8 as lon, (x ->> 'radius')::float8 as radius
    from public.app_settings a,
         jsonb_array_elements(jsonb_build_array(a.value) || coalesce(a.value -> 'sites', '[]'::jsonb)) x
   where a.key = 'school_location'
), d as (
  select distinct on (p.id) p.id, site.radius, 2 * 6371000 * asin(sqrt(
           power(sin(radians(p.lat - site.lat) / 2), 2) +
           cos(radians(site.lat)) * cos(radians(p.lat)) * power(sin(radians(p.lon - site.lon) / 2), 2))) as dist
    from public.evidence_photos p cross join site
   where p.lat is not null and p.lon is not null
   order by p.id, dist
)
update public.evidence_photos p set distance_m = d.dist, inside_campus = d.dist <= d.radius
  from d where p.id = d.id;

commit;

-- Kiểm tra sau khi chạy: số ảnh trong / ngoài khuôn viên
select inside_campus, count(*), round(max(distance_m)) as xa_nhat_m from public.evidence_photos group by 1;
